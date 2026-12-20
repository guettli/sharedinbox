part of '../email_repository_impl.dart';

// User actions: flags, mark all read, move, delete, snooze, wake up and
// restore. Each applies the optimistic local value and queues a change.

/// Mails per transaction of [_UserActions._markAllAsRead] (#1317).
const _markAllAsReadChunk = 200;

/// Zone key under which [EmailRepositoryImpl.deleteEmails] publishes its
/// [_BulkScope].
final _bulkScopeKey = Object();

/// State shared by every mutation running inside one bulk operation.
class _BulkScope {
  /// App Log writes deferred until the bulk transaction has committed.
  final logs = <Future<Object?>? Function()>[];

  /// Accounts that queued pending changes; each is kicked once at the end.
  final kickedAccounts = <String>{};

  /// Accounts already looked up during this operation.
  final accounts = <String, account_model.Account?>{};
}

/// Payload keys recording [row]'s snooze before a move/snooze/unsnooze
/// changes it, so [_ChangeFailures._revertFailedLocation] can bring it back if the change
/// fails. Empty when [row] is not snoozed.
Map<String, Object> _prevSnooze(Email row) {
  final until = row.snoozedUntil;
  if (until == null) return const {};
  final from = row.snoozedFromMailboxPath;
  return {
    'prevSnoozedUntil': until.toIso8601String(),
    if (from != null) 'prevSnoozedFrom': from,
  };
}

/// The Snoozed mailbox's name, and the stand-in path a snooze uses while
/// the folder is not known locally yet (the flush resolves or creates it).
const _snoozedPlaceholder = 'Snoozed';

/// Payload key of a queued `move` of wanted mail: its flush labels the
/// mail ham on the server ([spamKeywordsOf], see
/// [_UserActions._moveSpamPayloadKey]).
const notJunkPayloadKey = 'notJunk';

/// Payload key of a queued `move` into Junk: its flush labels the mail
/// spam on the server ([spamKeywordsOf]).
const junkPayloadKey = 'junk';

/// The IMAP keyword (JMAP `$notjunk`) that tells a spam filter a mail is
/// wanted.
const imapNotJunkKeyword = r'$NotJunk';

/// The IMAP keyword (JMAP `$junk`) that marks a mail spam: a spam filter
/// sets it on mail it files in Junk, and learns spam from it.
const imapJunkKeyword = r'$Junk';

/// Thunderbird's own spam labels, without the `$`. Dropped along with the
/// standard keyword they contradict, so no client still shows the old one.
const thunderbirdJunkKeyword = 'Junk';
const thunderbirdNotJunkKeyword = 'NonJunk';

/// The keywords the flush of a move with [payload] adds and removes so the
/// server's spam labels say what the user's move said: ham for wanted mail
/// ([notJunkPayloadKey]), spam for mail filed in Junk ([junkPayloadKey]).
/// Null for a move that says neither.
({List<String> add, List<String> remove})? spamKeywordsOf(
  Map<String, dynamic> payload,
) {
  if (payload[notJunkPayloadKey] == true) {
    return (
      add: const [imapNotJunkKeyword],
      remove: const [imapJunkKeyword, thunderbirdJunkKeyword],
    );
  }
  if (payload[junkPayloadKey] == true) {
    return (
      add: const [imapJunkKeyword],
      remove: const [imapNotJunkKeyword, thunderbirdNotJunkKeyword],
    );
  }
  return null;
}

/// Whether [mailboxPath] is the Snoozed folder at [snoozedPath], or the
/// literal `Snoozed` a snooze queued before that folder was known uses.
bool _isSnoozedPath(String mailboxPath, String snoozedPath) =>
    mailboxPath == snoozedPath || mailboxPath == _snoozedPlaceholder;

extension _UserActions on EmailRepositoryImpl {
  /// [setFlag] with an optional [source] recorded in the `email.flag` log
  /// entry (e.g. `sieve` when a local filter set the flag). Calls for the
  /// same [emailId] run one after another, in call order. Never call this
  /// inside `_db.transaction`: a queued outside call for the same id would
  /// wait on the transaction lock while the inner call waits on it.
  Future<void> _setFlag(
    String emailId, {
    bool? seen,
    bool? flagged,
    String? source,
  }) {
    final previous = _flagChains[emailId];
    final run = previous == null
        ? _setFlagNow(emailId, seen: seen, flagged: flagged, source: source)
        : previous.then(
            (_) => _setFlagNow(
              emailId,
              seen: seen,
              flagged: flagged,
              source: source,
            ),
          );
    // The chain tail swallows errors so one failed call does not fail the
    // next; the caller still gets this call's own error via [run].
    // Fire-and-forget callers (the auto-mark-read on open) no longer surface
    // the error to the zone because this handler is attached, so log it.
    final tail = run.then<void>(
      (_) {},
      onError: (Object e, StackTrace st) {
        log('setFlag($emailId) failed: $e');
        unawaited(
          _appLogger?.warn(
            'email.flag_failed',
            'Changing the read/star state failed',
            emailId: emailId,
            error: e,
            stack: st,
          ),
        );
      },
    );
    _flagChains[emailId] = tail;
    unawaited(
      tail.whenComplete(() {
        _flagChains.removeWhere((k, v) => k == emailId && identical(v, tail));
      }),
    );
    return run;
  }

