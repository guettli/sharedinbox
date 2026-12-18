import 'package:flutter_test/flutter_test.dart';
import 'package:sharedinbox/core/repositories/sync_log_repository.dart';
import 'package:sharedinbox/ui/screens/sync_log_screen.dart';

SyncLogEntry _entry({
  String result = 'error',
  String? protocolLog,
  List<MailboxSyncStats> mailboxStats = const [],
}) =>
    SyncLogEntry(
      id: 1,
      result: result,
      errorMessage: 'BAD Could not parse command',
      protocol: 'imap',
      emailsFetched: 0,
      emailsSkipped: 0,
      mailboxesSynced: 0,
      pendingFlushed: 0,
      bytesTransferred: 0,
      startedAt: DateTime(2026, 8, 18, 14, 16, 45),
      finishedAt: DateTime(2026, 8, 18, 14, 17, 6),
      protocolLog: protocolLog,
      mailboxStats: mailboxStats,
    );

void main() {
  // Issue #608: the copied sync entry must include the protocol trace so the
  // failing command travels with the bug report, not just the on-screen view.
  test('markdown includes the protocol log section when present', () {
    final md = buildSyncEntryMarkdown(
      _entry(protocolLog: 'C: 99 SOMEBROKENCOMMAND\nS: 99 BAD Could not parse'),
    );

    expect(md, contains('**Protocol log:**'));
    expect(md, contains('SOMEBROKENCOMMAND'));
  });

  test('markdown omits the protocol log section when absent', () {
    final md = buildSyncEntryMarkdown(_entry());

    expect(md, isNot(contains('Protocol log')));
  });

  test('per-mailbox rows tell same-named folders apart by their path', () {
    final md = buildSyncEntryMarkdown(
      _entry(
        mailboxStats: const [
          MailboxSyncStats(
            mailboxPath: 'Drafts',
            mailboxName: 'Drafts',
            mailboxDisplayPath: 'Drafts',
            fetched: 0,
            skipped: 0,
            bytesTransferred: 0,
          ),
          MailboxSyncStats(
            mailboxPath: '[Gmail]/Drafts',
            mailboxName: 'Drafts',
            mailboxDisplayPath: '[Gmail]/Drafts',
            fetched: 0,
            skipped: 2,
            bytesTransferred: 0,
          ),
        ],
      ),
    );

    expect(md, contains('| Drafts | 0 | 0 |'));
    expect(md, contains('| [Gmail]/Drafts | 0 | 2 |'));
  });

  test('a failed folder is listed and counted in "Folders synced"', () {
    final md = buildSyncEntryMarkdown(
      _entry(
        mailboxStats: const [
          MailboxSyncStats(
            mailboxPath: 'INBOX',
            mailboxName: 'INBOX',
            fetched: 1,
            skipped: 5,
            bytesTransferred: 100,
          ),
          MailboxSyncStats(
            mailboxPath: '[Gmail]/Starred',
            mailboxName: 'Starred',
            mailboxDisplayPath: '[Gmail]/Starred',
            fetched: 0,
            skipped: 0,
            bytesTransferred: 0,
            duration: Duration(seconds: 20),
            error: 'timeout',
          ),
        ],
      ),
    );

    expect(md, contains('| Folders synced | 1 of 2 |'));
    expect(md, contains('| [Gmail]/Starred | failed | - |'));
    expect(md, contains('**Failed folders:**'));
    expect(md, contains('- [Gmail]/Starred: timeout'));
  });

  test('a row read back without a display path falls back to its name', () {
    final md = buildSyncEntryMarkdown(
      _entry(
        mailboxStats: const [
          MailboxSyncStats(
            mailboxPath: 'a',
            mailboxName: 'Inbox',
            fetched: 0,
            skipped: 0,
            bytesTransferred: 0,
          ),
        ],
      ),
    );

    expect(md, contains('| Inbox | 0 | 0 |'));
  });

  test('an offline cycle reads as Offline, not as an Error', () {
    final md = buildSyncEntryMarkdown(_entry(result: 'offline'));

    expect(md, contains('| Status | Offline (server not reachable'));
    expect(md, isNot(contains('| Status | Error')));
  });
}
