part of '../email_repository_impl.dart';

// Settling failed changes: recording errors, marking changes stuck or
// failed, and reverting the optimistic values of failed flag and location
// changes.

/// Sync-state key that makes the periodic flag reconcile of [folder] (an
/// IMAP path, or a JMAP mailbox id) run at its next chance. Separate from
/// the reconcile's own timestamp, so a reconcile already running cannot
/// overwrite it; see [_ChangeFailures._settleFlagReconcileDue] for when it is cleared.
String _flagReconcileDueKey(String folder, {required bool jmap}) =>
    jmap ? 'JMAP:ReconcileDue:$folder' : 'IMAP:FlagReconcileDue:$folder';

/// Change types that change where a mail is.
const _locationChangeTypes = ['move', 'snooze', 'unsnooze'];

/// Change types that change where a mail is, or whether it exists: a later
/// one of these depends on an earlier one for the same mail having applied.
const _placementChangeTypes = [..._locationChangeTypes, 'delete'];

extension _ChangeFailures on EmailRepositoryImpl {
  // ── Pending-change helpers ────────────────────────────────────────────────

  /// Records a failure that may pass for [row]: increments the attempt
  /// count and stores the error message. From [_maxChangeAttempts] attempts
  /// on the row is [_stuckState]: still protecting the user's local value,
  /// retried after [_stuckBackoff]. A refusal that retrying cannot fix goes
  /// through [_markChangeFailed] instead.
  Future<void> _recordChangeError(PendingChangeRow row, Object error) async {
    final next = row.attempts + 1;
    final gaveUp = next >= _maxChangeAttempts;
    final nextTry = gaveUp ? _now().add(_stuckBackoff(next)) : null;
    var owned = false;
    await _db.transaction(() async {
      final count = await (_db.update(_db.pendingChanges)
            ..where((t) => _ownsClaim(t, row)))
          .write(
        PendingChangesCompanion(
          attempts: Value(next),
          lastError: Value(error.toString()),
          state: Value(gaveUp ? _stuckState : _pendingState),
          leaseUntil: Value(nextTry),
          claimToken: const Value(null),
        ),
      );
      owned = count > 0;
    });
    if (!owned) {
      log('Pending change ${row.id}: claim lost meanwhile, outcome dropped');
      return;
    }

    // Mirror the failure into the App Log so a failed delete/move/flag is
    // discoverable in the per-message "Show Logs" view and in bug reports —
    // previously it was only written to `pending_changes.lastError` and stayed
    // silent (#579), unlike the outbox path (see [_outboxLogObserver]).
    // A folder op names a mailbox, not a mail (the log's email reference).
    final folder = row.resourceType == mailboxResourceType;
    final data = <String, Object?>{
      'changeType': row.changeType,
      'attempts': next,
      'maxAttempts': _maxChangeAttempts,
      if (folder) 'mailboxId': row.resourceId,
    };
    if (gaveUp) {
      unawaited(
        _appLogger?.warn(
          'pending_change.stuck',
          'Could not apply ${_describeChange(row)} after $next attempts; '
              'not synced yet, next try at ${_hhmm(nextTry!)}',
          accountId: row.accountId,
          emailId: folder ? null : row.resourceId,
          data: data,
          error: error,
        ),
      );
    } else {
      unawaited(
        _appLogger?.warn(
          'pending_change.retry',
          'Could not apply ${_describeChange(row)} — will retry '
              '(attempt $next of $_maxChangeAttempts)',
          accountId: row.accountId,
          emailId: folder ? null : row.resourceId,
          data: data,
          error: error,
        ),
      );
    }
  }

  /// Marks a claimed [row] [_failedState] at once, without further retries:
  /// the server refused it, or the message it names is gone. Keeps the row
  /// (with [error] and the claimed attempt) for the user to retry or discard.
  /// With [revert], a move's optimistic location is undone as well
  /// ([_revertFailedLocation]); pass false when the message is gone and there
  /// is nothing to go back to.
  Future<bool> _markChangeFailed(
    PendingChangeRow row,
    Object error, {
    bool revert = true,
  }) async {
    final dependents = await _db.transaction(
      () => _markChangeFailedInTransaction(row, error, revert: revert),
    );
    if (dependents == null) return false;
    _logDependentFailures(row, dependents);
    return true;
  }

