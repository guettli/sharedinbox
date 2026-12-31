part of '../email_repository_impl.dart';

// IMAP sync: fetch and upsert, flag refresh (CONDSTORE) and periodic flag
// reconcile, size backfill, deletion reconcile and UIDVALIDITY checkpoints.
// Every read/star/snooze value and every location read here goes through
// the server-write gate ([EmailStateWriter.beginRead]).

const _imapFlagReconcileInterval = Duration(minutes: 15);

const _imapSizeBackfillBatch = 500;

/// Fetched mails per write transaction ([_SyncImap._fetchAndUpsertImapGuarded],
/// [_SyncImap._refreshFlagsImap]). One transaction for a whole full fetch
/// held SQLite's write lock for seconds, and the other isolate's writes
/// (a user action in the app while WorkManager syncs) failed with
/// SQLITE_BUSY (#1317).
const _imapUpsertChunk = 100;

/// A chunk of an IMAP fetch upsert found a mail of the answer placed
/// elsewhere (or a change of it queued) after the answer was fixed, with no
/// search telling whether the folder still has it: storing it could bring
/// a moved mail back as a new row, skipping it could lose it. The chunk's
/// transaction rolls back, the mail is searched for, and the chunk is
/// written again (#1317). It used to end the sync with this error, shown
/// as "Sync failed" though nothing was wrong: a flush (or the other
/// isolate) that moves a mail of the chunk while the search for another
/// one is on its way is enough (stale-answer fuzz seed 50). Before the
/// chunks, the single transaction failed with SQLITE_BUSY_SNAPSHOT in this
/// case.
class _FetchAnswerOutdated implements Exception {
  _FetchAnswerOutdated(this.mailboxPath);

  final String mailboxPath;

  @override
  String toString() => 'The FETCH answer for $mailboxPath is outdated: a '
      'mail of it was moved meanwhile';
}

/// Marks an IMAP checkpoint whose next sync must be a full fetch (a force
/// resync): it keeps the folder's UIDVALIDITY, so a change is still seen.
const _forceFullKey = 'forceFull';

/// How long, and for at least how many full fetches, the re-match after a
/// UIDVALIDITY change waits for a folder the server does not enumerate
/// ([_SyncImap._deferRematch]).
const _rematchDeferLimit = Duration(hours: 24);
const _rematchDeferAttempts = 3;

/// How long a folder sync's logged-in connection waits for the next folder.
/// The folders of one cycle follow each other within milliseconds; the next
/// cycle is minutes away and connects anew.
const _syncClientIdle = Duration(seconds: 15);

/// An IMAP connection kept logged in between the folder syncs of a cycle.
///
/// Before, every folder opened its own connection: TLS handshake, LOGIN and
/// a LIST for the path separator, 28 logins in 97 s for a Gmail account with
/// 28 folders — and Gmail answers slowly when logged into that often.
class _PooledSyncClient {
  _PooledSyncClient({
    required this.client,
    required this.server,
    required this.username,
    required this.password,
    required this.logSink,
    required this.idleTimer,
  });

  final imap.ImapClient client;

  /// Host, port and TLS of the server it is connected to: an edited account
  /// must not keep talking to the old server.
  final String server;
  final String username;
  final String password;

  /// The protocol-log capture sink of the zone the connection was made in
  /// ([verboseLogKey]): its trace goes there, so only a sync with the same
  /// sink may reuse it.
  final Object? logSink;
  final Timer idleTimer;
}

extension _SyncImap on EmailRepositoryImpl {
  Future<model.ImapMailboxState?> _lastImapMailboxState(
    String accountId,
    String mailboxPath,
  ) async {
    final checkpoint =
        await _loadImapCheckpoint(accountId, 'IMAP:$mailboxPath');
    if (checkpoint == null) return null;
    return model.ImapMailboxState(
      uidNext: checkpoint['uidNext'] as int?,
      exists: checkpoint['exists'] as int?,
      highestModSeq: checkpoint['highestModSeq'] as int?,
    );
  }

  /// A new IMAP connection to [account], logged in with [password].
  Future<imap.ImapClient> _connectImapAs(
    account_model.Account account,
    String password,
  ) =>
      _imapConnect(account, _effectiveUsername(account), password);

  /// A logged-in connection for a folder sync of [account]: the one the
  /// previous folder sync left ([reused]), else a new one. Taken out of the
  /// pool, so a concurrent sync of the same account connects on its own.
  Future<({imap.ImapClient client, bool reused})> _takeSyncClient(
    account_model.Account account,
    String password,
  ) async {
    final pooled = _syncClients.remove(account.id);
    if (pooled != null) {
      pooled.idleTimer.cancel();
      if (pooled.client.isConnected &&
          pooled.server == _syncServerKey(account) &&
          pooled.username == _effectiveUsername(account) &&
          pooled.password == password &&
          identical(pooled.logSink, Zone.current[verboseLogKey])) {
        return (client: pooled.client, reused: true);
      }
      unawaited(closeImapClient(pooled.client));
    }
    return (client: await _connectImapAs(account, password), reused: false);
  }

  /// Hands [client] back after a folder sync of [account]: kept for the next
  /// folder when the sync went through ([healthy]) and no other connection
  /// of the account is kept, else logged out. A failed sync may have left
  /// the connection in any state (a timed-out command, a half-read answer),
  /// so it is never reused.
  Future<void> _releaseSyncClient(
    account_model.Account account,
    String password,
    imap.ImapClient client, {
    required bool healthy,
  }) async {
    if (!healthy ||
        !client.isConnected ||
        _syncClients.containsKey(account.id)) {
      await closeImapClient(client);
      return;
    }
    _syncClients[account.id] = _PooledSyncClient(
      client: client,
      server: _syncServerKey(account),
      username: _effectiveUsername(account),
      password: password,
      logSink: Zone.current[verboseLogKey],
      idleTimer: Timer(_syncClientIdle, () {
        final pooled = _syncClients[account.id];
        if (pooled == null || !identical(pooled.client, client)) return;
        _syncClients.remove(account.id);
        unawaited(closeImapClient(client));
      }),
    );
  }

  String _syncServerKey(account_model.Account account) =>
      '${account.imapHost}:${account.imapPort}:${account.imapSsl}';

  /// Logs out every kept sync connection ([EmailRepositoryImpl.dispose]).
  Future<void> _closePooledSyncClients() async {
    final pooled = _syncClients.values.toList();
    _syncClients.clear();
    for (final p in pooled) {
      p.idleTimer.cancel();
      await closeImapClient(p.client);
    }
  }