  Future<void> _setFlagNow(
    String emailId, {
    bool? seen,
    bool? flagged,
    String? source,
  }) async {
    final row = await (_db.select(
      _db.emails,
    )..where((t) => t.id.equals(emailId)))
        .getSingleOrNull();
    // A hidden row (deleted for good, or gone on the server) takes no
    // action (SYNC-REDESIGN.md §2).
    if (row == null || row.mailboxPath.isEmpty) return;

    // Reduce the request to only the flags that actually change. Callers such
    // as the detail-screen auto-mark-on-open (`lib/di.dart`) fire
    // `setFlag(id, seen: true)` on every open; without this guard an
    // already-read message would re-enqueue a `flag_seen` change (re-STORE on
    // the server) and re-emit an `email.flag` log entry on every open (#644).
    seen = (seen != null && seen != row.isSeen) ? seen : null;
    flagged = (flagged != null && flagged != row.isFlagged) ? flagged : null;
    if (seen == null && flagged == null) return;

    final account = (await _accounts.getAccount(row.accountId))!;

    if (account.type == account_model.AccountType.jmap) {
      if (seen != null) {
        await _enqueueChange(
          account.id,
          emailId,
          'flag_seen',
          jsonEncode({'seen': seen}),
        );
      }
      if (flagged != null) {
        await _enqueueChange(
          account.id,
          emailId,
          'flag_flagged',
          jsonEncode({'flagged': flagged}),
        );
      }
      // The queued change folds into the row: the optimistic local value.
      await _updateThread(
        row.accountId,
        row.mailboxPath,
        row.threadId ?? emailId,
      );
      _logFlag(row, account, seen: seen, flagged: flagged, source: source);
      return;
    }

    if (seen != null) {
      await _enqueueChange(
        account.id,
        emailId,
        'flag_seen',
        jsonEncode({
          'uid': row.uid,
          'mailboxPath': row.mailboxPath,
          'seen': seen,
        }),
      );
    }
    if (flagged != null) {
      await _enqueueChange(
        account.id,
        emailId,
        'flag_flagged',
        jsonEncode({
          'uid': row.uid,
          'mailboxPath': row.mailboxPath,
          'flagged': flagged,
        }),
      );
    }
    await _updateThread(
      row.accountId,
      row.mailboxPath,
      row.threadId ?? emailId,
    );
    _logFlag(row, account, seen: seen, flagged: flagged, source: source);
  }

  /// Writes a per-message `email.flag` log row so the read/unread/star change
  /// is discoverable in that message's "Show Logs" view (#562). No-op when
  /// neither flag was touched.
  void _logFlag(
    Email row,
    account_model.Account account, {
    bool? seen,
    bool? flagged,
    String? source,
  }) {
    if (seen == null && flagged == null) return;
    final parts = <String>[
      if (seen != null) seen ? 'read' : 'unread',
      if (flagged != null) flagged ? 'starred' : 'unstarred',
    ];
    unawaited(
      _appLogger?.info(
        'email.flag',
        'Marked "${row.subject ?? '(no subject)'}" ${parts.join(', ')}',
        emailId: row.id,
        accountId: row.accountId,
        mailboxPath: row.mailboxPath,
        data: {
          if (seen != null) 'seen': seen,
          if (flagged != null) 'flagged': flagged,
          'protocol': account.type.name,
          if (source != null) 'source': source,
        },
      ),
    );
  }

