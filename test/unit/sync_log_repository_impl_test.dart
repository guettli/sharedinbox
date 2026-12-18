import 'package:flutter_test/flutter_test.dart';
import 'package:sharedinbox/core/repositories/sync_log_repository.dart';
import 'package:sharedinbox/data/repositories/sync_log_repository_impl.dart';

import 'db_test_helper.dart';

void main() {
  configureSqliteForTests();

  late final db = openTestDatabase();

  setUpAll(() async {
    await seedAccountRow(db, 'acc1');
  });

  tearDownAll(() => db.close());

  test('logs success entry', () async {
    final repo = SyncLogRepositoryImpl(db);
    final start = DateTime(2024, 1, 1, 10);
    final end = DateTime(2024, 1, 1, 10, 0, 5);

    await repo.log(
      accountId: 'acc1',
      success: true,
      protocol: 'imap',
      emailsFetched: 5,
      emailsSkipped: 0,
      mailboxesSynced: 3,
      pendingFlushed: 0,
      bytesTransferred: 0,
      startedAt: start,
      finishedAt: end,
    );

    final rows = await db.select(db.syncLogs).get();
    expect(rows, hasLength(1));
    expect(rows.first.result, 'ok');
    expect(rows.first.errorMessage, null);
    expect(rows.first.accountId, 'acc1');
    expect(rows.first.protocol, 'imap');
    expect(rows.first.itemsSynced, 5);
    expect(rows.first.mailboxesSynced, 3);
    expect(rows.first.pendingFlushed, 0);
  });

  test('stores and retrieves per-mailbox duration', () async {
    final repo = SyncLogRepositoryImpl(db);
    final start = DateTime(2024, 2, 1, 10);
    final end = DateTime(2024, 2, 1, 10, 0, 8);

    await repo.log(
      accountId: 'acc1',
      success: true,
      protocol: 'imap',
      emailsFetched: 3,
      emailsSkipped: 1,
      mailboxesSynced: 2,
      pendingFlushed: 0,
      bytesTransferred: 1024,
      startedAt: start,
      finishedAt: end,
      mailboxStats: const [
        MailboxSyncStats(
          mailboxPath: 'INBOX',
          mailboxName: 'INBOX',
          fetched: 2,
          skipped: 1,
          bytesTransferred: 512,
          duration: Duration(milliseconds: 3200),
        ),
        MailboxSyncStats(
          mailboxPath: 'Sent',
          mailboxName: 'Sent',
          fetched: 1,
          skipped: 0,
          bytesTransferred: 512,
        ),
      ],
    );

    final entries = await repo.observeSyncLogs('acc1').first;
    final latest = entries.first;
    expect(latest.mailboxStats, hasLength(2));
    expect(latest.mailboxStats[0].mailboxPath, 'INBOX');
    expect(latest.mailboxStats[0].mailboxName, 'INBOX');
    expect(latest.mailboxStats[0].duration, const Duration(milliseconds: 3200));
    expect(latest.mailboxStats[1].mailboxPath, 'Sent');
    expect(latest.mailboxStats[1].mailboxName, 'Sent');
    expect(latest.mailboxStats[1].duration, isNull);
  });

  test('stores and retrieves JMAP-style mailbox name', () async {
    final repo = SyncLogRepositoryImpl(db);
    final start = DateTime(2024, 4, 1, 10);
    final end = DateTime(2024, 4, 1, 10, 0, 2);

    await repo.log(
      accountId: 'acc1',
      success: true,
      protocol: 'jmap',
      emailsFetched: 0,
      emailsSkipped: 0,
      mailboxesSynced: 1,
      pendingFlushed: 0,
      bytesTransferred: 0,
      startedAt: start,
      finishedAt: end,
      mailboxStats: const [
        // JMAP: mailboxPath holds the opaque server id, mailboxName the label.
        MailboxSyncStats(
          mailboxPath: 'a',
          mailboxName: 'Inbox',
          fetched: 0,
          skipped: 0,
          bytesTransferred: 0,
          duration: Duration(milliseconds: 510),
        ),
      ],
    );

    final entries = await repo.observeSyncLogs('acc1').first;
    final entry = entries.firstWhere((e) => e.startedAt == start);
    expect(entry.mailboxStats, hasLength(1));
    expect(entry.mailboxStats.first.mailboxPath, 'a');
    expect(entry.mailboxStats.first.mailboxName, 'Inbox');
  });

  test('stores and retrieves per-mailbox display path and error', () async {
    final repo = SyncLogRepositoryImpl(db);
    final start = DateTime(2024, 6, 1, 10);
    final end = DateTime(2024, 6, 1, 10, 0, 30);

    await repo.log(
      accountId: 'acc1',
      success: true,
      protocol: 'imap',
      emailsFetched: 0,
      emailsSkipped: 0,
      mailboxesSynced: 2,
      pendingFlushed: 0,
      bytesTransferred: 0,
      startedAt: start,
      finishedAt: end,
      mailboxStats: const [
        MailboxSyncStats(
          mailboxPath: '[Gmail]/Starred',
          mailboxName: 'Starred',
          mailboxDisplayPath: '[Gmail]/Starred',
          fetched: 0,
          skipped: 0,
          bytesTransferred: 0,
          error: 'timeout',
        ),
        MailboxSyncStats(
          mailboxPath: 'INBOX',
          mailboxName: 'INBOX',
          mailboxDisplayPath: 'INBOX',
          fetched: 0,
          skipped: 3,
          bytesTransferred: 0,
        ),
      ],
    );

    final entries = await repo.observeSyncLogs('acc1').first;
    final entry = entries.firstWhere((e) => e.startedAt == start);
    final starred = entry.mailboxStats
        .firstWhere((m) => m.mailboxPath == '[Gmail]/Starred');
    expect(starred.mailboxDisplayPath, '[Gmail]/Starred');
    expect(starred.label, '[Gmail]/Starred');
    expect(starred.error, 'timeout');
    expect(starred.failed, isTrue);
    final inbox =
        entry.mailboxStats.firstWhere((m) => m.mailboxPath == 'INBOX');
    expect(inbox.failed, isFalse);
  });

  test('mailboxName is null when not provided (legacy rows)', () async {
    final repo = SyncLogRepositoryImpl(db);
    final start = DateTime(2024, 5, 1, 10);
    final end = DateTime(2024, 5, 1, 10, 0, 1);

    await repo.log(
      accountId: 'acc1',
      success: true,
      protocol: 'imap',
      emailsFetched: 0,
      emailsSkipped: 0,
      mailboxesSynced: 1,
      pendingFlushed: 0,
      bytesTransferred: 0,
      startedAt: start,
      finishedAt: end,
      mailboxStats: const [
        MailboxSyncStats(
          mailboxPath: 'INBOX',
          fetched: 0,
          skipped: 0,
          bytesTransferred: 0,
        ),
      ],
    );

    final entries = await repo.observeSyncLogs('acc1').first;
    final entry = entries.firstWhere((e) => e.startedAt == start);
    expect(entry.mailboxStats.first.mailboxName, isNull);
  });

  test('logs error entry with message', () async {
    final repo = SyncLogRepositoryImpl(db);
    final start = DateTime(2024, 1, 1, 11);
    final end = DateTime(2024, 1, 1, 11, 0, 2);

    await repo.log(
      accountId: 'acc1',
      success: false,
      errorMessage: 'Connection refused',
      protocol: 'imap',
      emailsFetched: 0,
      emailsSkipped: 0,
      mailboxesSynced: 0,
      pendingFlushed: 0,
      bytesTransferred: 0,
      startedAt: start,
      finishedAt: end,
    );

    final rows = await (db.select(
      db.syncLogs,
    )..where((r) => r.result.equals('error')))
        .get();
    expect(rows, hasLength(1));
    expect(rows.first.result, 'error');
    expect(rows.first.errorMessage, 'Connection refused');
  });

  test(
    'stores and retrieves stackTrace and isPermanent on error entries',
    () async {
      final repo = SyncLogRepositoryImpl(db);
      final start = DateTime(2024, 3, 1, 9);
      final end = DateTime(2024, 3, 1, 9, 0, 1);
      const fakeTrace = '#0 main (file:///app/lib/main.dart:10:5)';

      await repo.log(
        accountId: 'acc1',
        success: false,
        errorMessage: 'MissingPluginException',
        stackTrace: fakeTrace,
        isPermanent: true,
        protocol: 'imap',
        emailsFetched: 0,
        emailsSkipped: 0,
        mailboxesSynced: 0,
        pendingFlushed: 0,
        bytesTransferred: 0,
        startedAt: start,
        finishedAt: end,
      );

      final entries = await repo.observeSyncLogs('acc1').first;
      final entry = entries.firstWhere((e) => e.startedAt == start);
      expect(entry.stackTrace, fakeTrace);
      expect(entry.isPermanent, true);
      expect(entry.errorMessage, 'MissingPluginException');
    },
  );

  test('a log for an account removed meanwhile is dropped', () async {
    final repo = SyncLogRepositoryImpl(db);
    final id = await repo.log(
      accountId: 'removed',
      success: true,
      protocol: 'imap',
      emailsFetched: 0,
      emailsSkipped: 0,
      mailboxesSynced: 0,
      pendingFlushed: 0,
      bytesTransferred: 0,
      startedAt: DateTime(2024),
      finishedAt: DateTime(2024),
    );

    expect(id, 0);
    expect(await repo.observeSyncLogs('removed').first, isEmpty);
  });

  // A cycle that cannot reach the server (phone offline, dozing, switching
  // networks) is no error at first: logged `offline`, no banner. Only a run
  // of failures lasting [offlineGracePeriod] becomes an `error`.
  group('offline cycles', () {
    var n = 0;
    late String account;
    late SyncLogRepositoryImpl repo;
    final t0 = DateTime(2026, 12, 18, 6);

    setUp(() async {
      account = 'offline-${n++}';
      await seedAccountRow(db, account);
      repo = SyncLogRepositoryImpl(db);
    });

    Future<String> logAt(
      Duration at, {
      bool success = false,
      bool offline = true,
    }) async {
      final id = await repo.log(
        accountId: account,
        success: success,
        offline: offline,
        errorMessage: success ? null : 'Could not reach the mail server',
        protocol: 'imap',
        emailsFetched: 0,
        emailsSkipped: 0,
        mailboxesSynced: 0,
        pendingFlushed: 0,
        bytesTransferred: 0,
        startedAt: t0.add(at),
        finishedAt: t0.add(at + const Duration(seconds: 2)),
      );
      return (await (db.select(db.syncLogs)..where((t) => t.id.equals(id)))
              .getSingle())
          .result;
    }

    test('a first failure is offline, and shows no banner', () async {
      await logAt(Duration.zero, success: true);
      expect(await logAt(const Duration(minutes: 1)), 'offline');
      expect(await repo.observeLastError(account).first, isNull);
      final entry = (await repo.observeSyncLogs(account).first).first;
      expect(entry.isOffline, isTrue);
      expect(entry.isOk, isFalse);
    });

    test('also without any earlier sync', () async {
      expect(await logAt(Duration.zero), 'offline');
    });

    test('failing for the grace period on end makes it an error', () async {
      await logAt(Duration.zero, success: true);
      // The backoff: retries at growing distances, never a 20-min pause.
      for (final m in [1, 2, 4, 8, 16, 30]) {
        expect(await logAt(Duration(minutes: m)), 'offline', reason: '$m');
      }
      expect(await logAt(const Duration(minutes: 45)), 'error');
      expect(
        await repo.observeLastError(account).first,
        'Could not reach the mail server',
      );
    });

    test('a successful sync starts over', () async {
      for (final m in [0, 10, 20]) {
        await logAt(Duration(minutes: m));
      }
      await logAt(const Duration(minutes: 25), success: true);
      expect(await logAt(const Duration(minutes: 35)), 'offline');
    });

    // The phone slept in Doze between two failures: the loop did not run,
    // so the run starts over instead of counting the night.
    test('a long pause between failures starts over', () async {
      await logAt(Duration.zero, success: true);
      await logAt(const Duration(minutes: 1));
      expect(await logAt(const Duration(hours: 7)), 'offline');
    });

    test('other errors in the run count toward it', () async {
      await logAt(Duration.zero, offline: false);
      await logAt(const Duration(minutes: 15), offline: false);
      expect(await logAt(const Duration(minutes: 30)), 'error');
    });

    test('a failure that is not offline is an error at once', () async {
      await logAt(Duration.zero, success: true);
      expect(await logAt(const Duration(minutes: 1), offline: false), 'error');
    });
  });
}