  Future<model.SyncEmailsResult> _syncEmailsImap(
    account_model.Account account,
    String password,
    String mailboxPath,
  ) async {
    // Before every read of this sync: a mail found gone from another folder
    // (and waiting for a foreign move's destination) after this, this sync
    // may not have searched for ([_markFolderSynced]).
    final startSeq = await _state.nextReadSeq();
    // Read before this run's reads: a contradiction one of them finds makes
    // the reconcile due for the *next* run (see
    // [_maybeReconcileImapFlagsMailbox]).
    final reconcileDue = await _loadSyncState(
      account.id,
      _flagReconcileDueKey(mailboxPath, jmap: false),
    );
    var (:client, :reused) = await _takeSyncClient(account, password);
    var failed = false;
    try {
      // Only request CONDSTORE if the server advertises it. Servers that don't
      // support the extension may reject SELECT with (CONDSTORE) with BAD.
      final supportsCondStore = client.serverInfo.supports('CONDSTORE') ||
          client.serverInfo.supports('QRESYNC');
      // Not final: assigned again when a kept connection is replaced below.
      imap.Mailbox selectedMailbox;
      try {
        try {
          selectedMailbox = await client.selectUnicodeMailboxByPath(
            mailboxPath,
            enableCondStore: supportsCondStore,
          );
        } catch (e) {
          // Only a lost connection: any other answer (a NO, a BAD, a
          // throttled server) is the folder's, and another login would not
          // change it.
          if (!reused || !isImapConnectionLost(e)) rethrow;
          // The kept connection died while it waited (the server closed it,
          // the network changed): the reuse must never turn a folder that
          // syncs into a failure, so retry once on a new one.
          log('IMAP: kept sync connection failed ($e) — reconnecting');
          await closeImapClient(client, logout: false);
          reused = false;
          client = await _connectImapAs(account, password);
          selectedMailbox = await client.selectUnicodeMailboxByPath(
            mailboxPath,
            enableCondStore: supportsCondStore,
          );
        }
      } catch (e) {
        if (!isImapMailboxNotFound(e)) rethrow;
        // Only a definite answer removes the folder and its cached mail:
        // `NO [NONEXISTENT]`, or a LIST without it (#1312). A text that
        // merely reads like "not found" may be a glitch.
        if (!await confirmImapMailboxGone(client, mailboxPath, e)) {
          log('IMAP SELECT failed for "$mailboxPath", folder kept: $e');
          unawaited(
            _appLogger?.warn(
              'mailbox.select_failed_kept',
              'Could not open the folder "$mailboxPath" on the server; it '
                  'reads like "no such folder", but the server did not say '
                  'NONEXISTENT and still lists it (or its listing could not '
                  'be read): the folder and its mail are kept',
              accountId: account.id,
              mailboxPath: mailboxPath,
              error: e,
            ),
          );
          rethrow;
        }
        // The folder was deleted on the server between mailbox-sync and
        // email-sync of this cycle. Drop the local cache so subsequent
        // syncs don't keep retrying the same SELECT.
        log(
          'IMAP SELECT failed for "$mailboxPath" (folder deleted on '
          'server) — pruning local cache: $e',
        );
        await removeLocalMailbox(
          _db,
          account.id,
          mailboxPath,
          appLogger: _appLogger,
        );
        return model.SyncEmailsResult.zero;
      }
      final uidValidity = selectedMailbox.uidValidity ?? 0;
      final serverModSeq = selectedMailbox.highestModSequence;
      final resourceType = 'IMAP:$mailboxPath';
      final checkpoint = await _loadImapCheckpoint(account.id, resourceType);
      // Move-stable server id source (RFC 8474 EMAILID / Gmail X-GM-MSGID),
      // null when the server advertises neither (#589).
      final objectIdKind = resolveObjectIdKind(client.serverInfo);
      // What SELECT reported, with the highest UID fetched.
      Future<void> saveCheckpoint(int maxUid) => _saveImapCheckpoint(
            account.id,
            resourceType,
            uidValidity,
            maxUid,
            highestModSeq: serverModSeq,
            uidNext: selectedMailbox.uidNext,
            exists: selectedMailbox.messagesExists,
          );

      final validityChanged =
          checkpoint != null && checkpoint['uidValidity'] != uidValidity;
      // A force resync keeps the UIDVALIDITY and asks for a full fetch
      // ([_Sync._forceFullImapCheckpoints]).
      if (checkpoint == null ||
          validityChanged ||
          checkpoint[_forceFullKey] == true) {
        // First run, UID validity changed, or a force resync — full sync.
        // UID validity changed: the folder's UIDs name other mails now.
        // Its rows forget their UID and stay; the fetch below gives each
        // one its mail's new UID on a unique Message-ID match, and the
        // sweep at the end removes the others (SYNC-REDESIGN.md §6).
        // Without a known previous UIDVALIDITY, the rows stamped with
        // another one than the server's are released the same way. A row
        // stamped with the server's current one stays: another sync of
        // this folder (the other isolate) already matched or stored it.
        final current = uidValidity == 0 ? null : uidValidity;
        final released = validityChanged || current != null
            ? await _state.releaseFolderForRematch(
                account.id,
                mailboxPath,
                exceptUidValidity: current,
                unstamped: validityChanged,
              )
            : const <String>{};
        final rematched = <String>{};
        final List<int> allUids;
        final List<Email> swept;
        var bytes = 0;
        try {
          // Use UID SEARCH ALL + UID FETCH so every message gets a reliable
          // UID. Regular FETCH 1:* may not populate msg.uid on all servers.
          // The read sequence is taken before the search: the sweep below
          // applies absence only to rows no later read (the fetch, an ack)
          // placed.
          final enumeration = await _state.beginRead(account.id);
          allUids = (await client.uidSearchMessages(
                searchCriteria: 'ALL',
              ))
                  .matchingSequence
                  ?.toList() ??
              [];
          if (allUids.isNotEmpty) {
            bytes = await _fetchAndUpsertImap(
              client,
              account,
              mailboxPath,
              imap.MessageSequence.fromIds(allUids, isUid: true),
              objectIdKind: objectIdKind,
              uidValidity: selectedMailbox.uidValidity,
              rematched: rematched,
            );
          }
          // The sweep of a complete refetch (a force resync, which keeps
          // the rows and forgets the checkpoint, or a UIDVALIDITY change,
          // SYNC-REDESIGN.md §6): a cached row the fetch did not find is
          // gone, and deleted unless the user has a change of it.
          swept = await _reconcileDeletedImap(
            account.id,
            mailboxPath,
            allUids,
            serverMessageCount: selectedMailbox.messagesExists,
            read: enumeration,
            complete: true,
            uidValidity: current,
          );
        } catch (e) {
          if (released.isNotEmpty || rematched.isNotEmpty) {
            _logRematchInterrupted(
              account.id,
              mailboxPath,
              released: released,
              rematched: rematched,
              error: e,
            );
          }
          rethrow;
        }
        _logSwept(account.id, mailboxPath, swept);
        if (validityChanged || released.isNotEmpty) {
          await _logUidValidityChanged(
            account.id,
            mailboxPath,
            rematched: rematched,
            swept: swept,
          );
        }
        // Rows still without a UID (the sweep was skipped: an empty
        // `UID SEARCH ALL` while SELECT counts mail) were neither matched
        // nor swept. The checkpoint keeps its old UIDVALIDITY, so the next
        // sync is a full fetch again: an incremental one would store every
        // mail as a new row next to them.
        final unlocated = await _unlocatedRowIds(account.id, mailboxPath);
        if (unlocated.isNotEmpty &&
            await _deferRematch(
              account.id,
              mailboxPath,
              uidValidity: uidValidity,
              unlocated: unlocated,
              listed: allUids.length,
              exists: selectedMailbox.messagesExists,
            )) {
          await _sweepOrphanThreads(account.id, mailboxPath);
          return model.SyncEmailsResult(
            fetched: allUids.length,
            skipped: 0,
            bytesTransferred: bytes,
          );
        }
        await _clearSyncState(account.id, _rematchDeferredKey(mailboxPath));
        final maxUid = allUids.isEmpty ? 0 : allUids.reduce(math.max);
        await saveCheckpoint(maxUid);
        // Record that we've just fetched every flag so the periodic reconcile
        // in _maybeReconcileImapFlagsMailbox doesn't repeat it immediately.
        await _saveSyncState(
          account.id,
          'IMAP:FlagReconcile:$mailboxPath',
          DateTime.now().toIso8601String(),
        );
        await _sweepOrphanThreads(account.id, mailboxPath);
        // Not after an empty `UID SEARCH ALL` while SELECT counts mail: then
        // nothing was fetched.
        if (allUids.isNotEmpty || selectedMailbox.messagesExists == 0) {
          await _markFolderSynced(account.id, mailboxPath, startSeq);
        }
        return model.SyncEmailsResult(
          fetched: allUids.length,
          skipped: 0,
          bytesTransferred: bytes,
        );
      } else {
        // Incremental sync.
        final lastUid = checkpoint['lastUid'] as int;
        final storedModSeq = checkpoint['highestModSeq'] as int?;

        // Always search for new messages by UID. We intentionally do NOT use
        // CONDSTORE as a "skip everything" fast-path here because some servers
        // (including Stalwart 0.14.x) do not increment HIGHESTMODSEQ when new
        // mail is delivered via SMTP, causing newly arrived messages to be
        // silently missed when modseq values appear equal.
        // RFC 3501 §6.4.4 reads `n:*` as `*:n` when n is past the largest
        // UID, so with nothing new this still matches the newest message.
        // Without the filter every sync fetched that message again and
        // reported it as "1 new".
        final newUids = ((await client.uidSearchMessages(
                  searchCriteria: 'UID ${lastUid + 1}:*',
                ))
                    .matchingSequence
                    ?.toList() ??
                [])
            .where((uid) => uid > lastUid)
            .toList();
        var bytes = 0;
        if (newUids.isNotEmpty) {
          bytes = await _fetchAndUpsertImap(
            client,
            account,
            mailboxPath,
            imap.MessageSequence.fromIds(newUids, isUid: true),
            objectIdKind: objectIdKind,
            uidValidity: selectedMailbox.uidValidity,
          );
        }

        // CONDSTORE flag update: refresh flags only when something changed.
        if (serverModSeq != null &&
            storedModSeq != null &&
            serverModSeq != storedModSeq) {
          await _refreshFlagsImap(client, account, mailboxPath, storedModSeq);
        }

        // Belt-and-braces: periodically re-fetch every FLAGS in the mailbox
        // and rewrite `isSeen`/`isFlagged` from server truth. Catches drift
        // when CONDSTORE misreports — Stalwart 0.14.x does not always bump
        // HIGHESTMODSEQ when a flag is toggled via JMAP on the same account,
        // so IMAP would otherwise never see the change (#407).
        await _maybeReconcileImapFlagsMailbox(
          client,
          account.id,
          mailboxPath,
          dueValue: reconcileDue,
        );

        // Detect remote deletions. The read sequence is taken before the
        // search: absence it reports is applied only to rows whose location
        // no later read (or ack) wrote.
        final enumeration = await _state.beginRead(account.id);
        final serverUids = (await client.uidSearchMessages(
              searchCriteria: 'ALL',
            ))
                .matchingSequence
                ?.toList() ??
            [];
        await _reconcileDeletedImap(
          account.id,
          mailboxPath,
          serverUids,
          serverMessageCount: selectedMailbox.messagesExists,
          read: enumeration,
        );
        // Advance only past what was searched for and fetched above. Mail
        // that arrived after that search already shows up in [serverUids];
        // taking their maximum skipped it for good, since the next search
        // starts after the checkpoint. This relies on every UID in [newUids]
        // having been fetched above; if that fetch is ever capped or
        // chunked, advance only to the highest UID actually fetched.
        final maxUid = newUids.fold(lastUid, math.max);
        await saveCheckpoint(maxUid);
        await _sweepOrphanThreads(account.id, mailboxPath);
        await _markFolderSynced(account.id, mailboxPath, startSeq);
        return model.SyncEmailsResult(
          fetched: newUids.length,
          skipped: serverUids.length - newUids.length,
          bytesTransferred: bytes,
        );
      }
    } catch (_) {
      failed = true;
      rethrow;
    } finally {
      await _releaseSyncClient(account, password, client, healthy: !failed);
    }
  }