  Future<void> _markAllAsRead(String accountId, String mailboxPath) async {
    final account = (await _accounts.getAccount(accountId))!;
    final unread = await (_db.select(_db.emails)
          ..where(
            (t) =>
                t.accountId.equals(accountId) &
                t.mailboxPath.equals(mailboxPath) &
                t.isSeen.equals(false),
          ))
        .get();
    if (unread.isEmpty) return;

    // One transaction per chunk of mails, not one for the whole folder: a
    // folder with thousands of unread mails held SQLite's write lock for
    // seconds, and the background isolate's writes failed with SQLITE_BUSY
    // (#1317). Each mail's change, its fold and its thread land together,
    // and its log line is written once they did: a later chunk that fails
    // leaves the earlier ones complete.
    for (var i = 0; i < unread.length; i += _markAllAsReadChunk) {
      final chunk =
          unread.sublist(i, math.min(i + _markAllAsReadChunk, unread.length));
      await _db.transaction(() async {
        final queued = <String>[];
        for (final row in chunk) {
          final payload = account.type == account_model.AccountType.jmap
              ? {'seen': true}
              : {'uid': row.uid, 'mailboxPath': row.mailboxPath, 'seen': true};
          if (await _enqueueChange(
            accountId,
            row.id,
            'flag_seen',
            jsonEncode(payload),
            fold: false,
          )) {
            queued.add(row.id);
          }
        }

        // The fold of all of them at once: each just got `seen: true` as
        // its newest read change (one without a server copy stored it as
        // its own).
        await _state.foldSeenBulk(queued);

        // The chunk's threads in this mailbox show no unread once none of
        // their mails here is (one in a later chunk still is).
        final threadIds = {for (final row in chunk) row.threadId ?? row.id};
        await _db.customUpdate(
          'UPDATE threads SET has_unread = 0 WHERE account_id = ?1 '
          'AND mailbox_path = ?2 '
          'AND id IN (${List.filled(threadIds.length, '?').join(', ')}) '
          'AND NOT EXISTS (SELECT 1 FROM emails e '
          'WHERE e.account_id = threads.account_id '
          'AND e.mailbox_path = threads.mailbox_path '
          'AND COALESCE(e.thread_id, e.id) = threads.id AND e.is_seen = 0)',
          variables: [
            Variable.withString(accountId),
            Variable.withString(mailboxPath),
            for (final id in threadIds) Variable.withString(id),
          ],
          updates: {_db.threads},
          updateKind: UpdateKind.update,
        );
      });

      // Log per message (outside the transaction) so each affected mail
      // shows the read change in its own "Show Logs" view (#562).
      for (final row in chunk) {
        unawaited(
          _appLogger?.info(
            'email.mark_read',
            'Marked "${row.subject ?? '(no subject)'}" read',
            emailId: row.id,
            accountId: accountId,
            mailboxPath: mailboxPath,
            data: {
              'seen': true,
              'bulk': true,
              'protocol': account.type.name,
            },
          ),
        );
      }
    }
  }

  Future<void> _moveEmail(String emailId, String destMailboxPath) async {
    final row = await (_db.select(
      _db.emails,
    )..where((t) => t.id.equals(emailId)))
        .getSingleOrNull();
    // A hidden row takes no action.
    if (row == null || row.mailboxPath.isEmpty) return;
    if (row.mailboxPath != destMailboxPath) {
      await _moveRow(row, destMailboxPath);
    }
    // The counterparts get a shadow of the move just queued (none when
    // nothing was queued: the row is in the destination already, e.g. after
    // Undo cancelled the original move, which took its shadows along).
    await _mirrorMoveToCounterparts(
      row.accountId,
      row.messageId,
      destMailboxPath,
      sourceRowId: row.id,
    );
  }

  /// Moves a single [row] to [destMailboxPath] on its own account: enqueues the
  /// protocol change and applies the optimistic local update. Does not mirror
  /// to counterpart accounts (see [_Counterparts._mirrorMoveToCounterparts]).
  Future<void> _moveRow(
    Email row,
    String destMailboxPath, {
    String event = 'email.move',
  }) async {
    if (row.mailboxPath == destMailboxPath) return;
    // A hidden row takes no action: an Undo would record '' as its source.
    if (row.mailboxPath.isEmpty) return;
    final emailId = row.id;
    final srcMailboxPath = row.mailboxPath;
    final account = (await _bulkAccount(row.accountId))!;
    // Filing a snoozed mail by hand ends the snooze: otherwise the wake-up
    // later pulls it back to the Inbox from wherever the user put it. The
    // flush also strips the server-side `snz:` keyword, which sync would
    // otherwise read back into `snoozedUntil`.
    final clearSnooze = row.snoozedUntil != null;
    final spamKey = await _moveSpamPayloadKey(
      row.accountId,
      srcMailboxPath,
      destMailboxPath,
    );

    if (account.type == account_model.AccountType.jmap) {
      await _enqueueChange(
        account.id,
        emailId,
        'move',
        jsonEncode({
          'src': srcMailboxPath,
          'dest': destMailboxPath,
          if (clearSnooze) 'clearSnooze': true,
          if (spamKey != null) spamKey: true,
          ..._prevSnooze(row),
        }),
      );
      // Optimistic: move the cached row so it disappears from the current
      // mailbox immediately and is visible in the destination mailbox.
      await _applyLocalMove(row, destMailboxPath);
    } else {
      await _enqueueChange(
        account.id,
        emailId,
        'move',
        jsonEncode({
          'uid': row.uid,
          'mailboxPath': srcMailboxPath,
          'dest': destMailboxPath,
          // Lets the flush re-resolve a stale UID (see
          // [_retryImapMoveByMessageId]) instead of silently no-op'ing (#1048).
          if (row.messageId != null) 'messageId': row.messageId,
          if (clearSnooze) 'clearSnooze': true,
          if (spamKey != null) spamKey: true,
          ..._prevSnooze(row),
        }),
      );
      // Optimistic: move the cached row locally instead of hard-deleting.
      await _applyLocalMove(row, destMailboxPath);
      // Destination UID will be updated when synced (IMAP move = delete + copy).
    }

    // Per-message log so the move (or trash/archive/spam, which are all moves)
    // shows up in this mail's "Show Logs" view (#562). The row keeps its id
    // when the MOVE is flushed (see [_remapEmailAfterImapMove]).
    _logAfterBulk(
      () => _appLogger?.info(
        event,
        'Moved "${row.subject ?? '(no subject)'}" '
        'from $srcMailboxPath to $destMailboxPath',
        emailId: emailId,
        accountId: row.accountId,
        mailboxPath: destMailboxPath,
        data: {
          'src': srcMailboxPath,
          'dest': destMailboxPath,
          'protocol': account.type.name,
          if (row.messageId != null) 'messageId': row.messageId,
        },
      ),
    );
  }