  /// The database part of [_markChangeFailed], for a caller that runs it in
  /// its own transaction: returns the dependents, to log with
  /// [_logDependentFailures] once that transaction has committed, or null
  /// when the flush no longer owns the claim (nothing written then).
  Future<List<PendingChangeRow>?> _markChangeFailedInTransaction(
    PendingChangeRow row,
    Object error, {
    required bool revert,
  }) async {
    final count = await (_db.update(_db.pendingChanges)
          ..where((t) => _ownsClaim(t, row)))
        .write(
      PendingChangesCompanion(
        attempts: Value(row.attempts + 1),
        lastError: Value(error.toString()),
        state: const Value(_failedState),
        leaseUntil: const Value(null),
        claimToken: const Value(null),
      ),
    );
    if (count == 0) {
      log('Pending change ${row.id}: claim lost meanwhile, outcome dropped');
      return null;
    }
    await _afterFlagFailure(row);
    final dependents = await _afterLocationFailure(row, revert: revert);
    // A failed change no longer folds (SYNC-REDESIGN.md §5), nor do the
    // dependents failed with it: the mail shows the server's read/star/
    // snooze state again.
    await _refoldAndRethread(row.resourceId);
    return dependents;
  }

  /// Re-folds row [emailId] ([EmailStateWriter.refold]) after its ops
  /// changed, and refreshes its thread when what the app shows changed: in
  /// the folder it showed in before and in the one it shows in now.
  ///
  /// A change that ended without reaching the server (cancelled, failed,
  /// discarded, retried as a new one) takes its counterpart shadows along
  /// ([EmailStateWriter.dropOrphanedShadows]), in the same transaction.
  Future<void> _refoldAndRethread(String emailId) async {
    await _rethreadRefolds(await _state.dropOrphanedShadows());
    final refold = await _state.refoldRow(emailId);
    if (refold == null) return;
    await _rethreadRefold(emailId, refold);
  }

  /// [_rethreadRefold] for each of [refolds].
  Future<void> _rethreadRefolds(Map<String, Refold> refolds) async {
    for (final MapEntry(key: id, value: refold) in refolds.entries) {
      await _rethreadRefold(id, refold);
    }
  }

  /// Refreshes the thread of row [emailId] after [refold] when what the
  /// app shows changed: in the folder it showed in before and in the one it
  /// shows in now.
  Future<void> _rethreadRefold(String emailId, Refold refold) async {
    if (!refold.changed) return;
    final email = await (_db.select(_db.emails)
          ..where((t) => t.id.equals(emailId)))
        .getSingleOrNull();
    if (email == null) return;
    final threadId = email.threadId ?? email.id;
    if (refold.before != refold.after) {
      await _reconcileSourceThreads(
        email.accountId,
        refold.before,
        email.id,
        threadId,
      );
    }
    await _updateThread(email.accountId, email.mailboxPath, threadId);
  }

  /// Called (inside the transaction that marked [row] failed, or discarded
  /// it) when a read or star change just ended without applying. It no
  /// longer folds, so the mail shows the server's last known value
  /// (`srv_*`) again. That value may be stale: an unchanged mail is read
  /// again only by the 15-minute flag reconcile (with IMAP CONDSTORE, and
  /// always with JMAP), and the change may have reached the server before
  /// it failed (#1270). So the flag reconcile of the mail's folder is made
  /// due, and the next sync reads the server's value. A failure here is
  /// logged and rolled back on its own, never taking the failed state with
  /// it.
  Future<void> _afterFlagFailure(PendingChangeRow row) async {
    if (row.changeType != 'flag_seen' && row.changeType != 'flag_flagged') {
      return;
    }
    try {
      await _db.transaction(() => _makeFailedFlagReconcileDue(row));
    } catch (e) {
      log('Could not schedule a flag reconcile for change ${row.id}: $e');
    }
  }