  /// Fetches FLAGS for all messages modified since [sinceModSeq] and writes
  /// them through the server-write gate. Only messages whose modseq is >
  /// [sinceModSeq] are returned by the server (RFC 7162 §3.2). A queued or
  /// just-sent read/star change keeps showing: it folds over the server's
  /// value until a read after its ack confirms it.
  Future<void> _refreshFlagsImap(
    imap.ImapClient client,
    account_model.Account account,
    String mailboxPath,
    int sinceModSeq,
  ) async {
    final read = await _state.beginRead(account.id);
    final result = await client.uidFetchMessages(
      imap.MessageSequence.fromAll(),
      'FLAGS',
      changedSinceModSequence: sinceModSeq,
    );
    // A transaction per [_imapUpsertChunk] messages: CHANGEDSINCE can
    // return thousands of messages after a long time offline, and one
    // transaction for all held the write lock for seconds (#1317). Each
    // message is looked up and written in the same one; the gate orders
    // every row against [read] on its own. The message list reads
    // unread/starred state from the thread row, so each chunk's threads are
    // refreshed right after it committed: a later chunk that fails must not
    // leave them stale, as the next CHANGEDSINCE does not report those
    // mails again.
    final messages = result.messages;
    for (var i = 0; i < messages.length; i += _imapUpsertChunk) {
      final chunk =
          messages.sublist(i, math.min(i + _imapUpsertChunk, messages.length));
      final changedRows = await _db.transaction(() async {
        final uidValidity = await _knownUidValidity(account.id, mailboxPath);
        final rows = <String, Email>{};
        final byRow = <String, ServerKeywords>{};
        for (final msg in chunk) {
          final uid = msg.uid;
          if (uid == null) continue;
          final row = await _rowAtImapLocation(
            account.id,
            mailboxPath,
            uid,
            uidValidity: uidValidity,
          );
          if (row == null) continue;
          rows[row.id] = row;
          byRow[row.id] = ServerKeywords.imap(msg.flags);
        }
        return [for (final id in await read.writeAll(byRow)) rows[id]!];
      });
      await _updateThreadsOfRows(changedRows);
    }
  }

  /// Periodic safety net: at most once per [_imapFlagReconcileInterval] per
  /// mailbox, unconditionally `UID FETCH 1:* FLAGS` and write the server's
  /// read/star/snooze state through the server-write gate. Runs regardless
  /// of whether HIGHESTMODSEQ changed, so it catches drift when the server
  /// fails to advance MODSEQ on a flag mutation (Stalwart 0.14.x is known to
  /// do this for JMAP-side keyword changes, leaving the paired IMAP account
  /// permanently stale — #407). A queued change folds over the server's
  /// value, so an unflushed optimistic edit is not reverted.
  ///
  /// [dueValue] is the due marker as it was when the sync run started: one
  /// set during this run (an acked change a read just contradicted, SYNC.md
  /// §6a) waits for the next run, so the second read that may drop the
  /// change is a later one, not milliseconds later on the same connection.
  Future<void> _maybeReconcileImapFlagsMailbox(
    imap.ImapClient client,
    String accountId,
    String mailboxPath, {
    required String? dueValue,
  }) async {
    final key = 'IMAP:FlagReconcile:$mailboxPath';
    final last = await _loadSyncState(accountId, key);
    if (last != null && dueValue == null) {
      final lastAt = DateTime.tryParse(last);
      if (lastAt != null &&
          DateTime.now().difference(lastAt) < _imapFlagReconcileInterval) {
        return;
      }
    }

    final byUid = <int, ServerKeywords>{};
    var corrected = 0;
    final read = await _state.beginRead(accountId);
    final fetch = await client.uidFetchMessages(
      imap.MessageSequence.fromAll(),
      'FLAGS',
    );
    for (final msg in fetch.messages) {
      final uid = msg.uid;
      if (uid == null) continue;
      byUid[uid] = ServerKeywords.imap(msg.flags);
    }

    // The rows the server has in this folder, wherever they are shown:
    // a UID names a message only in its server folder.
    final localRows = await (_db.select(_db.emails)
          ..where(
            (t) =>
                t.accountId.equals(accountId) &
                t.srvMailboxPath.equals(mailboxPath) &
                t.srvUid.isNotNull(),
          ))
        .get();

    // Every row is written, also an unchanged one: the stamp keeps a
    // slower, older read from overwriting it (unchanged rows in bulk). A
    // read/star change made meanwhile folds over the server's value. A
    // missing UID is handled by _reconcileDeletedImap.
    final rowsById = {
      for (final row in localRows)
        if (byUid.containsKey(row.srvUid)) row.id: row,
    };
    // Each chunk's threads right after it committed (#1317).
    await read.writeAll(
      {for (final row in rowsById.values) row.id: byUid[row.srvUid]!},
      onCommitted: (changed) async {
        corrected += changed.length;
        await _updateThreadsOfRows([for (final id in changed) rowsById[id]!]);
      },
    );
    await _backfillImapSizes(
      client,
      [
        for (final row in localRows)
          if (row.sizeBytes == null && byUid.containsKey(row.srvUid)) row,
      ],
    );

    if (corrected > 0) {
      log(
        'IMAP-sync: flag-reconcile mailbox=$mailboxPath corrected=$corrected '
        '(local=${localRows.length}, server=${byUid.length})',
      );
    }
    await _saveSyncState(accountId, key, DateTime.now().toIso8601String());
    await _settleFlagReconcileDue(
      accountId,
      mailboxPath,
      jmap: false,
      dueValue: dueValue,
    );
  }

  /// Fetches RFC822.SIZE for [rows] (cached before schema v64, still on the
  /// server) in batches and stores it. Only these rows are asked for, so once
  /// a mailbox is backfilled the reconcile costs nothing extra.
  Future<void> _backfillImapSizes(
    imap.ImapClient client,
    List<Email> rows,
  ) async {
    // Rows of the selected folder, by the UID the server has them under.
    final idByUid = {for (final r in rows) r.srvUid!: r.id};
    final uids = idByUid.keys.toList();
    for (var i = 0; i < uids.length; i += _imapSizeBackfillBatch) {
      final batch =
          uids.sublist(i, math.min(i + _imapSizeBackfillBatch, uids.length));
      final fetch = await client.uidFetchMessages(
        imap.MessageSequence.fromIds(batch, isUid: true),
        'RFC822.SIZE',
      );
      await _backfillSizes({
        for (final msg in fetch.messages)
          if (idByUid[msg.uid] != null && msg.size != null)
            idByUid[msg.uid]!: msg.size!,
      });
    }
  }

  /// Stores the message sizes in [sizeById] (email row id → bytes) in one
  /// batch: rows cached before schema v64 have none, and the first
  /// reconcile after the upgrade can fill in a whole mailbox at once.
  Future<void> _backfillSizes(Map<String, int> sizeById) async {
    await _state.writeSizes(sizeById);
  }

  // Returns the total bytes transferred (sum of RFC822.SIZE for each message).
  //
  // [rematched]: [sequence] is the whole folder (the full fetch), so a mail
  // without a row at its location is matched by Message-ID to a row of the
  // folder that lost its UID (a UIDVALIDITY change); the ids of the rows
  // matched are added to it ([_rematchCandidates]).
  Future<int> _fetchAndUpsertImap(
    imap.ImapClient client,
    account_model.Account account,
    String mailboxPath,
    imap.MessageSequence sequence, {
    ObjectIdKind? objectIdKind,
    int? uidValidity,
    Set<String>? rematched,
  }) async {
    // The offline preview snippet (matching the JMAP `preview` field, see
    // [_upsertJmapEmails] — IMAP has no standard preview property) is fetched
    // separately by [_fetchPreviewSnippetsSafely]: enough_mail's response
    // tokeniser mis-parses any partial `BODY.PEEK[…]<0.n>` item, so asking for
    // it here would set the message body to the literal string `0>` (#680).
    const fetchItems = '(UID FLAGS INTERNALDATE ENVELOPE BODYSTRUCTURE '
        'RFC822.SIZE BODY.PEEK[HEADER.FIELDS (REFERENCES LIST-UNSUBSCRIBE)])';
    // Usually new UIDs only, but a row can already exist (relocated after
    // a move, or a full sync without a checkpoint): its FLAGS and location
    // go through the server-write gate, so a change made meanwhile keeps
    // showing.
    return _fetchAndUpsertImapGuarded(
      client,
      account,
      mailboxPath,
      sequence,
      fetchItems,
      objectIdKind: objectIdKind,
      uidValidity: uidValidity,
      rematched: rematched,
    );
  }