  /// The payload key that makes a move from [src] to [dest] on [accountId]
  /// also set the server's spam labels ([spamKeywordsOf]), or null:
  ///
  /// * Into Junk from anywhere ([junkPayloadKey]): the user says it is
  ///   spam. The mail gets `$Junk` and loses `$NotJunk`, so the label
  ///   matches the folder and a filter that learns from the keyword takes
  ///   it as spam.
  /// * Out of Junk to anywhere but Trash ("Not junk", or filing it by
  ///   hand): the user says it is wanted. Without this the mail keeps the
  ///   `$Junk` the spam filter set, so other clients (and Stalwart's own
  ///   webmail) still label it spam after it is back in the Inbox.
  /// * Into the Archive from anywhere but Junk or Trash: filing it there
  ///   says it is wanted mail, and a server that learns spam from the
  ///   keyword (Stalwart) takes it as ham; a plain move teaches it nothing.
  ///   A mail moved out of Junk earlier by another client may still carry
  ///   `$Junk`, which this drops too.
  ///
  /// Nothing into Trash (deleting says nothing about spam; Stalwart
  /// ignores mail in Trash), and no ham from Trash to the Archive.
  ///
  /// An Undo after the flush is a move of its own: undoing a move into or
  /// out of Junk relabels the mail the other way.
  ///
  /// Accepted gaps: undoing an archive move after the flush keeps
  /// `$NotJunk` (moving out of the Archive says nothing); undoing a
  /// misclicked "Spam" after the flush labels the mail ham, not just
  /// unlabelled; a server that also learns from the move into or out of
  /// Junk may count the mail twice.
  Future<String?> _moveSpamPayloadKey(
    String accountId,
    String src,
    String dest,
  ) async {
    final destRole = await _mailboxRole(accountId, dest);
    if (destRole == 'trash') return null;
    final srcRole = await _mailboxRole(accountId, src);
    if (destRole == 'junk') return srcRole == 'junk' ? null : junkPayloadKey;
    if (srcRole == 'junk') return notJunkPayloadKey;
    if (destRole == 'archive' && srcRole != 'trash') return notJunkPayloadKey;
    return null;
  }

  /// The local part of a move of [row] to [destMailboxPath], after the move
  /// was queued: the row already shows in the destination (the fold of the
  /// queued move, `local_mailbox_path`), and so does the end of its snooze
  /// (`clearSnooze`). Here only the local-only snooze source is cleared and
  /// the threads of both folders refreshed.
  Future<void> _applyLocalMove(Email row, String destMailboxPath) async {
    // A shadow leaves the twin's local-only snooze source alone: when its
    // primary is cancelled nothing would restore it.
    if (!_inShadow) await _state.writeSnoozedFrom(row.id, null);
    await _reconcileSourceThreads(
      row.accountId,
      row.mailboxPath,
      row.id,
      row.threadId ?? row.id,
    );
    await _updateThread(row.accountId, destMailboxPath, row.threadId ?? row.id);
  }

  Future<String?> _deleteEmail(String emailId) async {
    final row = await (_db.select(
      _db.emails,
    )..where((t) => t.id.equals(emailId)))
        .getSingleOrNull();
    if (row == null) return null;

    final dest = await _deleteRow(row);
    await _mirrorDeleteToCounterparts(
      row.accountId,
      row.messageId,
      sourceRowId: row.id,
    );
    return dest;
  }

