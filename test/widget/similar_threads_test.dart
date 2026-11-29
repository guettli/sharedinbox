import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:sharedinbox/core/filter/filter_expression.dart';
import 'package:sharedinbox/core/models/email.dart';
import 'package:sharedinbox/ui/widgets/email_thread_list.dart';
import 'package:sharedinbox/ui/widgets/similar_threads.dart';

EmailThread _t(
  String id, {
  required String from,
  String? threadId,
  String subject = 'Hello',
  String mailboxPath = 'INBOX',
  int messageCount = 1,
}) =>
    EmailThread(
      threadId: threadId ?? id,
      subject: subject,
      participants: [EmailAddress(email: from)],
      latestDate: DateTime(2024, 6),
      messageCount: messageCount,
      hasUnread: false,
      isFlagged: false,
      latestEmailId: id,
      emailIds: [id],
      accountId: 'acc-1',
      mailboxPath: mailboxPath,
    );

void main() {
  group('grouping', () {
    final a = _t('a', from: 'news@shop.example', subject: 'Deals');
    final b = _t('b', from: 'NEWS@shop.example', subject: 'Re: deals');
    final c = _t('c', from: 'news@shop.example', subject: 'Invoice');
    final d = _t('d', from: 'bob@example.com', subject: 'Deals');
    final e = _t('e', from: 'news@shop.example', mailboxPath: 'Archive');
    final all = [a, b, c, d, e];

    test('same sender is case-insensitive and stays in the folder', () {
      expect(threadsFromSameSender(a, all), [a, b, c]);
    });

    test('same sender and subject ignores Re: and case', () {
      expect(threadsFromSameSenderAndSubject(a, all), [a, b]);
    });

    test('filter matches sender, and subject when asked', () {
      final f = similarThreadsFilter(b, subject: true);
      final leaves = f.children.cast<FilterLeaf>();
      expect(leaves.map((l) => l.field), [
        FilterField.from_,
        FilterField.subject,
      ]);
      expect(leaves.map((l) => l.comparison), [
        FilterComparison.is_,
        FilterComparison.contains,
      ]);
      expect(leaves.map((l) => l.value), ['NEWS@shop.example', 'deals']);
      expect(similarThreadsFilter(b, subject: false).children, hasLength(1));
    });

    test('rows of one conversation count once', () {
      final m1 = _t('m1', from: 'x@example.com', threadId: 'tid');
      final m2 = _t('m2', from: 'x@example.com', threadId: 'tid');
      expect(threadsFromSameSender(m1, [m1, m2]), [m1]);
    });

    test('a blank sender address groups nothing', () {
      final blank1 = _t('b1', from: ' ');
      final blank2 = _t('b2', from: '');
      expect(threadSender(blank1), isNull);
      expect(threadsFromSameSender(blank1, [blank1, blank2]), isEmpty);
    });
  });

  group('EmailThreadList long press', () {
    Future<EmailThreadListController> pump(
      WidgetTester tester,
      List<EmailThread> threads,
    ) async {
      final ctrl = EmailThreadListController();
      addTearDown(ctrl.dispose);
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: EmailThreadList(
                controller: ctrl,
                items: threads,
                enableSwipe: false,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return ctrl;
    }

    testWidgets('selects the row and offers its sender\'s other mails',
        (tester) async {
      final ctrl = await pump(tester, [
        _t('a', from: 'x@example.com', subject: 'One'),
        _t('b', from: 'x@example.com', subject: 'Two', messageCount: 2),
        _t('c', from: 'x@example.com', subject: 'One'),
        _t('d', from: 'y@example.com', subject: 'One'),
      ]);

      await tester.longPress(find.text('Two'));
      await tester.pumpAndSettle();

      expect(ctrl.selectedIds, {'b'});
      expect(
        find.textContaining('From x@example.com · 3 conversations'),
        findsOne,
      );
      // "Two" has no other mail with that subject: no subject row.
      expect(
        find.byKey(const ValueKey('similar-threads-subject')),
        findsNothing,
      );

      await tester.tap(find.text('Select'));
      await tester.pumpAndSettle();

      expect(ctrl.selectedIds, {'a', 'b', 'c'});
      expect(find.byKey(const ValueKey('similar-threads-bar')), findsNothing);
    });

    testWidgets('sender and subject row selects only matching subjects',
        (tester) async {
      final ctrl = await pump(tester, [
        _t('a', from: 'x@example.com', subject: 'One'),
        _t('b', from: 'x@example.com', subject: 'Two'),
        _t('c', from: 'x@example.com', subject: 'Re: One'),
      ]);

      await tester.longPress(find.text('One'));
      await tester.pumpAndSettle();

      final subjectRow = find.byKey(const ValueKey('similar-threads-subject'));
      expect(subjectRow, findsOne);
      await tester.tap(
        find.descendant(of: subjectRow, matching: find.text('Select')),
      );
      await tester.pumpAndSettle();

      expect(ctrl.selectedIds, {'a', 'c'});
    });

    testWidgets('subject row shows even when it matches the same threads',
        (tester) async {
      await pump(tester, [
        _t('a', from: 'x@example.com', subject: 'Deals'),
        _t('b', from: 'x@example.com', subject: 'Re: Deals'),
      ]);

      await tester.longPress(find.text('Deals'));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('similar-threads-sender')), findsOne);
      expect(find.byKey(const ValueKey('similar-threads-subject')), findsOne);
    });

    testWidgets('no bar when the sender has no other mail', (tester) async {
      final ctrl = await pump(tester, [
        _t('a', from: 'x@example.com', subject: 'One'),
        _t('b', from: 'y@example.com', subject: 'One'),
      ]);

      await tester.longPress(find.text('One').first);
      await tester.pumpAndSettle();

      expect(ctrl.selectedIds, {'a'});
      expect(find.byKey(const ValueKey('similar-threads-bar')), findsNothing);
    });
  });
}