  Future<int> _fetchAndUpsertImapGuarded(
    imap.ImapClient client,
    account_model.Account account,
    String mailboxPath,
    imap.MessageSequence sequence,
    String fetchItems, {
    ObjectIdKind? objectIdKind,
    int? uidValidity,
    Set<String>? rematched,
  }) async {
    // Taken before the FETCH as well as after it: a move or delete queued
    // before the FETCH may have been sent, acked and settled by a later
    // read while its answer was on the way, yet the answer still lists the
    // mail here (#1269). An applied change stays (acked) until a read
    // started after it confirms it, so the check after the FETCH sees one
    // sent meanwhile.
    final pendingBeforeFetch = await _pendingDeleteOrMoveUids(
      account.id,
      mailboxPath,
      uidValidity: uidValidity,
    );
    final read = await _state.beginRead(account.id);
    final fetch = sequence.isUidSequence
        ? await client.uidFetchMessages(sequence, fetchItems)
        : await client.fetchMessages(sequence, fetchItems);
    // enough_mail can't parse EMAILID/X-GM-MSGID, so pull the move-stable id
    // for the same sequence with a separate raw FETCH. Best-effort: any failure
    // leaves the map empty and the rows fall back to UID-only identity (#589).
    final serverEmailIdByUid = await _fetchServerEmailIds(
      client,
      sequence,
      objectIdKind,
    );
    final previewSnippetByUid = await _fetchPreviewSnippetsSafely(
      client,
      sequence,
    );
    // A change that failed meanwhile (e.g. a refused delete) no longer
    // hides the mail: the server's copy is shown again, as below for a
    // change made during the FETCH.
    Future<Set<int>> failedPlacementIds() async => {
          for (final c in await (_db.select(_db.pendingChanges)
                ..where(
                  (t) =>
                      t.accountId.equals(account.id) &
                      t.state.equals(_failedState) &
                      t.changeType.isIn(_placementChangeTypes),
                ))
              .get())
            c.id,
        };
    var pendingByUid = pendingBeforeFetch.byUid;
    var pendingByStaleMessageId = pendingBeforeFetch.byStaleMessageId;
    // Adds the changes queued, being sent or acked now to the ones seen
    // before (an applied one stays acked until a later read confirms it),
    // and drops those that failed meanwhile. Run again in each chunk's
    // transaction (#1317): a move the other isolate queued or sent while
    // the upsert ran must keep its mail from coming back as a new row.
    Future<void> refreshPending() async {
      final failedIds = await failedPlacementIds();
      final now = await _pendingDeleteOrMoveUids(
        account.id,
        mailboxPath,
        uidValidity: uidValidity,
      );
      pendingByUid = {
        for (final MapEntry(:key, :value) in pendingByUid.entries)
          if (!failedIds.contains(value.id)) key: value,
        ...now.byUid,
      };
      pendingByStaleMessageId = {
        for (final MapEntry(:key, :value) in pendingByStaleMessageId.entries)
          if (!failedIds.contains(value.id)) key: value,
        ...now.byStaleMessageId,
      };
    }

    await refreshPending();
    // How many of the fetched mails have each Message-ID.
    final onServer = <String, int>{};
    for (final msg in fetch.messages) {
      final mid = normaliseMessageId(msg.envelope?.messageId);
      if (mid == null || msg.uid == null) continue;
      onServer[mid] = (onServer[mid] ?? 0) + 1;
    }
    // Mails this answer lists that may have left the folder since it was
    // fixed: one of a change queued under an older UIDVALIDITY, or one
    // whose row a later read or a move's answer placed (its location stamp
    // is newer than this FETCH; e.g. a flush moved it while the answer was
    // on its way). For those, the UIDs the folder has them under now, by a
    // search sent after the answer arrived (null: the search failed,
    // nothing is skipped).
    final nowUidsByMessageId = <String, Set<int>>{};
    // Message-IDs searched for already (also when the search failed).
    final searched = <String>{};
    // Message-IDs among [messageIds] that need the search: a stale change
    // or a placement since [read] names them. DB only.
    Future<Set<String>> needSearch(Iterable<String> messageIds) async {
      final mids = {
        for (final mid in messageIds)
          if (onServer.containsKey(mid)) mid,
      };
      return {
        for (final mid in pendingByStaleMessageId.keys)
          if (mids.contains(mid)) mid,
        ...await _messageIdsPlacedSince(account.id, mids.toList(), read.seq),
      };
    }

    Future<void> search(Iterable<String> messageIds) async {
      for (final mid in await needSearch(messageIds)) {
        if (!searched.add(mid)) continue;
        final uids = await _uidsNowByMessageId(client, mailboxPath, mid);
        if (uids != null) nowUidsByMessageId[mid] = uids;
      }
    }

    await search(onServer.keys);
    var bytes = 0;
    final validity =
        uidValidity == null || uidValidity == 0 ? null : uidValidity;
    // A transaction per [_imapUpsertChunk] messages, not one for the whole
    // fetch (#1317). Each message's row is found and written in one. The
    // gate orders the overlay columns of a row against [read]; what keeps a
    // mail moved or deleted meanwhile from coming back as a new row (the
    // queued changes, the rows placed since [read]) is read again in each
    // chunk's transaction. A Message-ID that turns up there without the
    // search below rolls the chunk back ([_FetchAnswerOutdated]); it is
    // searched for, and the chunk written again. Each chunk's logging, threads
    // and arrival matching run right after it committed. The re-match
    // candidates are read once: [rematched] and the gated adoption keep a
    // row from being adopted twice.
    final candidates = rematched == null
        ? const <String, Email>{}
        : await _rematchCandidates(account.id, mailboxPath, onServer);
    final fetched = fetch.messages;
    for (var start = 0; start < fetched.length; start += _imapUpsertChunk) {
      final chunk = fetched.sublist(
        start,
        math.min(start + _imapUpsertChunk, fetched.length),
      );
      final chunkMids = [
        for (final msg in chunk)
          if (normaliseMessageId(msg.envelope?.messageId) case final mid?) mid,
      ];
      final affectedThreads = <String>{};
      // (folder shown before, thread id) of existing rows whose folder
      // changed.
      final hiddenOrMovedThreads = <(String, String)>{};
      // (emailId, messageId, isNew) of each row written: matched afterwards
      // with a row waiting for its server copy
      // ([_Counterparts._matchArrival]).
      final dissolveCandidates = <(String, String?, bool)>[];
      // (emailId, subject, size) of each row stored for the first time —
      // logged after the transaction so "Show Logs" starts with the fetch
      // (#920).
      final newlyStored = <(String, String?, int?)>[];
      // The network search outside the transaction; the check inside. A
      // mail of the chunk placed elsewhere during a search (a flush, the
      // other isolate) was not searched for: it is searched now, and the
      // chunk written again. Each round searches at least one more
      // Message-ID of the chunk ([searched]), so this ends.
      for (;;) {
        await refreshPending();
        await search(chunkMids);
        try {
          await _db.transaction(() async {
            await refreshPending();
            final unsearched =
                (await needSearch(chunkMids)).difference(searched);
            if (unsearched.isNotEmpty) throw _FetchAnswerOutdated(mailboxPath);
            for (final msg in chunk) {
              final envelope = msg.envelope;
              if (envelope == null) {
                log(
                  'IMAP: skipping message with no envelope (uid=${msg.uid}, mailbox=$mailboxPath)',
                );
                continue;
              }
              final uid = msg.uid;
              if (uid == null) {
                log('IMAP: skipping message with no uid (mailbox=$mailboxPath)');
                continue;
              }
              // The row the server's message already has, found by where the
              // server has it, never by the shown folder: behind a queued move
              // that is already the destination (SYNC-REDESIGN.md §8 phase 2).
              // Without one, the message gets a new row with a new id.
              final msgId = normaliseMessageId(envelope.messageId);
              final atLocation = await _rowAtImapLocation(
                account.id,
                mailboxPath,
                uid,
                uidValidity: uidValidity,
              );
              // A row recorded without a UIDVALIDITY matches this UID under any
              // one; when it holds another mail (its Message-ID differs), the UID
              // was reused: it is not this mail's row, and must not take its
              // headers over its own body and attachments. The deletion
              // reconcile marks it gone once a stamped row holds the UID.
              final storedMsgId = normaliseMessageId(atLocation?.messageId);
              final reused = atLocation != null &&
                  atLocation.srvUidValidity == null &&
                  uidValidity != null &&
                  uidValidity != 0 &&
                  msgId != null &&
                  storedMsgId != null &&
                  storedMsgId != msgId;
              // No row at this location: after a UIDVALIDITY change, the row the
              // mail had under the old one, matched by its Message-ID (unique on
              // both sides), takes it and keeps its id, body and attachments.
              final known = (reused ? null : atLocation) ??
                  await _adoptRematch(
                    read,
                    candidates[msgId],
                    mailboxPath: mailboxPath,
                    uid: uid,
                    uidValidity: validity,
                    rematched: rematched,
                  );
              // Don't bring back, as a new row, a mail the user moved or deleted
              // from here: its row has left this location (a move's answer
              // relocated it), but the change is still queued, being sent or
              // acked. `UID lastUid+1:*` can even return a UID smaller than
              // `lastUid+1` because RFC 3501 §6.4.4 reverses `n:*` to `*:n` when
              // `n` exceeds the largest UID. A row still recorded here keeps its
              // pending change folded over what is written below.
              if (known == null && pendingByUid.containsKey(uid)) {
                log(
                  'IMAP: skipping insert for uid=$uid in $mailboxPath '
                  '(${pendingByUid[uid]!.state} ${pendingByUid[uid]!.changeType})',
                );
                continue;
              }
              // The same when the UID cannot tell: a change queued under an
              // older UIDVALIDITY of this folder (its UID names another mail now),
              // or a row of this Message-ID placed elsewhere after this FETCH
              // started (a move sent from where the user saw the mail). The
              // answer lists a mail that a search sent after it no longer finds
              // at this UID: the answer predates the move or delete. A copy still
              // there (a second one that arrived, a change not applied yet) is
              // found by the search and gets its row.
              final nowUids = msgId == null ? null : nowUidsByMessageId[msgId];
              if (known == null && nowUids != null && !nowUids.contains(uid)) {
                log(
                  'IMAP: skipping insert for uid=$uid in $mailboxPath (the '
                  'folder no longer has its Message-ID there: an answer from '
                  'before a move or delete of it)',
                );
                continue;
              }
              bytes += msg.size ?? 0;
              final emailId = known?.id ?? _newId(account.id);
              final serverEmailId = serverEmailIdByUid[uid];
              final inReplyTo = normaliseMessageId(envelope.inReplyTo);
              final refs =
                  normaliseReferences(msg.getHeaderValue('References'));
              final listUnsubscribe =
                  msg.getHeaderValue('List-Unsubscribe')?.trim();
              // Re-decode Subject from the raw header enough_mail stashed on the
              // message during envelope parsing (#418). `envelope.subject` uses
              // MailCodec.decodeHeader, which leaves stray spaces around ü/ö/ä
              // when adjacent encoded-words differ in charset case or are folded
              // with a tab.
              final subject = decodeMailHeader(msg.getHeaderValue('Subject')) ??
                  envelope.subject;
              final threadId = _computeThreadId(
                    messageId: msgId,
                    inReplyTo: inReplyTo,
                    references: refs,
                    subject: subject,
                    date: envelope.date,
                  ) ??
                  emailId;
              affectedThreads.add(threadId);

              final keywords = ServerKeywords.imap(msg.flags);

              final isNew = known == null;
              final headers = ServerRowHeaders(
                uid: uid,
                subject: subject,
                sentAt: envelope.date,
                // The server's arrival time, like JMAP `receivedAt`. Never
                // the local fetch time when the server knows better: mail
                // without a Date header used to be re-dated to "now" on every
                // re-fetch, so a resync or reinstall moved it to the top.
                receivedAt: parseImapDateTime(msg.internalDate) ??
                    envelope.date ??
                    DateTime.now(),
                fromJson: _encodeAddresses(envelope.from),
                toJson: _encodeAddresses(envelope.to),
                ccJson: _encodeAddresses(envelope.cc),
                replyToJson: _encodeAddresses(envelope.replyTo),
                bccJson: _encodeAddresses(envelope.bcc),
                sizeBytes: msg.size,
                preview: previewFromSnippet(msg, previewSnippetByUid[uid]),
                // enough_mail counts parts with Content-Disposition: attachment;
                // JMAP's hasAttachment (below) is server-defined, so the two
                // protocols may disagree on e.g. inline images.
                hasAttachment: msg.hasAttachments(),
                threadId: threadId,
                messageId: msgId,
                inReplyTo: inReplyTo,
                references: refs,
                listUnsubscribeHeader: listUnsubscribe,
                // A previously captured id stays when this fetch could not read
                // one (null is not written).
                serverEmailId: serverEmailId,
                srvUid: uid,
                srvUidValidity: validity,
              );
              // The read/star/snooze state and the folder only through the
              // server-write gate: with the row's other server facts for a new
              // row, else on their own (a whole-row write would also overwrite the
              // user's pending values, and a moved mail would jump back).
              if (isNew) {
                await _state.insertServerRow(
                  headers,
                  id: emailId,
                  accountId: account.id,
                  mailboxPath: mailboxPath,
                  keywords: keywords,
                  seq: read.seq,
                );
              } else {
                await _state.writeServerHeaders(emailId, headers);
                // The mail is here: a row marked gone by an older read shows again.
                final moved = await read.writeLocation(emailId, mailboxPath);
                if (moved != null && moved.changed) {
                  hiddenOrMovedThreads
                    ..add((moved.before, known.threadId ?? emailId))
                    ..add((moved.after, threadId));
                }
                await read.write(emailId, keywords);
              }
              if (msgId != null) {
                dissolveCandidates.add((emailId, msgId, isNew));
              }
              if (isNew) newlyStored.add((emailId, subject, msg.size));
            }
          });
          break;
        } on _FetchAnswerOutdated catch (e) {
          log('IMAP: $e; searching again before this chunk is written');
        }
      }
      // Outside the transaction: the app log writes through the same
      // database.
      for (final (emailId, subject, size) in newlyStored) {
        _logEmailFetched(
          emailId: emailId,
          accountId: account.id,
          mailboxPath: mailboxPath,
          protocol: 'imap',
          subject: subject,
          bytes: size,
        );
      }
      for (final tid in affectedThreads) {
        await _updateThread(account.id, mailboxPath, tid);
      }
      for (final (shownIn, tid) in hiddenOrMovedThreads) {
        await _updateThread(account.id, shownIn, tid);
      }
      if (dissolveCandidates.isNotEmpty && await _hasWaitingRows(account.id)) {
        for (final (emailId, msgId, isNew) in dissolveCandidates) {
          await _matchArrival(
            account.id,
            mailboxPath,
            emailId,
            msgId,
            isNew: isNew,
          );
        }
      }
    }
    return bytes;
  }