  Future<String?> _deleteEmails(List<String> emailIds) async {
    if (emailIds.isEmpty) return null;
    final fetched =
        await (_db.select(_db.emails)..where((t) => t.id.isIn(emailIds))).get();
    final byId = {for (final r in fetched) r.id: r};
    final rows = [
      for (final id in emailIds)
        if (byId[id] case final row?) row,
    ];
    if (rows.isEmpty) return null;

    // Resolve the counterpart accounts once per source account instead of
    // opening an `observeAccounts()` stream per message. This also has to
    // happen outside the transaction below: a `.watch()` query started inside
    // it would wait for the transaction to finish.
    final counterparts = <String, List<account_model.Account>>{};
    if (rows.any((r) => normaliseMessageId(r.messageId) != null)) {
      final all = await _accounts.observeAccounts().first;
      for (final source in all) {
        if (!rows.any((r) => r.accountId == source.id)) continue;
        counterparts[source.id] = AccountComparison.counterpartsOf(source, all);
      }
    }

    // Deleting one message used to cost a dozen separate implicit write
    // transactions, a sync-loop kick and a re-run of every live query; times
    // 80 that kept a bulk delete busy for a long time with no feedback (#917).
    // One transaction collapses all of it into a single commit, while the
    // bulk scope defers the per-message App Log rows and the sync kick until
    // after it.
    // Per-email-id mailbox each message was selected from, when the caller
    // provides it. A row that has since moved out of that mailbox is a stale
    // (duplicate) delete — e.g. an accidental second delete of a selection the
    // first call already moved to Trash — so skip it rather than hard-delete
    // it from Trash (#1010).
    final expectedMailbox =
        Zone.current[deleteExpectedMailboxZoneKey] as Map<String, String>?;
    final scope = _BulkScope();
    String? dest;
    await runZoned(
      () => _db.transaction(() async {
        // Ids already deleted in this batch — a selection can contain both
        // twins of a counterpart pair, and the second must not be deleted
        // again from its (now stale) source folder.
        final handled = <String>{};
        for (final row in rows) {
          if (!handled.add(row.id)) continue;
          final expected = expectedMailbox?[row.id];
          if (expected != null && expected != row.mailboxPath) continue;
          dest = await _deleteRow(row);
          final mid = normaliseMessageId(row.messageId);
          if (mid == null) continue;
          // The twins get shadows of the change just queued on [row].
          final primary = await _latestQueuedOp(row.id, _deleteOpTypes);
          for (final counterpart in counterparts[row.accountId] ??
              const <account_model.Account>[]) {
            final twin = await _findEmailRowByNormalisedMessageId(
              counterpart.id,
              mid,
            );
            // A twin the user selected too is deleted on its own when
            // nothing was queued here to shadow.
            if (twin == null || primary == null) continue;
            if (!handled.add(twin.id)) continue;
            await _asShadowOf(primary, () => _deleteRow(twin));
          }
        }
      }),
      zoneValues: {_bulkScopeKey: scope},
    );
    for (final write in scope.logs) {
      unawaited(write());
    }
    scope.kickedAccounts.forEach(_changeCtrl.add);
    return dest;
  }

  /// Whether this runs as a counterpart's shadow of another account's change
  /// ([_ChangeQueue._asShadowOf]).
  bool get _inShadow => Zone.current[_shadowOfKey] != null;

  /// The [_BulkScope] of the [deleteEmails] call currently running in this
  /// zone, or null outside a bulk operation.
  _BulkScope? get _bulkScope => Zone.current[_bulkScopeKey] as _BulkScope?;

  /// [AccountRepository.getAccount], memoised for the duration of a bulk
  /// operation so a batch looks each account up once, not once per message.
  Future<account_model.Account?> _bulkAccount(String accountId) async {
    final bulk = _bulkScope;
    if (bulk == null) return _accounts.getAccount(accountId);
    if (bulk.accounts.containsKey(accountId)) return bulk.accounts[accountId];
    return bulk.accounts[accountId] = await _accounts.getAccount(accountId);
  }

  /// Writes an App Log row now, or — inside a bulk operation — once its
  /// transaction has committed. The logger writes to the same database, so an
  /// unawaited insert issued inside the transaction could outlive it.
  ///
  /// Not for a counterpart's shadow ([_inShadow]): the primary's own line
  /// says what the user did; "moved" or "permanently deleted" for the twin
  /// would claim a change its account never sends.
  void _logAfterBulk(Future<Object?>? Function() write) {
    if (_inShadow) return;
    final bulk = _bulkScope;
    if (bulk != null) {
      bulk.logs.add(write);
      return;
    }
    unawaited(write());
  }

  /// Deletes a single [row] on its own account: moves it to that account's
  /// Trash when one exists (so the user can recover it), otherwise hard-deletes.
  /// Returns the Trash path when moved, or null when hard-deleted. Does not
  /// mirror to counterpart accounts (see [_Counterparts._mirrorDeleteToCounterparts]).
  Future<String?> _deleteRow(Email row) async {
    final emailId = row.id;
    // Already hidden (deleted for good, or gone on the server).
    if (row.mailboxPath.isEmpty) return null;
    final account = (await _bulkAccount(row.accountId))!;

    // Move to Trash when possible so the user can recover the message (not
    // a Trash being deleted, phase 5b).
    final trashRow = await (_db.select(_db.mailboxes)
          ..where(
            (t) =>
                t.accountId.equals(account.id) &
                t.role.equals('trash') &
                t.localHidden.not(),
          )
          ..limit(1))
        .getSingleOrNull();

    if (trashRow != null && trashRow.path != row.mailboxPath) {
      await _moveRow(row, trashRow.path, event: 'email.trash');
      return trashRow.path;
    }

    // Already in Trash or no Trash folder — hard delete. Record it so the
    // deletion still shows up in the global App Log even though the message
    // row (and any per-message view of it) is about to disappear (#562).
    _logAfterBulk(
      () => _appLogger?.info(
        'email.delete',
        'Permanently deleted "${row.subject ?? '(no subject)'}" '
            'from ${row.mailboxPath}',
        emailId: emailId,
        accountId: row.accountId,
        mailboxPath: row.mailboxPath,
        data: {
          'permanent': true,
          // The row's delete sets this entry's email_id to null (foreign
          // key), so keep which mail it was in the data.
          'emailId': emailId,
          'mailboxPath': row.mailboxPath,
          'protocol': account.type.name,
          if (row.messageId != null) 'messageId': row.messageId,
        },
      ),
    );

    // The queued delete folds into the row as `local_hidden`: it is hidden,
    // not deleted, so its body survives a failure or an Undo, and a late
    // sync answer finds it (SYNC-REDESIGN.md §2). It is deleted once the
    // server confirms the mail is gone. A row with no server copy gets a
    // parked delete: hidden too, and sent once its server copy arrives
    // (else the delivered mail would show up again).
    final queued = await _enqueueChange(
      account.id,
      emailId,
      'delete',
      account.type == account_model.AccountType.jmap
          ? jsonEncode(<String, dynamic>{})
          : jsonEncode({'uid': row.uid, 'mailboxPath': row.mailboxPath}),
    );
    if (!queued) await _state.deleteRow(emailId);
    await _updateThread(
      row.accountId,
      row.mailboxPath,
      row.threadId ?? emailId,
    );
    return null;
  }