  Future<void> _makeFailedFlagReconcileDue(PendingChangeRow row) async {
    final payload = _decodePayload(row);
    final email = await (_db.select(_db.emails)
          ..where((t) => t.id.equals(row.resourceId)))
        .getSingleOrNull();
    final account = await _accounts.getAccount(row.accountId);
    if (account == null) return;
    final jmap = account.type == account_model.AccountType.jmap;
    // The folder the mail is shown in, the one the server has it in, and
    // for IMAP the one the change addressed (they differ behind a queued
    // move).
    final addressed = jmap ? null : payload?['mailboxPath'];
    for (final folder in {
      if (email != null) email.mailboxPath,
      if (!jmap && email?.srvMailboxPath != null) email!.srvMailboxPath!,
      if (addressed is String) addressed,
    }) {
      await _makeFlagReconcileDue(row.accountId, folder, jmap: jmap);
    }
  }

  Future<void> _makeFlagReconcileDue(
    String accountId,
    String folder, {
    required bool jmap,
  }) =>
      _saveSyncState(
        accountId,
        _flagReconcileDueKey(folder, jmap: jmap),
        DateTime.now().toIso8601String(),
      );

  /// Called after a flag reconcile of [folder] that ran to the end, with
  /// [dueValue], the due marker as it was when the pass started. Clears the
  /// marker unless it was set again since (a change failed during the pass):
  /// then the next sync reads again. A pass that throws leaves the marker
  /// alone. The pass writes every row it read through the server-write gate,
  /// so it never skips one.
  Future<void> _settleFlagReconcileDue(
    String accountId,
    String folder, {
    required bool jmap,
    required String? dueValue,
  }) async {
    if (dueValue == null) return;
    await (_db.delete(_db.syncStates)
          ..where(
            (t) =>
                t.accountId.equals(accountId) &
                t.resourceType
                    .equals(_flagReconcileDueKey(folder, jmap: jmap)) &
                t.state.equals(dueValue),
          ))
        .go();
  }

  /// Called (inside the transaction that marked [row] failed) when a change
  /// just became failed. If [row] moves or deletes the mail, the mail's later
  /// queued moves/snoozes/unsnoozes/deletes depended on it — they address the
  /// mail where [row] would have put it — so they are marked failed too
  /// (`depends on failed change #id`, nothing reverted for them). Then, with
  /// [revert], [row]'s optimistic location is undone
  /// ([_revertFailedLocation]); a revert that throws is logged and rolled
  /// back on its own, never taking the failed state with it. Returns the
  /// dependents, for [_logDependentFailures] once the transaction is done.
  Future<List<PendingChangeRow>> _afterLocationFailure(
    PendingChangeRow row, {
    required bool revert,
  }) async {
    if (!_placementChangeTypes.contains(row.changeType)) return const [];
    final dependents = await (_db.select(_db.pendingChanges)
          ..where(
            (t) =>
                t.resourceId.equals(row.resourceId) &
                t.state.isIn(const [_pendingState, _stuckState]) &
                t.id.isBiggerThanValue(row.id) &
                t.changeType.isIn(_placementChangeTypes),
          )
          ..orderBy([(t) => OrderingTerm.asc(t.id)]))
        .get();
    for (final dependent in dependents) {
      await (_db.update(_db.pendingChanges)
            ..where((t) => t.id.equals(dependent.id)))
          .write(
        PendingChangesCompanion(
          lastError: Value('depends on failed change #${row.id}'),
          state: const Value(_failedState),
        ),
      );
    }
    if (!revert) return dependents;
    try {
      await _db.transaction(() => _revertFailedLocation(row, dependents));
    } catch (e) {
      log('Could not revert failed change ${row.id}: $e');
    }
    return dependents;
  }

