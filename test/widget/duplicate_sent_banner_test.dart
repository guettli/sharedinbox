import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:sharedinbox/core/models/duplicate_sent.dart';
import 'package:sharedinbox/core/models/mailbox.dart';
import 'package:sharedinbox/core/repositories/app_log_repository.dart';
import 'package:sharedinbox/core/repositories/mailbox_repository.dart';
import 'package:sharedinbox/di.dart';
import 'package:sharedinbox/ui/widgets/duplicate_sent_banner.dart';

import 'helpers.dart';

final _now = DateTime(2026, 12, 12, 10);

const _folders = [
  Mailbox(
    id: 'acc-1:INBOX',
    accountId: 'acc-1',
    path: 'INBOX',
    name: 'INBOX',
    role: 'inbox',
    unreadCount: 0,
    totalCount: 1,
  ),
  Mailbox(
    id: 'acc-1:Sent',
    accountId: 'acc-1',
    path: 'Sent',
    name: 'Sent',
    unreadCount: 0,
    totalCount: 298,
  ),
  Mailbox(
    id: 'acc-1:Sent Items',
    accountId: 'acc-1',
    path: 'Sent Items',
    name: 'Sent Items',
    role: 'sent',
    unreadCount: 0,
    totalCount: 199,
  ),
];

Future<({FakeMailboxRepository repo, List<String> merged})> _pump(
  WidgetTester tester, {
  DateTime? promptAfter,
  DateTime? now,
  Object? mergeError,
}) async {
  final repo = FakeMailboxRepository([..._folders])
    ..duplicateSentPromptAfter = promptAfter
    ..mergeError = mergeError;
  final merged = <String>[];
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        mailboxRepositoryProvider.overrideWithValue(repo),
        todayProvider.overrideWithValue(() => now ?? _now),
        appLogRepositoryProvider
            .overrideWithValue(const NoOpAppLogRepository()),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: DuplicateSentBanner(
            accountId: 'acc-1',
            onMerged: () => merged.add('acc-1'),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return (repo: repo, merged: merged);
}

const _question = 'This account has two Sent folders: "Sent" (298 mails) and '
    'the server\'s Sent folder "Sent Items". Merge "Sent" into "Sent Items"?';

void main() {
  testWidgets('asks to merge the second Sent folder', (tester) async {
    await _pump(tester);
    expect(find.text(_question), findsOneWidget);
    expect(find.text('Merge'), findsOneWidget);
    expect(find.text('Not now'), findsOneWidget);
    expect(find.text("Don't ask again"), findsOneWidget);
  });

  testWidgets('"Not now" hides it for 14 days', (tester) async {
    final r = await _pump(tester);
    await tester.tap(find.text('Not now'));
    await tester.pumpAndSettle();

    expect(
      r.repo.duplicateSentPromptAfter,
      _now.add(duplicateSentPromptSnooze),
    );
    expect(find.text(_question), findsNothing);
  });

  testWidgets('stays hidden until the 14 days are over', (tester) async {
    final after = _now.add(duplicateSentPromptSnooze);
    await _pump(
      tester,
      promptAfter: after,
      now: after.subtract(const Duration(minutes: 1)),
    );
    expect(find.text(_question), findsNothing);
  });

  testWidgets('shows again once the 14 days are over', (tester) async {
    final after = _now.add(duplicateSentPromptSnooze);
    await _pump(tester, promptAfter: after, now: after);
    expect(find.text(_question), findsOneWidget);
  });

  testWidgets('"Don\'t ask again" hides it for good', (tester) async {
    final r = await _pump(tester);
    await tester.tap(find.text("Don't ask again"));
    await tester.pumpAndSettle();

    expect(r.repo.duplicateSentPromptAfter, duplicateSentNeverAsk);
    expect(find.text(_question), findsNothing);
  });

  testWidgets('"Merge" merges into the server Sent folder and syncs',
      (tester) async {
    final r = await _pump(tester);
    await tester.tap(find.text('Merge'));
    await tester.pumpAndSettle();

    expect(r.repo.mergeCalls, [('Sent', 'Sent Items')]);
    expect(r.merged, ['acc-1']);
    expect(r.repo.duplicateSentPromptAfter, isNull);
  });

  testWidgets('offline: says it needs a connection and keeps the banner',
      (tester) async {
    final r = await _pump(
      tester,
      mergeError: const SocketException('Failed host lookup: imap.example'),
    );
    await tester.tap(find.text('Merge'));
    await tester.pumpAndSettle();

    expect(find.text(duplicateSentNeedsConnection), findsOneWidget);
    expect(find.text(_question), findsOneWidget);
    expect(r.merged, isEmpty);
  });

  testWidgets('a blocked merge shows why', (tester) async {
    await _pump(
      tester,
      mergeError: const MergeBlockedException('Sync first, then merge'),
    );
    await tester.tap(find.text('Merge'));
    await tester.pumpAndSettle();

    expect(find.text('Sync first, then merge'), findsOneWidget);
    expect(find.text(_question), findsOneWidget);
  });
}