  Future<void> _snoozeEmail(String emailId, DateTime until) async {
    final row = await (_db.select(
      _db.emails,
    )..where((t) => t.id.equals(emailId)))
        .getSingleOrNull();
    if (row == null) {
      // The row can disappear between opening the snooze picker and
      // confirming (concurrent sync move/delete, optimistic move that
      // reassigned the id). Degrade to a no-op instead of crashing.
      log('snoozeEmail: email $emailId no longer exists; skipping');
      return;
    }
    await _snoozeRow(row, until);
    await _mirrorSnoozeToCounterparts(
      row.accountId,
      row.messageId,
      until: until,
      sourceRowId: row.id,
    );
  }

  /// Snoozes a single [row] on its own account: moves it to that account's
  /// Snoozed mailbox, records [until] locally and enqueues the protocol change.
  Future<void> _snoozeRow(Email row, DateTime until) async {
    // A hidden row takes no action.
    if (row.mailboxPath.isEmpty) return;
    final accountId = row.accountId;
    final destPath = await _snoozedMailboxPath(accountId);
    // A snooze needs the server's Snoozed folder. When none is known (or
    // creating it failed), it is created first, as a queued folder create
    // the snooze waits for (SYNC-REDESIGN.md §7); its ack names the
    // server's folder in the snooze (on JMAP its id). Since phase 5b also
    // on IMAP: the snooze's flush no longer creates it on the side.
    if (!_inShadow) {
      final folder = await _mailboxState.rowByPath(accountId, destPath);
      if (folder == null || folder.isLocal) {
        await _mailboxState.ensureLocal(
          accountId: accountId,
          path: destPath,
          name: folder?.name ?? _snoozedPlaceholder,
          role: 'snoozed',
        );
      }
    }

    // A queued keyword cleanup from an earlier stale snooze would strip the
    // keyword this snooze is about to add.
    await (_db.delete(_db.pendingChanges)
          ..where(
            (t) =>
                t.resourceId.equals(row.id) &
                t.changeType.equals('clear_snooze'),
          ))
        .go();

    // Folds into the row: the Snoozed folder and the wake-up time.
    await _enqueueChange(
      accountId,
      row.id,
      'snooze',
      jsonEncode({
        'uid': row.uid,
        'src': row.mailboxPath,
        'dest': destPath,
        'until': until.toIso8601String(),
        // Lets the IMAP flush re-find a stale UID by Message-ID, as a move
        // does (#1048).
        if (row.messageId != null) 'messageId': row.messageId,
        ..._prevSnooze(row),
      }),
    );
    await _applyLocalSnooze(row, destPath);
    if (_inShadow) return;

    unawaited(
      _appLogger?.info(
        'email.snooze',
        'Snoozed "${row.subject ?? '(no subject)'}" until '
            '${until.toIso8601String()}',
        emailId: row.id,
        accountId: accountId,
        mailboxPath: destPath,
        data: {
          'src': row.mailboxPath,
          'dest': destPath,
          'until': until.toIso8601String(),
          if (row.messageId != null) 'messageId': row.messageId,
        },
      ),
    );
  }

  /// The local part of snoozing [row] into [destPath], after the snooze was
  /// queued: the folder and the wake-up time come with the fold of the
  /// queued snooze; here the local-only folder it came from is recorded and
  /// the threads of both folders refreshed.
  Future<void> _applyLocalSnooze(Email row, String destPath) async {
    await _state.writeSnoozedFrom(row.id, row.mailboxPath);
    await _updateThread(
      row.accountId,
      row.mailboxPath,
      row.threadId ?? row.id,
    );
    await _updateThread(row.accountId, destPath, row.threadId ?? row.id);
  }