  /// Of [messageIds], those a row of [accountId] has whose location a read
  /// or an ack later than [seq] wrote.
  Future<Set<String>> _messageIdsPlacedSince(
    String accountId,
    List<String> messageIds,
    int seq,
  ) async {
    final placed = <String>{};
    for (var i = 0; i < messageIds.length; i += 500) {
      final chunk = messageIds.sublist(i, math.min(i + 500, messageIds.length));
      final rows = await (_db.selectOnly(_db.emails)
            ..addColumns([_db.emails.messageId])
            ..where(
              _db.emails.accountId.equals(accountId) &
                  _db.emails.messageId.isIn(chunk) &
                  _db.emails.srvLocationSeq.isBiggerThanValue(seq),
            ))
          .get();
      for (final row in rows) {
        final mid = normaliseMessageId(row.read(_db.emails.messageId));
        if (mid != null) placed.add(mid);
      }
    }
    return placed;
  }

  /// The UIDs the selected folder [mailboxPath] has mails with Message-ID
  /// [messageId] under, by `UID SEARCH HEADER Message-ID` now; null when
  /// the search failed (a lost connection is rethrown).
  Future<Set<int>?> _uidsNowByMessageId(
    imap.ImapClient client,
    String mailboxPath,
    String messageId,
  ) async {
    try {
      return (await uidsByMessageId(client, messageId)).toSet();
    } catch (e) {
      if (isImapConnectionLost(e)) rethrow;
      log('IMAP: Message-ID search for $messageId in $mailboxPath failed: $e');
      return null;
    }
  }

  /// The rows of [mailboxPath] the full fetch may re-match by Message-ID
  /// (SYNC-REDESIGN.md §6), by normalised Message-ID: rows of the folder
  /// without a UID (released by a UIDVALIDITY change,
  /// [EmailStateWriter.releaseFolderForRematch]) whose Message-ID exactly
  /// one such row and exactly one fetched mail have ([onServer]: how many
  /// fetched mails have each Message-ID). A row without a
  /// Message-ID, or with one shared by another row or server mail, is not
  /// matched: it is swept, and the mail comes back as a new row.
  Future<Map<String, Email>> _rematchCandidates(
    String accountId,
    String mailboxPath,
    Map<String, int> onServer,
  ) async {
    final rows = await (_db.select(_db.emails)
          ..where(
            (t) =>
                t.accountId.equals(accountId) &
                t.srvMailboxPath.equals(mailboxPath) &
                t.srvUid.isNull() &
                t.isLocal.equals(false) &
                t.messageId.isNotNull(),
          ))
        .get();
    if (rows.isEmpty) return const {};
    final byMid = <String, List<Email>>{};
    for (final row in rows) {
      final mid = normaliseMessageId(row.messageId);
      if (mid == null) continue;
      (byMid[mid] ??= []).add(row);
    }
    return {
      for (final MapEntry(key: mid, value: matches) in byMid.entries)
        if (matches.length == 1 && onServer[mid] == 1) mid: matches.single,
    };
  }

  /// Gives [candidate] (from [_rematchCandidates]) the location [uid] in
  /// [mailboxPath] under [uidValidity], as [read] found its mail there
  /// ([KeywordRead.adoptImapLocation]), and points its queued changes at
  /// the new UID and UIDVALIDITY. Returns the row, or null when there is
  /// no candidate or it was not written (a later read or a move's answer
  /// placed it meanwhile): the mail then gets a new row.
  Future<Email?> _adoptRematch(
    KeywordRead read,
    Email? candidate, {
    required String mailboxPath,
    required int uid,
    required int? uidValidity,
    required Set<String>? rematched,
  }) async {
    if (candidate == null || rematched == null) return null;
    if (rematched.contains(candidate.id)) return null;
    final adopted = await read.adoptImapLocation(
      candidate.id,
      mailboxPath: mailboxPath,
      uid: uid,
      uidValidity: uidValidity,
    );
    if (!adopted) return null;
    // The queued changes still name the old UID (the row's `uid` until
    // now) under the old UIDVALIDITY.
    await _rewritePendingChangeUids(
      resourceId: candidate.id,
      mailboxPath: mailboxPath,
      newUid: uid,
      oldUid: candidate.uid,
      uidValidity: uidValidity,
    );
    rematched.add(candidate.id);
    return candidate;
  }

  /// The sync state recording that the re-match of [mailboxPath] waits
  /// ([_deferRematch]). Not an `IMAP:` key: those are folder checkpoints
  /// to a force resync.
  static String _rematchDeferredKey(String mailboxPath) =>
      'RematchDeferred:IMAP:$mailboxPath';

