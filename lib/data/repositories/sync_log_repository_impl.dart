import 'package:drift/drift.dart';

import 'package:sharedinbox/core/repositories/sync_log_repository.dart';
import 'package:sharedinbox/data/db/database.dart';

/// The most failed cycles [SyncLogRepositoryImpl._offlineGraceOver] reads:
/// the sync backoff (5 s doubling to 15 min) fits about ten into
/// [offlineGracePeriod].
const _offlineStreakRows = 50;

class SyncLogRepositoryImpl implements SyncLogRepository {
  SyncLogRepositoryImpl(this._db, {this.trimChunkSize = 500});

  /// How many sync logs [trim] removes per (short) write transaction.
  final int trimChunkSize;

  final AppDatabase _db;

  @override
  Future<int> log({
    required String accountId,
    required bool success,
    String? errorMessage,
    String? stackTrace,
    bool isPermanent = false,
    bool offline = false,
    required String protocol,
    required int emailsFetched,
    required int emailsSkipped,
    required int mailboxesSynced,
    required int pendingFlushed,
    required int bytesTransferred,
    required DateTime startedAt,
    required DateTime finishedAt,
    List<MailboxSyncStats> mailboxStats = const [],
    String? protocolLog,
  }) async {
    var logId = 0;
    try {
      await _db.transaction(() async {
        final result = success
            ? 'ok'
            : offline && !await _offlineGraceOver(accountId, startedAt)
                ? 'offline'
                : 'error';
        logId = await _db.into(_db.syncLogs).insert(
              SyncLogsCompanion.insert(
                accountId: accountId,
                result: result,
                errorMessage: Value(errorMessage),
                errorStackTrace: Value(stackTrace),
                isPermanent: Value(isPermanent),
                protocol: Value(protocol),
                itemsSynced: Value(emailsFetched),
                emailsSkipped: Value(emailsSkipped),
                mailboxesSynced: Value(mailboxesSynced),
                pendingFlushed: Value(pendingFlushed),
                bytesTransferred: Value(bytesTransferred),
                startedAt: startedAt,
                finishedAt: finishedAt,
                protocolLog: Value(protocolLog),
              ),
            );
        for (final s in mailboxStats) {
          await _db.into(_db.syncLogMailboxes).insert(
                SyncLogMailboxesCompanion.insert(
                  syncLogId: logId,
                  mailboxPath: s.mailboxPath,
                  fetched: Value(s.fetched),
                  skipped: Value(s.skipped),
                  bytesTransferred: Value(s.bytesTransferred),
                  durationMs: Value(s.duration?.inMilliseconds),
                  mailboxName: Value(s.mailboxName),
                  mailboxDisplayPath: Value(s.mailboxDisplayPath),
                  errorMessage: Value(s.error),
                ),
              );
        }
      });
    } catch (e) {
      // The account was removed while its sync ran: no entry to keep.
      if (!isForeignKeyViolation(e)) rethrow;
      return 0;
    }
    return logId;
  }

  /// True when [accountId]'s cycles have been failing for
  /// [offlineGracePeriod] by a cycle starting at [startedAt]: the run of
  /// logged failures since its newest `ok` (in insert order) that reaches up
  /// to [startedAt] without a pause longer than [offlineStreakGap] began
  /// that long ago.
  Future<bool> _offlineGraceOver(String accountId, DateTime startedAt) async {
    final lastOk = await (_db.selectOnly(_db.syncLogs)
          ..addColumns([_db.syncLogs.id.max()])
          ..where(
            _db.syncLogs.accountId.equals(accountId) &
                _db.syncLogs.result.equals('ok'),
          ))
        .map((r) => r.read(_db.syncLogs.id.max()))
        .getSingle();
    final t = _db.syncLogs;
    // Only the times, newest first, and only as many as the backoff can
    // fit in the grace period (about ten): an account failing for days
    // must not read all its rows on every cycle.
    final failures = await (_db.selectOnly(t)
          ..addColumns([t.startedAt, t.finishedAt])
          ..where(
            t.accountId.equals(accountId) & t.id.isBiggerThanValue(lastOk ?? 0),
          )
          ..orderBy([OrderingTerm.desc(t.id)])
          ..limit(_offlineStreakRows))
        .map((r) => (start: r.read(t.startedAt)!, end: r.read(t.finishedAt)!))
        .get();
    var streakStart = startedAt;
    for (final row in failures) {
      if (streakStart.difference(row.end) > offlineStreakGap) break;
      if (row.start.isBefore(streakStart)) streakStart = row.start;
      if (startedAt.difference(streakStart) >= offlineGracePeriod) return true;
    }
    return false;
  }