  /// The path of [accountId]'s Snoozed mailbox (by role, then by name), or
  /// the literal `Snoozed` when it is not known locally yet — the snooze
  /// queues its creation ([_snoozeRow]).
  Future<String> _snoozedMailboxPath(String accountId) async {
    // Not a folder being deleted (phase 5b).
    var snoozedMailbox = await (_db.select(_db.mailboxes)
          ..where(
            (t) =>
                t.accountId.equals(accountId) &
                t.role.equals('snoozed') &
                t.localHidden.not(),
          )
          ..limit(1))
        .getSingleOrNull();

    snoozedMailbox ??= await (_db.select(_db.mailboxes)
          ..where(
            (t) =>
                t.accountId.equals(accountId) &
                t.name.equals(_snoozedPlaceholder) &
                t.localHidden.not(),
          )
          ..limit(1))
        .getSingleOrNull();

    return snoozedMailbox?.path ?? _snoozedPlaceholder;
  }

  Future<int> _wakeUpEmails(String accountId) async {
    final now = DateTime.now();
    final expired = await (_db.select(_db.emails)
          ..where(
            (t) =>
                t.accountId.equals(accountId) &
                t.snoozedUntil.isSmallerOrEqualValue(now) &
                // Not a hidden row (deleted for good, or gone).
                t.mailboxPath.equals('').not(),
          ))
        .get();

    if (expired.isEmpty) return 0;

    final snoozedPath = await _snoozedMailboxPath(accountId);
    // A mail whose move/snooze/unsnooze failed waits for the user's Retry or
    // Discard: waking it would queue a change that fails the same way on
    // every cycle.
    final failedIds = (await (_db.selectOnly(_db.pendingChanges)
              ..addColumns([_db.pendingChanges.resourceId])
              ..where(
                _db.pendingChanges.accountId.equals(accountId) &
                    _db.pendingChanges.state.equals(_failedState) &
                    _db.pendingChanges.changeType.isIn(_locationChangeTypes),
              ))
            .map((r) => r.read(_db.pendingChanges.resourceId)!)
            .get())
        .toSet();
    var woken = 0;
    for (final row in expired) {
      if (failedIds.contains(row.id)) continue;
      // Only a mail still waiting in the Snoozed folder goes back to the
      // Inbox. One the user (or another client) filed elsewhere since keeps
      // its place; its stale snooze is dropped, and so is the server-side
      // `snz:` keyword sync would otherwise keep reading back.
      if (!_isSnoozedPath(row.mailboxPath, snoozedPath)) {
        await _state.writeSnoozedFrom(row.id, null);
        // Folds as "not snoozed".
        await _enqueueChange(
          accountId,
          row.id,
          'clear_snooze',
          jsonEncode({'uid': row.uid, 'mailboxPath': row.mailboxPath}),
        );
        continue;
      }
      await _unsnoozeRow(row);
      await _mirrorSnoozeToCounterparts(
        row.accountId,
        row.messageId,
        until: null,
        sourceRowId: row.id,
      );
      woken++;
    }
    return woken;
  }

  /// After Undo cancelled a move out of the Snoozed folder: the cancelled
  /// move no longer folds, so the row shows its snooze again by itself (a
  /// row without a server copy too: its changes are parked ops); only the
  /// local-only [fromMailboxPath] needs restoring.
  Future<void> _restoreLocalSnooze(
    String emailId, {
    required DateTime until,
    String? fromMailboxPath,
  }) async {
    final row = await (_db.select(_db.emails)
          ..where((t) => t.id.equals(emailId)))
        .getSingleOrNull();
    if (row == null) return;
    await _state.writeSnoozedFrom(emailId, fromMailboxPath);
  }

  /// Un-snoozes a single [row] on its own account: moves it back to that
  /// account's Inbox, clears the snooze columns and enqueues the change.
  /// Only the automatic wake-up queues an `unsnooze`: an IMAP flush that
  /// finds its mail in neither folder drops it as moot instead of failing
  /// it ([_FlushImap._settleMootUnsnooze]). A user-initiated caller would
  /// need its own change type to keep such a failure visible.
  Future<void> _unsnoozeRow(Email row) async {
    // A hidden row takes no action.
    if (row.mailboxPath.isEmpty) return;
    final accountId = row.accountId;

    // Per instructions: "get to inbox moved by app".
    final inbox = await (_db.select(_db.mailboxes)
          ..where(
            (t) => t.accountId.equals(accountId) & t.role.equals('inbox'),
          )
          ..limit(1))
        .getSingleOrNull();
    final dest = inbox?.path ?? 'INBOX';

    await _enqueueChange(
      accountId,
      row.id,
      'unsnooze',
      jsonEncode({
        'uid': row.uid,
        'src': row.mailboxPath,
        'dest': dest,
        ..._prevSnooze(row),
      }),
    );

    // Optimistic local update.
    await _applyLocalUnsnooze(row, dest);
    if (_inShadow) return;

    unawaited(
      _appLogger?.info(
        'email.unsnooze',
        'Un-snoozed "${row.subject ?? '(no subject)'}" back to $dest',
        emailId: row.id,
        accountId: accountId,
        mailboxPath: dest,
        data: {
          'src': row.mailboxPath,
          'dest': dest,
          if (row.messageId != null) 'messageId': row.messageId,
        },
      ),
    );
  }

