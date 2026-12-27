import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sharedinbox/core/models/email.dart';
import 'package:sharedinbox/ui/widgets/thread_tile.dart';

EmailThread _thread({bool hasAttachment = false, DateTime? latestDate}) =>
    EmailThread(
      threadId: 't1',
      subject: 'Contract',
      participants: const [EmailAddress(name: 'Alice', email: 'a@x.test')],
      latestDate: latestDate ?? DateTime(2024, 6, 1, 9, 30),
      messageCount: 1,
      hasUnread: false,
      isFlagged: false,
      hasAttachment: hasAttachment,
      latestEmailId: 'e1',
      emailIds: const ['e1'],
      accountId: 'acc-1',
      mailboxPath: 'INBOX',
    );

Future<void> _pump(WidgetTester tester, EmailThread thread) =>
    tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ThreadTile(thread: thread, onTap: () {})),
      ),
    );

void main() {
  group('formatThreadDate', () {
    final now = DateTime(2026, 10, 18, 15);

    setUp(resetThreadDateCache);

    test('shows the time for a message from today', () {
      expect(formatThreadDate(DateTime(2026, 10, 18, 9, 5), now: now), '09:05');
    });

    test('shows month and day for an earlier day this year', () {
      expect(formatThreadDate(DateTime(2026, 10, 17, 23), now: now), 'Oct 17');
      expect(formatThreadDate(DateTime(2026, 1, 2), now: now), 'Jan 2');
    });

    test('adds the year for a message from a previous year', () {
      expect(
        formatThreadDate(DateTime(2025, 10, 18), now: now),
        'Oct 18, 2025',
      );
    });

    test('a cached day is re-formatted once "today" moves on', () {
      // Dec 30 is cached as "this year" on Dec 31 and must gain the year
      // once "today" is in 2027.
      expect(
        formatThreadDate(DateTime(2026, 12, 30), now: DateTime(2026, 12, 31)),
        'Dec 30',
      );
      expect(
        formatThreadDate(DateTime(2026, 12, 30), now: DateTime(2027)),
        'Dec 30, 2026',
      );
    });
  });

  group('ThreadTile', () {
    testWidgets('shows a paperclip when the thread has an attachment', (
      tester,
    ) async {
      await _pump(tester, _thread(hasAttachment: true));
      expect(find.byIcon(Icons.attach_file), findsOneWidget);
    });

    testWidgets('shows no paperclip without attachments', (tester) async {
      await _pump(tester, _thread());
      expect(find.byIcon(Icons.attach_file), findsNothing);
    });
  });

  group('ThreadTile folder link (#1473)', () {
    Future<(List<String>, List<String>)> pumpWithFolder(
      WidgetTester tester,
    ) async {
      final mailTaps = <String>[];
      final folderTaps = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ThreadTile(
              thread: _thread(),
              onTap: () => mailTaps.add('mail'),
              locationLabel: 'Thomas JMAP',
              folderLabel: 'Inbox',
              onFolderTap: () => folderTaps.add('folder'),
            ),
          ),
        ),
      );
      return (mailTaps, folderTaps);
    }

    testWidgets('a tap on the account part opens the folder choice', (
      tester,
    ) async {
      final (mailTaps, folderTaps) = await pumpWithFolder(tester);
      await tester.tap(find.text('Thomas JMAP • '));
      expect(folderTaps, ['folder']);
      expect(mailTaps, isEmpty);
    });

    testWidgets('a tap just below the folder name still hits the folder', (
      tester,
    ) async {
      final (mailTaps, folderTaps) = await pumpWithFolder(tester);
      final text = tester.getRect(find.text('Inbox'));
      await tester.tapAt(Offset(text.center.dx, text.bottom + 5));
      expect(folderTaps, ['folder']);
      expect(mailTaps, isEmpty);
    });

    testWidgets('the target is at least 32 logical pixels high', (
      tester,
    ) async {
      await pumpWithFolder(tester);
      final target =
          tester.getSize(find.byKey(const ValueKey('thread-tile-folder')));
      expect(target.height, greaterThanOrEqualTo(32));
    });

    testWidgets('without onFolderTap the line is plain text', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ThreadTile(
              thread: _thread(),
              onTap: () {},
              locationLabel: 'Thomas JMAP',
              folderLabel: 'Inbox',
            ),
          ),
        ),
      );
      expect(find.byKey(const ValueKey('thread-tile-folder')), findsNothing);
    });
  });
}