  /// Drops the local row of [failed], a move whose message is in neither
  /// its source nor its destination folder (another client deleted it or
  /// moved it elsewhere), or whose source folder is gone. The row sits in the destination with its source
  /// UID, so there it would name whichever mail has that UID: sync would
  /// copy that mail's flags onto it, and the user's changes would act on
  /// it (#1268). If the mail is in a third folder, sync shows it there; a
  /// row that already records it there (an earlier change moved it) is
  /// kept, since that folder's fetch would not bring it back.
  /// The failed change itself stays on the Pending Changes screen; changes
  /// queued behind it find no mail and fail there too. Returns the row when
  /// it was deleted, or null (also when a change of it keeps it, hidden);
  /// the caller logs it with [_logGoneRowDropped] once the transaction has
  /// committed.
  Future<Email?> _dropGoneRow(PendingChangeRow failed) async {
    // A delete for good whose folder is gone: its row is hidden by it, and
    // once the change is settled nothing would hide it any more.
    if (!_placementChangeTypes.contains(failed.changeType)) return null;
    final email = await (_db.select(_db.emails)
          ..where((t) => t.id.equals(failed.resourceId)))
        .getSingleOrNull();
    if (email == null || !_sameMessage(failed, email.messageId)) return null;
    if (await _keptAtRecordedFolder(failed, email) case final folder?) {
      log(
        'Change ${failed.id} failed: keeping ${email.id}, recorded at UID '
        '${email.srvUid} in $folder',
      );
      return null;
    }
    // The server has no copy here: marked gone (hidden), and deleted only
    // when no change of it is left (clean-up rule); one with a change still
    // queued keeps its row and body until that change settles.
    final read = await _state.beginRead(email.accountId);
    await read.markGone([email.id]);
    final deleted = await _state.cleanUpGone(email.accountId);
    await _updateThread(
      email.accountId,
      email.mailboxPath,
      email.threadId ?? email.id,
    );
    return deleted.contains(email.id) ? email : null;
  }

  /// The folder [email]'s row records its mail in when [failed] (a move,
  /// snooze, unsnooze or delete that found the mail in neither its source
  /// nor its destination) says nothing about that place, so
  /// [_dropGoneRow] keeps the row; null when the row is to be dropped.
  ///
  /// That is a third folder, which an earlier change of the row (or of a
  /// duplicate row merged into it) moved the mail to after [failed] was
  /// queued (#1402). Sync would not show the mail there again: that
  /// folder's fetch asks only for UIDs above its checkpoint, which already
  /// covers the mail's. Not when the record may be out of date: [failed]
  /// was queued behind a move whose new UID was not known yet, or one of
  /// the user's own acked moves, snoozes or deletes took the mail away from
  /// the recorded place (its new UID was never learnt).
  Future<String?> _keptAtRecordedFolder(
    PendingChangeRow failed,
    Email email,
  ) async {
    final recorded = email.srvMailboxPath;
    if (email.srvGone || email.srvUid == null || recorded == null) {
      return null;
    }
    final payload = _decodePayload(failed);
    if (payload == null || payload[_uidAfterMoveKey] == true) return null;
    final addressed = payload['mailboxPath'] ?? payload['src'];
    if (addressed is! String ||
        recorded == addressed ||
        recorded == payload['dest']) {
      return null;
    }
    final acked = await (_db.select(_db.pendingChanges)
          ..where(
            (t) =>
                t.resourceId.equals(email.id) &
                t.state.equals(_ackedState) &
                t.changeType.isIn(_placementChangeTypes),
          ))
        .get();
    for (final op in acked) {
      final p = _decodePayload(op);
      if ((p?['mailboxPath'] ?? p?['src']) == recorded) return null;
    }
    return recorded;
  }

  /// App Log line for a row [_dropGoneRow] removed: the mail vanishes from
  /// the list, so the user must be able to find out why.
  /// [why] says what happened, e.g. "a failed move: the message is in
  /// neither its source nor its destination folder on the server".
  void _logGoneRowDropped(
    PendingChangeRow failed,
    Email? dropped, {
    required String why,
  }) {
    if (dropped == null) return;
    // The user deleted it: removing the row is what they asked for.
    if (failed.changeType == 'delete') return;
    unawaited(
      _appLogger?.warn(
        'pending_change.local_row_removed',
        'Removed "${dropped.subject ?? '(no subject)'}" from '
            '${dropped.mailboxPath} on this device after $why; if another '
            'client moved it, it shows up there on the next sync',
        accountId: dropped.accountId,
        mailboxPath: dropped.mailboxPath,
        // The row is gone; a log row must not reference it.
        data: {
          'changeType': failed.changeType,
          'removedEmailId': dropped.id,
          'messageId': dropped.messageId,
        },
      ),
    );
  }