  /// The local part of un-snoozing [row] back to [dest], after the unsnooze
  /// was queued: the folder and the end of the snooze come with its fold;
  /// here the local-only snooze source is cleared and the threads of both
  /// folders refreshed.
  Future<void> _applyLocalUnsnooze(Email row, String dest) async {
    if (!_inShadow) await _state.writeSnoozedFrom(row.id, null);
    await _updateThread(
      row.accountId,
      row.mailboxPath,
      row.threadId ?? row.id,
    );
    await _updateThread(row.accountId, dest, row.threadId ?? row.id);
  }

  Future<void> _restoreEmails(List<model.Email> emails) async {
    for (final e in emails) {
      // One transaction: a sync storing the mail meanwhile must not take
      // the location between the check and the write.
      await _db.transaction(() => _restoreEmail(e));
    }
  }

  /// [restoreEmails] for one row, with the snapshot's server location
  /// unless another row holds it by now (a sync stored the mail again
  /// meanwhile): one location, one row. Schema v71 completed the snapshots
  /// taken before v70, which had none.
  Future<void> _restoreEmail(model.Email e) async {
    var srvPath = e.srvMailboxPath;
    var srvUid = e.srvUid;
    final srvJmapId = e.srvJmapId;
    if (srvPath != null && srvUid != null) {
      final path = srvPath;
      final uid = srvUid;
      final validity = e.srvUidValidity;
      // A snapshot without a UIDVALIDITY yields to a row at that folder
      // and UID under any UIDVALIDITY: which one is newer is unknown.
      final holder = validity == null
          ? await (_db.select(_db.emails)
                ..where(
                  (t) =>
                      t.accountId.equals(e.accountId) &
                      t.srvMailboxPath.equals(path) &
                      t.srvUid.equals(uid) &
                      t.id.equals(e.id).not(),
                )
                ..limit(1))
              .getSingleOrNull()
          : await _rowAtImapLocation(
              e.accountId,
              path,
              uid,
              uidValidity: validity,
              exceptId: e.id,
            );
      if (holder != null) {
        srvPath = null;
        srvUid = null;
      }
    }
    if (srvJmapId != null) {
      final holder = await _rowByJmapId(e.accountId, srvJmapId);
      // A JMAP id names one mail of the account: sync stored it again
      // meanwhile, so it is back already. A second row without a server id
      // could never be synced or changed on the server.
      if (holder != null && holder.id != e.id) {
        log('restoreEmails: ${e.id} is back as ${holder.id} already');
        return;
      }
    }
    final exists = await (_db.selectOnly(_db.emails)
              ..addColumns([_db.emails.id])
              ..where(_db.emails.id.equals(e.id)))
            .getSingleOrNull() !=
        null;
    // A row that is still there (hidden by a delete that was sent already,
    // or shown where a queued move puts it) keeps its state: the fold of
    // its changes decides where it shows.
    if (exists) {
      await _refoldAndRethread(e.id);
      return;
    }
    final imapKnown = srvPath != null && srvUid != null;
    final restored = ServerRowHeaders(
      uid: e.uid,
      subject: e.subject,
      sentAt: e.sentAt,
      receivedAt: e.receivedAt,
      fromJson: jsonEncode(e.from),
      toJson: jsonEncode(e.to),
      ccJson: jsonEncode(e.cc),
      replyToJson: jsonEncode(e.replyTo),
      bccJson: jsonEncode(e.bcc),
      sizeBytes: e.size,
      preview: e.preview,
      hasAttachment: e.hasAttachment,
      threadId: e.threadId,
      messageId: e.messageId,
      inReplyTo: e.inReplyTo,
      references: e.references,
      srvUid: imapKnown ? srvUid : null,
      srvUidValidity: imapKnown ? e.srvUidValidity : null,
      srvJmapId: srvJmapId,
    );
    // A row brought back takes the snapshot's read/star/snooze state and
    // folder as the server's, stamped 0 so any read corrects them: the
    // snapshot shows what the app showed, which may be the user's pending
    // value, so the next sync reads the server's (the flag reconcile is
    // made due). Its queued changes fold over it.
    await _state.restoreRow(
      restored,
      RestoredLocalFields(
        snoozedFromMailboxPath: e.snoozedFromMailboxPath,
        isLocal: e.isLocal,
        isVirtualSentCopy: e.isVirtualSentCopy,
      ),
      id: e.id,
      accountId: e.accountId,
      // Where the snapshot says the server has it (a snapshot taken
      // behind a queued move shows the destination, but the server
      // still had it in the source); the shown folder would record
      // a location without a UID that no sync could ever confirm.
      mailboxPath: e.srvMailboxPath ?? e.mailboxPath,
      keywords: ServerKeywords(
        seen: e.isSeen,
        flagged: e.isFlagged,
        snoozedUntil: e.snoozedUntil,
      ),
    );
    await _state.makeFlagReconcileDue(e.id);
    await _state.refold(e.id);
    await _rethreadRow(e.id);
  }
}