  @override
  Stream<List<SyncLogEntry>> observeSyncLogs(String accountId) {
    final logsQuery = _db.select(_db.syncLogs)
      ..where((t) => t.accountId.equals(accountId))
      ..orderBy([(t) => OrderingTerm.desc(t.startedAt)])
      ..limit(100);

    return logsQuery.watch().asyncMap((rows) async {
      final entries = <SyncLogEntry>[];
      for (final r in rows) {
        // Sort by mailbox_name when present (JMAP labels) and fall back to
        // mailbox_path so pre-v44 rows still produce a stable order.
        final mailboxRows = await (_db.select(_db.syncLogMailboxes)
              ..where((t) => t.syncLogId.equals(r.id))
              ..orderBy([
                (t) => OrderingTerm.asc(t.mailboxDisplayPath),
                (t) => OrderingTerm.asc(t.mailboxName),
                (t) => OrderingTerm.asc(t.mailboxPath),
              ]))
            .get();
        entries.add(
          SyncLogEntry(
            id: r.id,
            result: r.result,
            errorMessage: r.errorMessage,
            stackTrace: r.errorStackTrace,
            isPermanent: r.isPermanent,
            protocol: r.protocol,
            emailsFetched: r.itemsSynced,
            emailsSkipped: r.emailsSkipped,
            mailboxesSynced: r.mailboxesSynced,
            pendingFlushed: r.pendingFlushed,
            bytesTransferred: r.bytesTransferred,
            startedAt: r.startedAt,
            finishedAt: r.finishedAt,
            protocolLog: r.protocolLog,
            mailboxStats: mailboxRows
                .map(
                  (m) => MailboxSyncStats(
                    mailboxPath: m.mailboxPath,
                    mailboxName: m.mailboxName,
                    mailboxDisplayPath: m.mailboxDisplayPath,
                    error: m.errorMessage,
                    fetched: m.fetched,
                    skipped: m.skipped,
                    bytesTransferred: m.bytesTransferred,
                    duration: m.durationMs != null
                        ? Duration(milliseconds: m.durationMs!)
                        : null,
                  ),
                )
                .toList(),
          ),
        );
      }
      return entries;
    });
  }

  @override
  Stream<String?> observeLastError(String accountId) {
    // The newest log by insert order, as the offline run is walked.
    return (_db.select(_db.syncLogs)
          ..where((t) => t.accountId.equals(accountId))
          ..orderBy([(t) => OrderingTerm.desc(t.id)])
          ..limit(1))
        .watchSingleOrNull()
        .map((row) => (row?.result == 'error') ? row?.errorMessage : null);
  }

  /// The sync logs [trim] removes: all but the newest log of each account
  /// that are older than the cutoff (2nd variable) or beyond the newest N
  /// (1st variable) of their account.
  static const _trimmedIdsQuery = '''
    SELECT id FROM (
      SELECT id, started_at, ROW_NUMBER() OVER (
        PARTITION BY account_id ORDER BY started_at DESC, id DESC
      ) AS rn
      FROM sync_logs
    )
    WHERE rn > 1 AND (rn > ?1 OR started_at < ?2)''';

  @override
  Future<void> trim({
    int maxPerAccount = 1000,
    Duration maxAge = const Duration(days: 14),
  }) async {
    // Rank the logs once; logs inserted while the chunks below are deleted
    // are newer than every listed one, so the list stays correct.
    final ids = await _db
        .customSelect(
          _trimmedIdsQuery,
          variables: [
            Variable.withInt(maxPerAccount),
            Variable.withDateTime(DateTime.now().subtract(maxAge)),
          ],
        )
        .map((r) => r.read<int>('id'))
        .get();
    // A long-lived install can hold hundreds of thousands of sync logs, so
    // delete them in chunks of short transactions instead of one long one
    // that would block the database (and the background isolate) for seconds.
    for (var start = 0; start < ids.length; start += trimChunkSize) {
      if (start > 0) {
        // Let other database work (UI queries, sync) in between chunks.
        await Future<void>.delayed(Duration.zero);
      }
      final chunk = ids.sublist(
        start,
        (start + trimChunkSize).clamp(0, ids.length),
      );
      // The foreign keys would cascade / set null on their own; doing it
      // explicitly keeps the trim correct even where they are not enforced.
      await _db.transaction(() async {
        await (_db.delete(_db.syncLogMailboxes)
              ..where((t) => t.syncLogId.isIn(chunk)))
            .go();
        await (_db.update(_db.appLogs)..where((t) => t.syncLogId.isIn(chunk)))
            .write(const AppLogsCompanion(syncLogId: Value(null)));
        await (_db.delete(_db.syncLogs)..where((t) => t.id.isIn(chunk))).go();
      });
    }
  }
}