  /// After the full fetch of [mailboxPath] left the rows [unlocated]
  /// without a UID (its sweep was skipped: the server [listed] no mail
  /// although SELECT counts [exists]). Returns true while the re-match
  /// waits: the caller keeps the old checkpoint, so the next sync is a
  /// full fetch again, never an incremental one that would store every mail
  /// next to them. App Log warn `sync.uidvalidity_rematch_deferred` once
  /// per folder and UIDVALIDITY ([uidValidity]), with a marker in
  /// `sync_states`.
  ///
  /// It waits at most [_rematchDeferLimit] and [_rematchDeferAttempts]
  /// full fetches: then the rows are marked gone and deleted under the
  /// clean-up rule (a row with a change of the user's stays until that
  /// settles), App Log warn `sync.uidvalidity_rematch_given_up`, and false
  /// is returned, so the checkpoint is saved and the folder syncs as usual
  /// (any mail the server lists later comes back as a new row).
  Future<bool> _deferRematch(
    String accountId,
    String mailboxPath, {
    required int uidValidity,
    required List<String> unlocated,
    required int listed,
    required int? exists,
  }) async {
    final key = _rematchDeferredKey(mailboxPath);
    final raw = await _loadSyncState(accountId, key);
    Map<String, dynamic>? marker;
    if (raw != null) {
      try {
        marker = jsonDecode(raw) as Map<String, dynamic>;
      } catch (_) {
        marker = null;
      }
    }
    final now = _now();
    final same = marker != null && marker['rematchUidValidity'] == uidValidity;
    final since =
        same ? DateTime.tryParse(marker['since'] as String? ?? '') ?? now : now;
    final attempts = (same ? marker['attempts'] as int? ?? 0 : 0) + 1;
    if (attempts < _rematchDeferAttempts ||
        now.difference(since) < _rematchDeferLimit) {
      await _saveSyncState(
        accountId,
        key,
        jsonEncode({
          'rematchUidValidity': uidValidity,
          'since': since.toIso8601String(),
          'attempts': attempts,
        }),
      );
      if (!same) {
        unawaited(
          _appLogger?.warn(
            'sync.uidvalidity_rematch_deferred',
            '${unlocated.length} cached mail(s) of $mailboxPath have no '
                'server UID and the folder could not be enumerated (the '
                'server listed $listed mail(s) of ${exists ?? '?'}): they '
                'are kept as they are and matched again at the next sync',
            accountId: accountId,
            mailboxPath: mailboxPath,
            data: {
              'emailIds': unlocated.take(100).toList(),
              'listed': listed,
              'exists': exists,
              'uidValidity': uidValidity,
            },
          ),
        );
      }
      return true;
    }
    final rows = await (_db.select(_db.emails)
          ..where((t) => t.id.isIn(unlocated) & t.srvUid.isNull()))
        .get();
    final read = await _state.beginRead(accountId);
    final marked = await read.markGone([for (final row in rows) row.id]);
    await _settleGoneRows(accountId, rows, marked);
    await _clearSyncState(accountId, key);
    unawaited(
      _appLogger?.warn(
        'sync.uidvalidity_rematch_given_up',
        'The server renumbered $mailboxPath and has not listed its mail for '
            '$attempts syncs since ${since.toIso8601String()}: '
            '${marked.length} cached mail(s) that could not be matched are '
            'removed (a mail with a queued change stays until the change '
            'is applied or fails); mail the server lists later comes back '
            'as new',
        accountId: accountId,
        mailboxPath: mailboxPath,
        data: {
          'emailIds': marked.take(100).toList(),
          'attempts': attempts,
          'since': since.toIso8601String(),
        },
      ),
    );
    return false;
  }

  /// The rows of [mailboxPath] the server has (not gone, not virtual) whose
  /// UID is not known: released by a UIDVALIDITY change and not matched
  /// yet, or one whose location another mail took.
  Future<List<String>> _unlocatedRowIds(
    String accountId,
    String mailboxPath,
  ) =>
      (_db.selectOnly(_db.emails)
            ..addColumns([_db.emails.id])
            ..where(
              _db.emails.accountId.equals(accountId) &
                  _db.emails.srvMailboxPath.equals(mailboxPath) &
                  _db.emails.srvUid.isNull() &
                  _db.emails.srvGone.equals(false) &
                  _db.emails.isLocal.equals(false),
            ))
          .map((r) => r.read(_db.emails.id)!)
          .get();

  /// App Log warn `sync.uidvalidity_refetch_failed`: the full fetch after a
  /// UIDVALIDITY change of [mailboxPath] failed ([error]) after it had
  /// released the rows [released]. Nothing is removed: the rows wait,
  /// shown, without a UID (their body is fetched only by a unique
  /// Message-ID match) until the next sync matches them; [rematched] got
  /// their new UID already.
  void _logRematchInterrupted(
    String accountId,
    String mailboxPath, {
    required Set<String> released,
    required Set<String> rematched,
    required Object error,
  }) {
    unawaited(
      _appLogger?.warn(
        'sync.uidvalidity_refetch_failed',
        'The server renumbered $mailboxPath, and fetching it again failed: '
            '${rematched.length} cached mail(s) were found again so far; '
            'the others (${released.length - rematched.length}) are kept '
            'and matched at the next sync',
        accountId: accountId,
        mailboxPath: mailboxPath,
        error: error,
        data: {
          'released': released.length,
          'rematched': rematched.length,
        },
      ),
    );
  }

  /// App Log warn `sync.uidvalidity_changed` after the full fetch of
  /// [mailboxPath] that followed a UIDVALIDITY change: how many cached rows
  /// were found again by Message-ID ([rematched], with their id, body and
  /// attachments), and of those the sweep marked gone ([swept]: no unique
  /// match, so the mail, if still there, came back as a new row) how many
  /// were removed and which stay for a queued change.
  Future<void> _logUidValidityChanged(
    String accountId,
    String mailboxPath, {
    required Set<String> rematched,
    required List<Email> swept,
  }) async {
    if (rematched.isEmpty && swept.isEmpty) return;
    final sweptIds = [for (final row in swept) row.id];
    final kept = <String>[];
    for (var i = 0; i < sweptIds.length; i += 500) {
      final chunk = sweptIds.sublist(i, math.min(i + 500, sweptIds.length));
      kept.addAll(
        await (_db.selectOnly(_db.emails)
              ..addColumns([_db.emails.id])
              ..where(_db.emails.id.isIn(chunk)))
            .map((r) => r.read(_db.emails.id)!)
            .get(),
      );
    }
    final keptSet = kept.toSet();
    final lost = [
      for (final row in swept)
        if (!keptSet.contains(row.id)) row,
    ];
    final withoutMessageId =
        lost.where((row) => normaliseMessageId(row.messageId) == null).length;
    final found = rematched.length;
    unawaited(
      _appLogger?.warn(
        'sync.uidvalidity_changed',
        'The server renumbered $mailboxPath: $found cached mail(s) found '
            'again by Message-ID (kept with body and attachments), '
            '${lost.length} removed with their cached body and attachments '
            '($withoutMessageId without a Message-ID; the others shared '
            'theirs with another mail, or are gone from the server; a mail '
            'still there comes back as a new row); ${kept.length} mail(s) '
            'with a queued change are kept until the change is applied or '
            'fails',
        accountId: accountId,
        mailboxPath: mailboxPath,
        data: {
          'rematched': found,
          'removed': lost.length,
          'removedWithoutMessageId': withoutMessageId,
          'removedEmailIds': [for (final row in lost.take(100)) row.id],
          'removedSubjects': [
            for (final row in lost.take(20)) row.subject ?? '(no subject)',
          ],
          'keptEmailIds': kept.take(100).toList(),
        },
      ),
    );
  }

  /// Fetches the move-stable server id for every UID in [sequence] when the
  /// server advertises one ([objectIdKind] non-null). Returns an empty map when
  /// unsupported or on any error, so a server that mishandles the raw FETCH
  /// degrades to the UID-based identity scheme instead of failing the sync.
  Future<Map<int, String>> _fetchServerEmailIds(
    imap.ImapClient client,
    imap.MessageSequence sequence,
    ObjectIdKind? objectIdKind,
  ) async {
    if (objectIdKind == null) return const {};
    try {
      return await _fetchObjectIds(client, sequence, objectIdKind);
    } catch (e) {
      log('IMAP: ${objectIdKind.fetchItem} fetch failed, '
          'falling back to UID identity: $e');
      return const {};
    }
  }

  /// Fetches the body prefix used for the offline preview snippet, best-effort.
  ///
  /// Fail-open: a server that rejects the partial fetch leaves rows without a
  /// preview until [getEmailBody] backfills one, which beats failing the sync.
  Future<Map<int, Uint8List>> _fetchPreviewSnippetsSafely(
    imap.ImapClient client,
    imap.MessageSequence sequence,
  ) async {
    try {
      return await _fetchPreviewSnippets(
        client,
        sequence,
        kPreviewSnippetBytes,
      );
    } catch (e) {
      log('IMAP: preview snippet fetch failed, syncing without previews: $e');
      return const {};
    }
  }

  /// `sync_states` key of the read sequence of [mailboxPath]'s last
  /// enumeration that the deletion reconcile applied (`UID SEARCH ALL`).
  static String _folderSearchedKey(String mailboxPath) =>
      'FolderSearched:$mailboxPath';