  /// App Log warn for [row], failed at once because the server answered a
  /// command of it with a tagged `BAD` ([isImapPermanentBad]): not retried,
  /// so the user must be able to see the server's words. A folder op passes
  /// its folder's [mailboxPath].
  void _logImapBadFailure(
    PendingChangeRow row,
    Object error, {
    String? mailboxPath,
  }) {
    final folder = row.resourceType == mailboxResourceType;
    unawaited(
      _appLogger?.warn(
        'pending_change.bad_command',
        'The server rejected ${_describeChange(row)} as a bad command '
            '(${imapBadText(error)}); not retried, kept on the Pending '
            'Changes screen to retry or discard',
        accountId: row.accountId,
        emailId: folder ? null : row.resourceId,
        mailboxPath: mailboxPath,
        data: {
          'changeType': row.changeType,
          'changeId': row.id,
          'serverText': imapBadText(error),
        },
        error: error,
      ),
    );
  }

  /// App Log warnings for the [dependents] failed together with [row].
  void _logDependentFailures(
    PendingChangeRow row,
    List<PendingChangeRow> dependents,
  ) {
    for (final dependent in dependents) {
      unawaited(
        _appLogger?.warn(
          'pending_change.dependent_failed',
          'Could not apply ${_describeChange(dependent)} — it depends on a '
              'failed ${_describeChange(row)}; kept on the Pending Changes '
              'screen',
          accountId: dependent.accountId,
          emailId: dependent.resourceId,
          data: {'changeType': dependent.changeType, 'dependsOn': row.id},
        ),
      );
    }
  }

  /// Undoes the optimistic local part of [row], a move/snooze/unsnooze that
  /// just failed, together with its [dependents] (the later location changes
  /// for the mail that were failed with it): the mail goes back to [row]'s
  /// source folder with its earlier snooze state, so the app shows where it
  /// really is on the server. IMAP changes queued after it for the same mail
  /// that address it where those changes put it are pointed back at the
  /// source too ([_pointLaterChangesAtSource]).
  ///
  /// Does nothing when the mail is no longer where the last of these changes
  /// put it (e.g. a dependent delete removed the row), when the IMAP row does
  /// not name [row]'s source UID, or when the source folder was renumbered
  /// since [row] was queued.
  Future<void> _revertFailedLocation(
    PendingChangeRow row,
    List<PendingChangeRow> dependents,
  ) async {
    if (!_locationChangeTypes.contains(row.changeType)) return;
    final payload = _decodePayload(row);
    if (payload == null) return;
    final src = payload['mailboxPath'] ?? payload['src'];
    final dest = payload['dest'];
    if (src is! String || dest is! String) return;
    // Every place the mail was shown in along the way, the last one being
    // where it should be now.
    final shownIn = [dest];
    for (final dependent in dependents) {
      if (dependent.changeType == 'delete') return;
      final later = _decodePayload(dependent)?['dest'];
      if (later is String) shownIn.add(later);
    }
    final email = await (_db.select(_db.emails)
          ..where((t) => t.id.equals(row.resourceId)))
        .getSingleOrNull();
    if (email == null) return;
    if (!await _isAtLocation(email, shownIn.last)) return;
    final account = await _accounts.getAccount(row.accountId);
    if (account == null) return;
    final isImap = account.type == account_model.AccountType.imap;
    final uid = payload['uid'];
    if (isImap &&
        (email.uid != uid ||
            email.srvMailboxPath != src ||
            email.srvUid != uid)) {
      return;
    }
    if (isImap && !await _stampStillValid(row.accountId, src, payload)) return;

    // A snooze is undone to the snooze state from before it (none, or the
    // earlier one of a re-snooze); a move or unsnooze that ended a snooze
    // brings that snooze back.
    final prevUntil = DateTime.tryParse(
      payload['prevSnoozedUntil'] as String? ?? '',
    );
    final prevFrom = payload['prevSnoozedFrom'] as String?;
    final target = await _resolveSnoozedPlaceholder(row.accountId, src);
    // The folder and the snooze state come back with the fold: the failed
    // change (and its dependents) no longer fold, so the row shows the
    // server's ([_refoldAndRethread], after this, refreshes the threads).
    // Only the local-only folder it was snoozed from is restored here.
    await _state.writeSnoozedFrom(
      email.id,
      prevUntil == null ? null : prevFrom,
    );
    if (isImap) {
      await _pointLaterChangesAtSource(
        row,
        payload: payload,
        email: email,
        src: src,
        shownIn: shownIn,
      );
    }
    // Read/star changes made while the mail was shown elsewhere may have
    // failed as well, and the reconcile they made due was for that folder.
    await _makeFlagReconcileDue(row.accountId, target, jmap: !isImap);
    log(
      'Pending change ${row.id} failed: ${email.id} back in $target '
      '(was shown in ${email.mailboxPath})',
    );
  }