  /// The row the destination's sync stored for the mail of [row], which
  /// just vanished from [from], when the server gives no move-stable id
  /// (#1313, destination synced first): the only live server row of the
  /// account outside [from] with [row]'s Message-ID, stored or placed by a
  /// read after [searchedBefore] (the enumeration of [from] that still
  /// listed [row]: before then a copy elsewhere was a second copy), and
  /// that can be the same mail ([_RowIdentity._foreignMoveMismatch]). Null
  /// otherwise, or when [searchedBefore] is unknown.
  Future<Email?> _movedCopyByMessageId(
    Email row,
    String from,
    int? searchedBefore,
  ) async {
    final mid = normaliseMessageId(row.messageId);
    if (searchedBefore == null || mid == null) return null;
    final copies = await (_db.select(_db.emails)
          ..where(
            (t) =>
                t.accountId.equals(row.accountId) &
                t.srvGone.equals(false) &
                t.isLocal.equals(false) &
                t.srvMailboxPath.equals(from).not() &
                t.id.equals(row.id).not() &
                (t.messageId.equals(mid) | t.messageId.equals('<$mid>')),
          )
          ..limit(2))
        .get();
    if (copies.length != 1) return null;
    final copy = copies.single;
    final path = copy.srvMailboxPath;
    if (path == null || copy.srvUid == null) return null;
    if (copy.srvLocationSeq <= searchedBefore) return null;
    final mismatch = await _foreignMoveMismatch(row, copy, path);
    if (mismatch != null) {
      _logForeignMoveNotAdopted(row, path, mismatch);
      return null;
    }
    return copy;
  }

  /// Records that a sync of [mailboxPath] that started at read sequence
  /// [startSeq] searched the folder for new mail and fetched it
  /// ([EmailStateWriter.folderSyncedPrefix]): a row gone from another
  /// folder before then whose mail it did not store was not moved here
  /// (#1313).
  Future<void> _markFolderSynced(
    String accountId,
    String mailboxPath,
    int startSeq,
  ) =>
      _saveSyncState(
        accountId,
        '${EmailStateWriter.folderSyncedPrefix}$mailboxPath',
        '$startSeq',
      );

  /// Of [emailIds], the rows vanished from [mailboxPath] with a move,
  /// snooze, unsnooze or delete of the user's out of [mailboxPath] that is
  /// queued, being sent, acked or parked. Not one the flush found
  /// addressing a UID already gone ([_srcVanishedKey]): it was never
  /// applied, so it cannot explain the mail's absence (#1327). Nor one out
  /// of another folder: an acked move into [mailboxPath] whose new UID was
  /// learnt put the mail here, so its vanishing from here is another
  /// client's doing, and the row must wait for (or be matched to) the
  /// mail's new place like any other (see #1402). Nor a move whose source
  /// is its destination: another client moved the mail there first, the
  /// carry-over pointed the move at it ([_rewritePendingChangeUids]) and
  /// the flush acked it as already done; it took nothing out.
  Future<Set<String>> _rowsWithPlacementChange(
    List<String> emailIds,
    String mailboxPath,
  ) async {
    final found = <String>{};
    for (var i = 0; i < emailIds.length; i += 500) {
      final chunk = emailIds.sublist(i, math.min(i + 500, emailIds.length));
      final rows = await (_db.select(_db.pendingChanges)
            ..where(
              (t) =>
                  t.resourceId.isIn(chunk) &
                  t.changeType.isIn(_placementChangeTypes) &
                  t.state.isIn(
                    const [..._liveStates, _ackedState, _parkedState],
                  ),
            ))
          .get();
      found.addAll([
        for (final r in rows)
          if (_takesOutOf(r, mailboxPath) &&
              (r.state == _ackedState || !_addressesVanishedUid(r)))
            r.resourceId,
      ]);
    }
    return found;
  }

  /// Whether [accountId] has any row that may wait for its server copy
  /// ([_Counterparts._matchArrival]): a local virtual row (#545, #918), a
  /// row gone from its source (an acked move waiting for its destination
  /// copy), or one without a server location (a JMAP mail whose id is
  /// unknown). A one-shot guard so sync's per-message match is skipped
  /// entirely in the common case.
  Future<bool> _hasWaitingRows(String accountId) async {
    final row = await (_db.selectOnly(_db.emails)
          ..addColumns([_db.emails.id])
          ..where(
            _db.emails.accountId.equals(accountId) &
                (_db.emails.isLocal.equals(true) |
                    _db.emails.srvGone.equals(true) |
                    (_db.emails.srvUid.isNull() &
                        _db.emails.srvJmapId.isNull())),
          )
          ..limit(1))
        .getSingleOrNull();
    return row != null;
  }

  // UIDs in [mailboxPath] that have a local delete, move, snooze or
  // unsnooze queued, being sent or acked (applied, not yet confirmed by a
  // later read), with that change. Used by the IMAP fetch path to avoid
  // re-inserting rows the user has already removed from there (#1269). A
  // failed change is not counted: the server's copy is shown again.
  // Neither is one stamped with another [uidValidity] than the folder's
  // current one: its UID names another mail now. Such a change is returned
  // by the Message-ID it was queued for instead (`byStaleMessageId`), since
  // a renumbered folder knows its mail by that only (#1314).
  Future<
      ({
        Map<int, PendingChangeRow> byUid,
        Map<String, PendingChangeRow> byStaleMessageId,
      })> _pendingDeleteOrMoveUids(
    String accountId,
    String mailboxPath, {
    int? uidValidity,
  }) async {
    final rows = await (_db.select(_db.pendingChanges)
          ..where(
            (t) =>
                t.accountId.equals(accountId) &
                t.state.isIn(const [..._liveStates, _ackedState]) &
                t.resourceType.equals('Email') &
                t.changeType.isIn(_placementChangeTypes),
          ))
        .get();
    final byUid = <int, PendingChangeRow>{};
    final byStaleMessageId = <String, PendingChangeRow>{};
    for (final r in rows) {
      try {
        final payload = jsonDecode(r.payload) as Map<String, dynamic>;
        // Snooze and unsnooze name their source `src`.
        if ((payload['mailboxPath'] ?? payload['src']) != mailboxPath) {
          continue;
        }
        // Its UID is the one from before a queued move, not this folder's:
        // it may be another mail's here, which must not be skipped (#1266).
        if (payload[_uidAfterMoveKey] == true) continue;
        final stamped = payload['uidValidity'];
        if (uidValidity != null && stamped is int && stamped != uidValidity) {
          // Only one being sent or applied: a pending one's row is still
          // here, re-matched by the full fetch.
          final mid = normaliseMessageId(payload['messageId'] as String?);
          if (mid != null &&
              (r.state == _inflightState || r.state == _ackedState)) {
            byStaleMessageId[mid] = r;
          }
          continue;
        }
        final uid = payload['uid'];
        if (uid is int) byUid[uid] = r;
      } catch (_) {
        // Malformed payload — skip.
      }
    }
    return (byUid: byUid, byStaleMessageId: byStaleMessageId);
  }

  Future<Map<String, dynamic>?> _loadImapCheckpoint(
    String accountId,
    String resourceType,
  ) async {
    final raw = await _loadSyncState(accountId, resourceType);
    if (raw == null) return null;
    return jsonDecode(raw) as Map<String, dynamic>;
  }

  /// The UIDVALIDITY of IMAP folder [mailboxPath] as its sync checkpoint
  /// knows it; null when unknown (never synced, or the server sent none).
  Future<int?> _knownUidValidity(String accountId, String mailboxPath) async {
    final checkpoint =
        await _loadImapCheckpoint(accountId, 'IMAP:$mailboxPath');
    final validity = checkpoint?['uidValidity'];
    return validity is int && validity != 0 ? validity : null;
  }

  Future<void> _saveImapCheckpoint(
    String accountId,
    String resourceType,
    int uidValidity,
    int lastUid, {
    int? highestModSeq,
    int? uidNext,
    int? exists,
  }) async {
    final data = <String, dynamic>{
      'uidValidity': uidValidity,
      'lastUid': lastUid,
    };
    if (highestModSeq != null) data['highestModSeq'] = highestModSeq;
    // What SELECT reported, for the IDLE wait's catch-up check
    // ([lastImapMailboxState]).
    if (uidNext != null) data['uidNext'] = uidNext;
    if (exists != null) data['exists'] = exists;
    await _saveSyncState(accountId, resourceType, jsonEncode(data));
  }

  Future<void> _reconcileDeletedImapForTest(
    String accountId,
    String mailboxPath,
    List<int> serverUids, {
    int? serverMessageCount,
  }) async {
    await _reconcileDeletedImap(
      accountId,
      mailboxPath,
      serverUids,
      serverMessageCount: serverMessageCount,
      read: await _state.beginRead(accountId),
    );
  }

  /// The location read of [mailboxPath]'s `UID SEARCH ALL` ([read], taken
  /// before the search): every row the server has there (by
  /// `srv_mailbox_path`, wherever it is shown) is confirmed present or,
  /// when its UID is missing, carried over to its moved copy or marked gone
  /// ([KeywordRead.markGone]); acked changes settle. A row marked gone is
  /// deleted only when it has no change left ([EmailStateWriter.cleanUpGone]):
  /// one the user still has a change queued for stays until that change
  /// settles (SYNC-REDESIGN.md §2, clean-up rule).
  ///
  /// A row counts as present only under the folder's UIDVALIDITY
  /// ([uidValidity], else the checkpoint's): a row stamped with another one
  /// is gone (its UID names another mail now), and an unstamped row only
  /// while no row stamped with the current one holds its UID (else it is a
  /// stale duplicate).
  ///
  /// [complete]: every UID of [serverUids] was fetched after [read] was
  /// taken (the full fetch), so each row the server still has there was
  /// written by a later read. The selection is then every row of the folder
  /// not marked gone yet (`srv_gone = 0`), not only the rows with a UID
  /// (`srv_uid IS NOT NULL`): a row without a UID could not be found by the
  /// fetch, so it is gone (or a stale duplicate of the row the fetch
  /// stored), unless a read after [read] placed it (SYNC-REDESIGN.md §6, the
  /// sweep of a force resync). Returns the rows marked gone, as read
  /// before.
  Future<List<Email>> _reconcileDeletedImap(
    String accountId,
    String mailboxPath,
    List<int> serverUids, {
    int? serverMessageCount,
    required KeywordRead read,
    bool complete = false,
    int? uidValidity,
  }) async {
    // The rows the server has in this folder, wherever they are shown: a
    // UID names a message only in its server folder. A row without a UID
    // (local, or its location taken by another mail) cannot be checked,
    // except after a complete fetch.
    final localRows = await (_db.select(_db.emails)
          ..where(
            (t) =>
                t.accountId.equals(accountId) &
                t.srvMailboxPath.equals(mailboxPath) &
                (complete ? t.srvGone.equals(false) : t.srvUid.isNotNull()) &
                t.isLocal.equals(false),
          ))
        .get();

    // Guard: an empty `UID SEARCH ALL` is ambiguous — it can mean the mailbox
    // really is empty, or that the response was incomplete (network glitch,
    // buggy IMAP server). Distinguish the two using the authoritative EXISTS
    // count from the SELECT response:
    //   • EXISTS == 0  → the folder genuinely has no messages. Trust it and
    //     reconcile, so a folder emptied on the server (e.g. the last message
    //     was deleted/moved to Trash via another account or client) also
    //     clears locally instead of leaving a phantom row behind.
    //   • EXISTS  > 0  (or unknown) → the server claims messages exist but the
    //     search returned none. That's the suspicious case; skip to avoid
    //     wiping the cache on a bad response.
    if (serverUids.isEmpty && localRows.isNotEmpty && serverMessageCount != 0) {
      log(
        '_reconcileDeletedImap: skipping — server returned 0 UIDs for '
        '$mailboxPath but local DB has ${localRows.length} emails '
        '(EXISTS=${serverMessageCount ?? '?'})',
      );
      return const [];
    }

    final serverUidSet = serverUids.toSet();
    final validity =
        uidValidity ?? await _knownUidValidity(accountId, mailboxPath);
    // UIDs a row stamped with the folder's UIDVALIDITY holds: an unstamped
    // row at one of them is a stale duplicate, not that mail.
    final stampedUids = {
      for (final row in localRows)
        if (validity != null && row.srvUidValidity == validity) row.srvUid,
    };
    bool isPresent(Email row) {
      if (!serverUidSet.contains(row.srvUid)) return false;
      if (validity == null) return true;
      final stamp = row.srvUidValidity;
      if (stamp == null) return !stampedUids.contains(row.srvUid);
      return stamp == validity;
    }

    // Whether a vanished row may wait for (or be matched by Message-ID to)
    // a foreign move's destination: not a row without a UID or stamped
    // with another UIDVALIDITY than the folder's (a stale duplicate),
    // without a Message-ID (nothing to match it by), or whose absence the
    // user's own move or delete explains (its change settles it, as
    // before); nor one of All Mail (Gmail: its mail vanishes when it is
    // deleted) or Drafts (an edited draft comes back with the same
    // Message-ID and another text).
    final role = await _mailboxRole(accountId, mailboxPath);
    final absent = [
      for (final row in localRows)
        if (!isPresent(row)) row.id,
    ];
    final ownPlacement = role != 'all' && role != 'drafts' && absent.isNotEmpty
        ? await _rowsWithPlacementChange(absent, mailboxPath)
        : const <String>{};
    bool mayWait(Email row) =>
        role != 'all' &&
        role != 'drafts' &&
        row.srvUid != null &&
        (validity == null || row.srvUidValidity == validity) &&
        !ownPlacement.contains(row.id) &&
        normaliseMessageId(row.messageId) != null;
    // The read of this folder's previous complete enumeration: a row it
    // found here, and a copy stored elsewhere by a later read, are the
    // same mail moved by another client while this folder was not synced.
    final searchedBefore = int.tryParse(
      await _loadSyncState(accountId, _folderSearchedKey(mailboxPath)) ?? '',
    );

    final present = <Email>[];
    final gone = <Email>[];
    for (final row in localRows) {
      if (isPresent(row)) {
        present.add(row);
        continue;
      }
      // A message that vanished from this folder but reappeared under a
      // different folder with the same move-stable server id (RFC 8474
      // EMAILID / Gmail X-GM-MSGID) was moved, not deleted. Its row
      // carries over to the new location with its id, body and
      // references, as after a move we made ourselves (#589); the row
      // sync stored there is merged into it. Correct for Gmail/COPY too:
      // those keep the message in the source folder, so no vanish fires.
      final copy = await _movedCopyOf(row, mailboxPath, serverUidSet);
      if (copy != null) {
        final carried = await _carryOverMovedRow(
          row: row,
          copy: copy,
          vanishedFrom: mailboxPath,
          readSeq: read.seq,
        );
        if (carried.dropped case final dropped?) {
          _logMovedRowCarriedOver(
            row,
            dropped,
            from: mailboxPath,
            retargeted: carried.retargeted,
          );
          await _updateThread(accountId, mailboxPath, row.threadId ?? row.id);
        }
        if (carried.kept) continue;
      }
      // Without a move-stable id: the destination synced first and stored
      // the mail as a new row, which a unique Message-ID match finds
      // (#1313). The vanished row keeps its id, body and attachments.
      final byMessageId = copy == null && mayWait(row)
          ? await _movedCopyByMessageId(row, mailboxPath, searchedBefore)
          : null;
      if (byMessageId != null) {
        final carried = await _carryOverMovedRow(
          row: row,
          copy: byMessageId,
          vanishedFrom: mailboxPath,
          readSeq: read.seq,
        );
        if (carried.dropped case final dropped?) {
          _logForeignMoveAdopted(
            row,
            dropped,
            from: mailboxPath,
            to: dropped.srvMailboxPath ?? dropped.mailboxPath,
            destinationFirst: true,
            retargeted: carried.retargeted,
          );
          await _updateThread(accountId, mailboxPath, row.threadId ?? row.id);
          continue;
        }
      }
      gone.add(row);
    }
    // An incremental reconcile does not select rows without a UID. One left
    // released by a UIDVALIDITY change (whose re-match was skipped) would
    // stay next to the row the new-mail fetch stored for its mail, for
    // good. It is swept once every mail the server lists has a row of its
    // own: then it holds none of them.
    final unlocatedSwept = <Email>[];
    if (!complete && serverUidSet.isNotEmpty) {
      final covered = {for (final row in present) row.srvUid};
      if (serverUidSet.every(covered.contains)) {
        unlocatedSwept.addAll(
          await (_db.select(_db.emails)
                ..where(
                  (t) =>
                      t.accountId.equals(accountId) &
                      t.srvMailboxPath.equals(mailboxPath) &
                      t.srvUid.isNull() &
                      t.srvGone.equals(false) &
                      t.isLocal.equals(false),
                ))
              .get(),
        );
        gone.addAll(unlocatedSwept);
      }
    }
    final shown =
        await read.confirmPresent([for (final row in present) row.id]);
    for (final row in present) {
      if (!shown.contains(row.id)) continue;
      await _rethreadRow(row.id);
    }
    // A mail that vanished from here may have been moved by another client
    // to a folder not synced since (the source synced first, #1313): its
    // row waits, hidden, for that folder's sync to adopt it by Message-ID
    // ([_RowIdentity._adoptForeignMove]); [_Sync._expireForeignMoveWaits]
    // ends the wait ([mayWait] above says which rows).
    final waiting = {
      for (final row in gone)
        if (!unlocatedSwept.contains(row) && mayWait(row)) row.id,
    };
    final plain = [
      for (final row in gone)
        if (!waiting.contains(row.id)) row.id,
    ];
    final marked = {
      if (plain.isNotEmpty) ...await read.markGone(plain),
      if (waiting.isNotEmpty)
        ...await read.markGone(waiting, awaitForeignMove: true),
    };
    await _settleGoneRows(accountId, gone, marked);
    await _saveSyncState(
      accountId,
      _folderSearchedKey(mailboxPath),
      '${read.seq}',
    );
    final unlocatedMarked = [
      for (final row in unlocatedSwept)
        if (marked.contains(row.id)) row,
    ];
    if (unlocatedMarked.isNotEmpty) {
      unawaited(
        _appLogger?.warn(
          'sync.unlocated_swept',
          '${unlocatedMarked.length} cached mail(s) of $mailboxPath without '
              'a known server UID are removed: every mail the server lists '
              'there has a row of its own (a mail with a queued change '
              'stays until the change is applied or fails)',
          accountId: accountId,
          mailboxPath: mailboxPath,
          data: {
            'emailIds': [for (final row in unlocatedMarked.take(100)) row.id],
            'subjects': [
              for (final row in unlocatedMarked.take(20))
                row.subject ?? '(no subject)',
            ],
          },
        ),
      );
    }
    return [
      for (final row in gone)
        if (marked.contains(row.id)) row,
    ];
  }
}