  /// Whether the UIDVALIDITY stamped on an IMAP change [payload] for [src]
  /// still matches [src]'s sync checkpoint: only then does its UID still name
  /// the same message there. True when either is unknown.
  Future<bool> _stampStillValid(
    String accountId,
    String src,
    Map<String, dynamic> payload,
  ) async {
    final stamped = payload['uidValidity'];
    if (stamped is! int) return true;
    final checkpoint = await _loadImapCheckpoint(accountId, 'IMAP:$src');
    final current = checkpoint?['uidValidity'];
    if (current is! int || current == 0) return true;
    return current == stamped;
  }

  /// [path], with the `Snoozed` placeholder a snooze queued before the
  /// folder was known replaced by [accountId]'s real Snoozed folder.
  Future<String> _resolveSnoozedPlaceholder(
    String accountId,
    String path,
  ) async {
    if (path != _snoozedPlaceholder) return path;
    return _snoozedMailboxPath(accountId);
  }

  /// Whether [email] is in [mailboxPath], counting the Snoozed folder and the
  /// `Snoozed` placeholder a snooze queued before it was known as the same.
  Future<bool> _isAtLocation(Email email, String mailboxPath) async {
    if (email.mailboxPath == mailboxPath) return true;
    final snoozedPath = await _snoozedMailboxPath(email.accountId);
    return _isSnoozedPath(email.mailboxPath, snoozedPath) &&
        _isSnoozedPath(mailboxPath, snoozedPath);
  }

  /// Points the IMAP payloads of the other changes queued after [failed] for
  /// [email] that address it in one of the folders it was [shownIn] back at
  /// [src], after [failed] was undone. They get [failed]'s own UIDVALIDITY
  /// stamp and Message-ID ([payload]): its source UID is valid only under
  /// that stamp, so a change is left as it is when [src] was renumbered
  /// since ([_stampStillValid]; the caller checks this before reverting).
  Future<void> _pointLaterChangesAtSource(
    PendingChangeRow failed, {
    required Map<String, dynamic> payload,
    required Email email,
    required String src,
    required List<String> shownIn,
  }) async {
    final later = await (_db.select(_db.pendingChanges)
          ..where(
            (t) =>
                t.resourceId.equals(failed.resourceId) &
                t.state.isIn(_liveStates) &
                t.id.isBiggerThanValue(failed.id) &
                t.changeType.isNotIn(_placementChangeTypes),
          ))
        .get();
    final paths = {email.mailboxPath, ...shownIn};
    for (final row in later) {
      final changed = _decodePayload(row);
      if (changed == null) continue;
      if (!paths.contains(changed['mailboxPath'])) continue;
      if (changed['uid'] != email.uid) continue;
      // Back where its UID came from: the UID is right again.
      changed
        ..['mailboxPath'] = src
        ..remove('uidValidity')
        ..remove(_uidAfterMoveKey);
      if (payload['uidValidity'] case final int validity) {
        changed['uidValidity'] = validity;
      }
      if (payload['messageId'] case final String messageId) {
        changed['messageId'] = messageId;
      }
      await (_db.update(_db.pendingChanges)..where((t) => t.id.equals(row.id)))
          .write(PendingChangesCompanion(payload: Value(jsonEncode(changed))));
    }
  }
}
