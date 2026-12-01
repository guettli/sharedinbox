// Integration tests for EmailRepositoryImpl against a real Stalwart instance.
// Run via: stalwart-dev/test.sh
//
// Uses a per-isolate pool user from stalwart_harness.dart so multiple test
// files can run in parallel without racing on INBOX/Trash resets.
//
// 90 s, not the default 30 s: the body pool retries a failed fetch on a fresh
// connection, and under CI load that reconnect (greeting timeout 45 s) plus
// its commands (20 s each) can outlast 30 s. A test hit exactly that after the
// pooled fetch came back empty, while the retry was still running (#1400).
@Timeout(Duration(seconds: 90))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show BooleanExpressionOperators, Value;
import 'package:enough_mail/enough_mail.dart';
import 'package:sharedinbox/core/models/account.dart';
import 'package:sharedinbox/core/models/email.dart';
import 'package:sharedinbox/core/models/email.dart' as model show Email;
import 'package:sharedinbox/core/services/app_logger.dart';
import 'package:sharedinbox/data/db/database.dart' hide Account;
import 'package:sharedinbox/data/repositories/account_repository_impl.dart';
import 'package:sharedinbox/data/repositories/email_repository_impl.dart';
import 'package:test/test.dart';

import '../unit/account_repository_impl_test.dart' show MapSecureStorage;
import '../unit/db_test_helper.dart';
import '../unit/recording_app_log_repository.dart';
import 'stalwart_harness.dart';

Future<void> _ensureMailbox(ImapClient client, String mailboxPath) async {
  try {
    await client.selectMailboxByPath(mailboxPath);
  } catch (_) {
    await client.createMailbox(mailboxPath);
  }
}

void main() {
  late StalwartEnv env;
  late StalwartTestUser user;
  late Account account;
  late Directory cacheDir;

  setUpAll(() {
    configureSqliteForTests();
    env = StalwartEnv.fromPlatform();
    user = pickPoolUser(env: env);
    account = user.imapAccount(id: 'test', env: env);
    cacheDir = Directory.systemTemp.createTempSync('repo_imap_test_');
  });

  tearDownAll(() => cacheDir.deleteSync(recursive: true));

  setUp(() async {
    await clearStandardMailboxes(env: env, user: user);
  });

  ({AppDatabase db, AccountRepositoryImpl accounts, EmailRepositoryImpl emails})
      makeRepo({AppLogger? appLogger}) {
    final db = openTestDatabase();
    final storage = MapSecureStorage();
    final accounts = AccountRepositoryImpl(db, storage);
    final emails = EmailRepositoryImpl(
      db,
      accounts,
      imapConnect: testImapConnect,
      smtpConnect: testSmtpConnect,
      getCacheDir: () async => cacheDir,
      appLogger: appLogger,
    );
    return (db: db, accounts: accounts, emails: emails);
  }

  Future<void> appendToInbox(String subject, {String body = 'Body'}) async {
    final client = await connectImap(env: env, user: user);
    try {
      final msg = MessageBuilder()
        ..from = [MailAddress(user.email, user.email)]
        ..to = [MailAddress(user.email, user.email)]
        ..subject = subject
        ..text = body;
      await client.appendMessage(
        msg.buildMimeMessage(),
        targetMailboxPath: 'INBOX',
      );
    } finally {
      await client.logout();
    }
  }

  test('syncEmails fetches messages from INBOX and stores in DB', () async {
    final subject = 'sync-${DateTime.now().millisecondsSinceEpoch}';
    await appendToInbox(subject);

    final r = makeRepo();
    await r.accounts.addAccount(account, user.password);
    await r.emails.syncEmails('test', 'INBOX');

    final emails = await r.emails.observeEmails('test', 'INBOX').first;
    expect(emails, hasLength(1));
    expect(emails.first.subject, subject);
    expect(emails.first.isSeen, isFalse);
  });

  test('syncEmails saves IMAP checkpoint after full sync', () async {
    await appendToInbox('checkpoint-test');

    final r = makeRepo();
    await r.accounts.addAccount(account, user.password);
    await r.emails.syncEmails('test', 'INBOX');

    final states = await (r.db.select(r.db.syncStates)
          ..where((t) => t.resourceType.equals('IMAP:INBOX')))
        .get();
    expect(states, hasLength(1));
    final checkpoint = jsonDecode(states.first.state) as Map<String, dynamic>;
    expect(checkpoint['uidValidity'], isA<int>());
    expect((checkpoint['lastUid'] as int), greaterThan(0));
  });

  // The IMAP IDLE wait compares its own SELECT of INBOX with what the last
  // sync saw, to catch mail delivered while the cycle ran (which IDLE never
  // reports). Both sides must read the same values from a real server.
  test('lastImapMailboxState matches a later SELECT until new mail arrives',
      () async {
    await appendToInbox('state-1');
    await appendToInbox('state-2');

    final r = makeRepo();
    await r.accounts.addAccount(account, user.password);
    expect(await r.emails.lastImapMailboxState('test', 'INBOX'), isNull);
    await r.emails.syncEmails('test', 'INBOX');

    final synced = await r.emails.lastImapMailboxState('test', 'INBOX');
    expect(synced, isNotNull);
    expect(synced!.uidNext, isNotNull);
    expect(synced.exists, 2);
    expect((await _selectInbox(env, user)).differsFrom(synced), isFalse);

    await appendToInbox('state-3');
    expect((await _selectInbox(env, user)).differsFrom(synced), isTrue);
  });

  // The app's own flag change is flushed before the cycle selects INBOX, so
  // the state that sync stores must already include it: otherwise every
  // flag change would cost the IDLE wait a needless catch-up cycle (pins
  // HIGHESTMODSEQ stability on Stalwart).
  test('own flag change flushed before a sync leaves no INBOX state diff',
      () async {
    await appendToInbox('own-flag');

    final r = makeRepo();
    await r.accounts.addAccount(account, user.password);
    await r.emails.syncEmails('test', 'INBOX');

    final emails = await r.emails.observeEmails('test', 'INBOX').first;
    await r.emails.setFlag(emails.first.id, seen: true, flagged: true);
    await r.emails.flushPendingChanges('test', user.password);
    await r.emails.syncEmails('test', 'INBOX');

    final synced = await r.emails.lastImapMailboxState('test', 'INBOX');
    final current = await _selectInbox(env, user);
    expect(
      current.differsFrom(synced!),
      isFalse,
      reason: '$synced vs $current',
    );
  });

  test(
    'syncEmails incremental sync fetches only messages newer than checkpoint',
    () async {
      await appendToInbox('first');

      final r = makeRepo();
      await r.accounts.addAccount(account, user.password);
      await r.emails.syncEmails('test', 'INBOX');

      final afterFirst = await r.emails.observeEmails('test', 'INBOX').first;
      expect(afterFirst, hasLength(1));
      expect(afterFirst.first.subject, 'first');

      await appendToInbox('second');
      await r.emails.syncEmails('test', 'INBOX');

      final afterSecond = await r.emails.observeEmails('test', 'INBOX').first;
      expect(afterSecond, hasLength(2));
      expect(afterSecond.map((e) => e.subject).toSet(), {'first', 'second'});
    },
  );

  test(
    'CONDSTORE fast-path: second sync skips fetch when nothing changed',
    () async {
      await appendToInbox('condstore-test');

      final r = makeRepo();
      await r.accounts.addAccount(account, user.password);

      // First sync — full sync, saves modseq checkpoint.
      await r.emails.syncEmails('test', 'INBOX');
      final stateAfterFirst = await (r.db.select(r.db.syncStates)
            ..where((t) => t.resourceType.equals('IMAP:INBOX')))
          .get();
      expect(stateAfterFirst, hasLength(1));

      // Second sync with no server changes — CONDSTORE fast-path should skip
      // fetching. DB email count must stay the same.
      await r.emails.syncEmails('test', 'INBOX');
      final emails = await r.emails.observeEmails('test', 'INBOX').first;
      expect(emails, hasLength(1));
    },
  );

  // Marks the given INBOX UID seen on the server via a fresh IMAP session.
  Future<void> markSeenOnServer(int uid) async {
    final client = await connectImap(env: env, user: user);
    try {
      await client.selectMailboxByPath('INBOX');
      await client.uidMarkSeen(MessageSequence.fromIds([uid], isUid: true));
    } finally {
      await client.logout();
    }
  }

  test('CONDSTORE flag refresh updates flags in local DB', () async {
    await appendToInbox('flag-refresh-test');

    final r = makeRepo();
    await r.accounts.addAccount(account, user.password);
    await r.emails.syncEmails('test', 'INBOX');

    final emails = await r.emails.observeEmails('test', 'INBOX').first;
    expect(emails.first.isSeen, isFalse);

    // Mark seen directly on server, advancing modseq.
    await markSeenOnServer(emails.first.uid);

    // Second sync — modseq changed, should refresh flags.
    await r.emails.syncEmails('test', 'INBOX');

    final refreshed = await r.emails.observeEmails('test', 'INBOX').first;
    expect(refreshed.first.isSeen, isTrue);
  });

  // #407: even when HIGHESTMODSEQ does NOT advance after a server-side flag
  // change (as Stalwart 0.14.x sometimes fails to do for JMAP-side keyword
  // edits), the periodic flag reconcile must still detect and correct the
  // drift so the paired IMAP account converges with server truth.
  test('flag reconcile catches drift even when HIGHESTMODSEQ is stuck',
      () async {
    await appendToInbox('stuck-modseq-test');

    final r = makeRepo();
    await r.accounts.addAccount(account, user.password);
    await r.emails.syncEmails('test', 'INBOX');

    final emails = await r.emails.observeEmails('test', 'INBOX').first;
    expect(emails.first.isSeen, isFalse);

    // Mark seen directly on the server, which normally advances HIGHESTMODSEQ.
    await markSeenOnServer(emails.first.uid);

    // Simulate Stalwart's stuck-MODSEQ quirk by rolling the stored
    // highestModSeq forward to whatever the server will report next sync
    // — that way the CONDSTORE fast path's `serverModSeq != storedModSeq`
    // gate skips the refresh, mimicking the bug's precondition.
    final probe = await connectImap(env: env, user: user);
    final int currentServerModSeq;
    try {
      final mbox = await probe.selectMailboxByPath('INBOX');
      currentServerModSeq = mbox.highestModSequence ?? 0;
    } finally {
      await probe.logout();
    }
    final states = await (r.db.select(r.db.syncStates)
          ..where((t) => t.resourceType.equals('IMAP:INBOX')))
        .get();
    expect(states, hasLength(1));
    final checkpoint = jsonDecode(states.first.state) as Map<String, dynamic>;
    checkpoint['highestModSeq'] = currentServerModSeq;
    await (r.db.update(r.db.syncStates)
          ..where((t) => t.resourceType.equals('IMAP:INBOX')))
        .write(SyncStatesCompanion(state: Value(jsonEncode(checkpoint))));
    // Also delete the flag-reconcile timestamp written by the initial full
    // sync so the throttle doesn't suppress the reconcile on the next sync.
    await (r.db.delete(r.db.syncStates)
          ..where((t) => t.resourceType.equals('IMAP:FlagReconcile:INBOX')))
        .go();

    await r.emails.syncEmails('test', 'INBOX');

    final refreshed = await r.emails.observeEmails('test', 'INBOX').first;
    expect(
      refreshed.first.isSeen,
      isTrue,
      reason: 'reconcile must catch the flag change even when CONDSTORE '
          'reports no MODSEQ advance',
    );
  });

  // #565: a mail-to-self shows a local copy once sent; starring it must
  // survive the very sync that delivers the real message. The delivery
  // advances HIGHESTMODSEQ, so the incremental sync runs the CONDSTORE flag
  // refresh (_refreshFlagsImap) right after the real message fills the local
  // copy in place — that refresh used to overwrite the star back to server
  // truth (unflagged). Since phase 4b the star is a parked change of the
  // local copy, which keeps its id, and is sent once the server copy is
  // matched (SYNC-REDESIGN.md §6).
  test('self-message star survives the delivering sync (#565)', () async {
    final r = makeRepo();
    await r.accounts.addAccount(account, user.password);

    // The local copy is written into the mailbox tagged with role 'inbox', so
    // that cache row must exist before enqueueSend runs.
    await r.db.into(r.db.mailboxes).insert(
          MailboxesCompanion.insert(
            id: 'test:INBOX',
            accountId: 'test',
            path: 'INBOX',
            name: 'INBOX',
            role: const Value('inbox'),
          ),
        );

    // Establish the INBOX checkpoint (and modseq) before the self-mail is
    // delivered, so the delivery is what advances HIGHESTMODSEQ.
    await r.emails.syncEmails('test', 'INBOX');

    final subject = 'self-star-${DateTime.now().millisecondsSinceEpoch}';
    final outboxId = await r.emails.enqueueSend(
      'test',
      EmailDraft(
        from: EmailAddress(name: user.email, email: user.email),
        to: [EmailAddress(name: user.email, email: user.email)],
        cc: const [],
        subject: subject,
        body: 'note to self',
      ),
    );
    expect(outboxId, isNonZero);

    // Actually send it: once SMTP accepted it, the virtual copy appears in
    // the inbox (not before, #545); star it.
    await r.emails.flushOutbox('test', user.password);
    final local = (await r.emails.observeEmails('test', 'INBOX').first)
        .firstWhere((e) => e.subject == subject);
    expect(local.isLocal, isTrue, reason: 'mail-to-self shows a local copy');
    await r.emails.setFlag(local.id, flagged: true);

    // Sync until the delivered message fills the virtual copy in place.

    var arrived = false;
    var stillStarred = false;
    String? arrivedId;
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (DateTime.now().isBefore(deadline)) {
      await r.emails.syncEmails('test', 'INBOX');
      final match = (await r.emails.observeEmails('test', 'INBOX').first)
          .where((e) => e.subject == subject && !e.isLocal)
          .toList();
      if (match.isNotEmpty) {
        arrived = true;
        stillStarred = match.single.isFlagged;
        arrivedId = match.single.id;
        break;
      }
    }

    expect(arrived, isTrue, reason: 'real message should arrive via sync');
    expect(
      stillStarred,
      isTrue,
      reason: 'the star set on the local copy must carry over to the real '
          'message and survive the CONDSTORE flag refresh (#565)',
    );
    expect(arrivedId, local.id, reason: 'matched in place: same row');

    // The parked star is sent now, and the server's read confirms it.
    await r.emails.flushPendingChanges('test', user.password);
    await r.emails.syncEmails('test', 'INBOX');
    final after = (await r.emails.getEmail(local.id))!;
    expect(after.isFlagged, isTrue);
    expect(
      await (r.db.select(r.db.pendingChanges)
            ..where((t) => t.state.isIn(const ['pending', 'parked'])))
          .get(),
      isEmpty,
      reason: 'the star reached the server',
    );
  });

  test('syncEmails reconciliation removes emails deleted on server', () async {
    await appendToInbox('keep');
    await appendToInbox('delete-me');

    final r = makeRepo();
    await r.accounts.addAccount(account, user.password);
    await r.emails.syncEmails('test', 'INBOX');
    expect(await r.emails.observeEmails('test', 'INBOX').first, hasLength(2));

    // Delete second message directly on the server.
    final imap = await connectImap(env: env, user: user);
    try {
      await imap.selectMailboxByPath('INBOX');
      final search = await imap.uidSearchMessages(
        searchCriteria: 'SUBJECT "delete-me"',
      );
      final uids = search.matchingSequence?.toList() ?? [];
      expect(uids, hasLength(1));
      final seq = MessageSequence.fromIds(uids, isUid: true);
      await imap.uidMarkDeleted(seq);
      await imap.uidExpunge(seq);
    } finally {
      await imap.logout();
    }

    await r.emails.syncEmails('test', 'INBOX');

    final remaining = await r.emails.observeEmails('test', 'INBOX').first;
    expect(remaining, hasLength(1));
    expect(remaining.first.subject, 'keep');
  });

  // Mark-and-sweep (#1236, SYNC-REDESIGN.md §6, phase 6a): the refetch finds
  // the cached rows again, so they keep id and body; only what the server
  // lost is swept.
  test('force resync keeps found rows with their body and sweeps lost ones',
      () async {
    await appendToInbox('resync-keep', body: 'kept body');
    await appendToInbox('resync-lost');

    final r = makeRepo();
    await r.accounts.addAccount(account, user.password);
    await r.emails.syncEmails('test', 'INBOX');
    final before = await r.emails.observeEmails('test', 'INBOX').first;
    final kept = before.singleWhere((e) => e.subject == 'resync-keep');
    final fetched = await r.emails.getEmailBody(kept.id);
    expect(fetched.textBody, contains('kept body'));

    final imap = await connectImap(env: env, user: user);
    try {
      await imap.selectMailboxByPath('INBOX');
      final search = await imap.uidSearchMessages(
        searchCriteria: 'SUBJECT "resync-lost"',
      );
      final seq = MessageSequence.fromIds(
        search.matchingSequence!.toList(),
        isUid: true,
      );
      await imap.uidMarkDeleted(seq);
      await imap.uidExpunge(seq);
    } finally {
      await imap.logout();
    }

    await r.emails.clearForResync('test');
    expect(
      await r.emails.observeEmails('test', 'INBOX').first,
      hasLength(2),
      reason: 'nothing is deleted before the refetch',
    );
    await r.emails.syncEmails('test', 'INBOX');

    final after = await r.emails.observeEmails('test', 'INBOX').first;
    expect(after.map((e) => e.subject), ['resync-keep']);
    expect(after.single.id, kept.id, reason: 'found again in place');
    final body = await (r.db.select(r.db.emailBodies)
          ..where((t) => t.emailId.equals(kept.id)))
        .getSingleOrNull();
    expect(body?.textBody, contains('kept body'));
  });

  // A UIDVALIDITY change (#1314, SYNC-REDESIGN.md §6): the folder deleted
  // and made again with the same mails gets a new UIDVALIDITY on Stalwart;
  // the cached rows are found again by Message-ID and keep id and body.
  test('a folder made again with the same mails keeps its rows (UIDVALIDITY)',
      () async {
    final folder = 'Renumbered-${DateTime.now().millisecondsSinceEpoch}';
    Future<void> append(ImapClient client, List<MimeMessage> messages) async {
      for (final message in messages) {
        await client.appendMessage(message, targetMailboxPath: folder);
      }
    }

    MimeMessage build(String subject) => (MessageBuilder()
          ..from = [MailAddress(user.email, user.email)]
          ..to = [MailAddress(user.email, user.email)]
          ..subject = subject
          ..text = 'body of $subject')
        .buildMimeMessage();
    final keepA = build('renumber-a');
    final keepB = build('renumber-b');
    final lost = build('renumber-lost');

    final setup = await connectImap(env: env, user: user);
    final int oldValidity;
    try {
      await setup.createMailbox(folder);
      await append(setup, [keepA, keepB, lost]);
      oldValidity = (await setup.selectMailboxByPath(folder)).uidValidity!;
    } finally {
      await setup.logout();
    }

    final logs = RecordingAppLogRepository();
    final r = makeRepo(appLogger: AppLogger(logs));
    await r.accounts.addAccount(account, user.password);
    try {
      await r.emails.syncEmails('test', folder);
      final before = await r.emails.observeEmails('test', folder).first;
      expect(before, hasLength(3));
      final a = before.singleWhere((e) => e.subject == 'renumber-a');
      final b = before.singleWhere((e) => e.subject == 'renumber-b');
      expect(
        (await r.emails.getEmailBody(a.id)).textBody,
        contains('body of renumber-a'),
      );

      // Deleted and made again: the same mails (B first, so UIDs swap),
      // without the lost one.
      final other = await connectImap(env: env, user: user);
      final int newValidity;
      try {
        await other.deleteMailbox(
          (await other.listMailboxes()).firstWhere((m) => m.path == folder),
        );
        await other.createMailbox(folder);
        await append(other, [keepB, keepA]);
        newValidity = (await other.selectMailboxByPath(folder)).uidValidity!;
      } finally {
        await other.logout();
      }
      expect(newValidity, isNot(oldValidity));

      await r.emails.syncEmails('test', folder);

      final after = await r.emails.observeEmails('test', folder).first;
      expect(after, hasLength(2));
      expect(after.singleWhere((e) => e.subject == 'renumber-a').id, a.id);
      expect(after.singleWhere((e) => e.subject == 'renumber-b').id, b.id);
      final rows = await (r.db.select(r.db.emails)
            ..where((t) => t.srvMailboxPath.equals(folder)))
          .get();
      expect(rows.map((e) => e.srvUidValidity).toSet(), {newValidity});
      final body = await (r.db.select(r.db.emailBodies)
            ..where((t) => t.emailId.equals(a.id)))
          .getSingleOrNull();
      expect(body?.textBody, contains('body of renumber-a'));
      final line = logs.inserts
          .singleWhere((l) => l['event'] == 'sync.uidvalidity_changed');
      final data =
          jsonDecode(line['dataJson']! as String) as Map<String, Object?>;
      expect(data['rematched'], 2);
      expect(data['removed'], 1);
    } finally {
      final cleanup = await connectImap(env: env, user: user);
      try {
        await cleanup.deleteMailbox(
          (await cleanup.listMailboxes()).firstWhere((m) => m.path == folder),
        );
      } finally {
        await cleanup.logout();
      }
    }
  });

  // A foreign move whose source this device syncs first (#1313): the row
  // gone from INBOX waits, hidden, and the destination's sync adopts it by
  // Message-ID; it keeps its id and cached body.
  test('a mail another session moved keeps its row when INBOX syncs first',
      () async {
    final folder = 'Foreign-${DateTime.now().millisecondsSinceEpoch}';
    final setup = await connectImap(env: env, user: user);
    try {
      await setup.createMailbox(folder);
    } finally {
      await setup.logout();
    }
    await appendToInbox('foreign-move', body: 'body of the moved mail');

    final logs = RecordingAppLogRepository();
    final r = makeRepo(appLogger: AppLogger(logs));
    await r.accounts.addAccount(account, user.password);
    for (final (path, role) in [('INBOX', 'inbox'), (folder, null)]) {
      await r.db.into(r.db.mailboxes).insert(
            MailboxesCompanion.insert(
              id: 'test:$path',
              accountId: 'test',
              path: path,
              name: path,
              srvName: Value(path),
              role: Value(role),
            ),
          );
    }
    try {
      await r.emails.syncEmails('test', 'INBOX');
      await r.emails.syncEmails('test', folder);
      final row = (await r.emails.observeEmails('test', 'INBOX').first).single;
      expect(
        (await r.emails.getEmailBody(row.id)).textBody,
        contains('body of the moved mail'),
      );

      // Another IMAP session moves it.
      final other = await connectImap(env: env, user: user);
      try {
        await other.selectMailboxByPath('INBOX');
        final search = await other.uidSearchMessages(
          searchCriteria: 'SUBJECT "foreign-move"',
        );
        await other.uidMove(
          MessageSequence.fromIds(
            search.matchingSequence!.toList(),
            isUid: true,
          ),
          targetMailboxPath: folder,
        );
      } finally {
        await other.logout();
      }

      await r.emails.syncEmails('test', 'INBOX');
      expect(await r.emails.observeEmails('test', 'INBOX').first, isEmpty);
      final waiting = await (r.db.select(r.db.emails)
            ..where((t) => t.id.equals(row.id)))
          .getSingle();
      expect((waiting.srvGone, waiting.mailboxPath), (true, ''));
      expect(waiting.foreignMoveWaitSeq, isNotNull);

      await r.emails.syncEmails('test', folder);

      final moved = (await r.emails.observeEmails('test', folder).first).single;
      expect(moved.id, row.id);
      final rows = await r.db.select(r.db.emails).get();
      expect(rows, hasLength(1));
      expect(rows.single.srvMailboxPath, folder);
      final body = await (r.db.select(r.db.emailBodies)
            ..where((t) => t.emailId.equals(row.id)))
          .getSingleOrNull();
      expect(body?.textBody, contains('body of the moved mail'));
      expect(
        logs.inserts.where((l) => l['event'] == 'email.foreign_move_adopted'),
        hasLength(1),
      );
    } finally {
      final cleanup = await connectImap(env: env, user: user);
      try {
        await cleanup.deleteMailbox(
          (await cleanup.listMailboxes()).firstWhere((m) => m.path == folder),
        );
      } finally {
        await cleanup.logout();
      }
    }
  });

  // A read change queued (offline) before another session moved the mail
  // (#1326): Stalwart answers the STORE to the UID the mail left with OK and
  // changes nothing. The change must not count as done; it follows the
  // mail once the sync carried the row over, and is set there.
  test(
      'a read change queued before another session moved the mail is set '
      'in its new folder', () async {
    final folder = 'FlagMove-${DateTime.now().millisecondsSinceEpoch}';
    final setup = await connectImap(env: env, user: user);
    try {
      await setup.createMailbox(folder);
    } finally {
      await setup.logout();
    }
    await appendToInbox('flag-then-moved');

    /// The mail's flags in [path] on the server, or null when not there.
    Future<List<String>?> serverFlagsIn(String path) async {
      final client = await connectImap(env: env, user: user);
      try {
        await client.selectMailboxByPath(path);
        final search = await client.uidSearchMessages(
          searchCriteria: 'SUBJECT "flag-then-moved"',
        );
        final uids = search.matchingSequence?.toList() ?? const <int>[];
        if (uids.isEmpty) return null;
        final fetch = await client.uidFetchMessages(
          MessageSequence.fromIds(uids, isUid: true),
          'FLAGS',
        );
        return fetch.messages.single.flags ?? const [];
      } finally {
        await client.logout();
      }
    }

    final logs = RecordingAppLogRepository();
    final r = makeRepo(appLogger: AppLogger(logs));
    await r.accounts.addAccount(account, user.password);
    for (final (path, role) in [('INBOX', 'inbox'), (folder, null)]) {
      await r.db.into(r.db.mailboxes).insert(
            MailboxesCompanion.insert(
              id: 'test:$path',
              accountId: 'test',
              path: path,
              name: path,
              srvName: Value(path),
              role: Value(role),
            ),
          );
    }
    try {
      await r.emails.syncEmails('test', 'INBOX');
      await r.emails.syncEmails('test', folder);
      final row = (await r.emails.observeEmails('test', 'INBOX').first).single;
      expect(row.isSeen, isFalse);
      // Queued, not sent yet (the device is offline).
      await r.emails.setFlag(row.id, seen: true);

      final other = await connectImap(env: env, user: user);
      try {
        await other.selectMailboxByPath('INBOX');
        final search = await other.uidSearchMessages(
          searchCriteria: 'SUBJECT "flag-then-moved"',
        );
        await other.uidMove(
          MessageSequence.fromIds(
            search.matchingSequence!.toList(),
            isUid: true,
          ),
          targetMailboxPath: folder,
        );
      } finally {
        await other.logout();
      }

      // Back online: the flush comes first and sends the STORE to the UID
      // the mail left. It hit nothing, so the change stays queued.
      await r.emails.flushPendingChanges('test', user.password);
      expect(await serverFlagsIn(folder), isNot(contains(r'\Seen')));
      final kept = await unsettledChanges(r.db);
      expect([for (final c in kept) c.state], ['pending']);
      expect(
        logs.inserts
            .where((l) => l['event'] == 'pending_change.target_vanished'),
        hasLength(1),
      );

      await r.emails.syncEmails('test', 'INBOX');
      await r.emails.syncEmails('test', folder);
      await r.emails.flushPendingChanges('test', user.password);

      expect(await serverFlagsIn(folder), contains(r'\Seen'));
      expect(await unsettledChanges(r.db), isEmpty);
      final moved = (await r.emails.observeEmails('test', folder).first).single;
      expect((moved.id, moved.isSeen), (row.id, true));
    } finally {
      final cleanup = await connectImap(env: env, user: user);
      try {
        await cleanup.deleteMailbox(
          (await cleanup.listMailboxes()).firstWhere((m) => m.path == folder),
        );
      } finally {
        await cleanup.logout();
      }
    }
  });

  test('getEmailBody fetches body from IMAP and caches it', () async {
    await appendToInbox('body-test', body: 'Hello from IMAP body');

    final r = makeRepo();
    await r.accounts.addAccount(account, user.password);
    await r.emails.syncEmails('test', 'INBOX');

    final emails = await r.emails.observeEmails('test', 'INBOX').first;
    final emailId = emails.first.id;

    final body = await r.emails.getEmailBody(emailId);
    expect(body.textBody, contains('Hello from IMAP body'));

    // Second call returns cached result without another IMAP connection.
    // We verify by checking the body is identical (no error = no IMAP call).
    final cached = await r.emails.getEmailBody(emailId);
    expect(cached.textBody, body.textBody);
  });

  test(
    'blob expiry: re-fetches body when cachedAt is null (legacy row)',
    () async {
      await appendToInbox('legacy-body-test', body: 'Fresh from server');

      final r = makeRepo();
      await r.accounts.addAccount(account, user.password);
      await r.emails.syncEmails('test', 'INBOX');

      final emails = await r.emails.observeEmails('test', 'INBOX').first;
      final emailId = emails.first.id;

      // Simulate a legacy row with no cachedAt.
      await r.db.into(r.db.emailBodies).insertOnConflictUpdate(
            EmailBodiesCompanion.insert(
              emailId: emailId,
              textBody: const Value('stale text'),
              cachedAt: const Value(null),
            ),
          );

      final body = await r.emails.getEmailBody(emailId);
      expect(body.textBody, contains('Fresh from server'));
    },
  );

  test(
    'getEmailBody(forceRefresh: true) bypasses the IMAP body cache',
    () async {
      await appendToInbox('force-refresh', body: 'Force refresh content');

      final r = makeRepo();
      await r.accounts.addAccount(account, user.password);
      await r.emails.syncEmails('test', 'INBOX');

      final emails = await r.emails.observeEmails('test', 'INBOX').first;
      final emailId = emails.first.id;

      await r.emails.getEmailBody(emailId);
      // Rewind cachedAt so the refresh produces a strictly newer timestamp.
      final stale = DateTime.now().subtract(const Duration(hours: 1));
      await (r.db.update(r.db.emailBodies)
            ..where((t) => t.emailId.equals(emailId)))
          .write(EmailBodiesCompanion(cachedAt: Value(stale)));

      final refreshed =
          await r.emails.getEmailBody(emailId, forceRefresh: true);
      expect(refreshed.textBody, contains('Force refresh content'));

      final row = await (r.db.select(r.db.emailBodies)
            ..where((t) => t.emailId.equals(emailId)))
          .getSingle();
      expect(row.cachedAt!.isAfter(stale), isTrue);
    },
  );

  test(
    'blob expiry: re-fetches body when cached row has null mimeTreeJson',
    () async {
      await appendToInbox('null-mime-tree', body: 'Self-heal body');

      final r = makeRepo();
      await r.accounts.addAccount(account, user.password);
      await r.emails.syncEmails('test', 'INBOX');

      final emails = await r.emails.observeEmails('test', 'INBOX').first;
      final emailId = emails.first.id;

      // Simulate a row written by an older app version: textBody only, no
      // mimeTreeJson, and the timestamp well within TTL.
      await r.db.into(r.db.emailBodies).insertOnConflictUpdate(
            EmailBodiesCompanion.insert(
              emailId: emailId,
              textBody: const Value('legacy text'),
              attachmentsJson: const Value('[]'),
              cachedAt: Value(DateTime.now()),
            ),
          );
      var row = await (r.db.select(r.db.emailBodies)
            ..where((t) => t.emailId.equals(emailId)))
          .getSingle();
      expect(row.mimeTreeJson, isNull);

      // A normal read should trigger a network fetch because the cached row
      // lacks mimeTreeJson, and persist the refreshed data.
      final body = await r.emails.getEmailBody(emailId);
      expect(body.textBody, contains('Self-heal body'));

      row = await (r.db.select(r.db.emailBodies)
            ..where((t) => t.emailId.equals(emailId)))
          .getSingle();
      expect(row.mimeTreeJson, isNotNull);
    },
  );

  test(
    'blob expiry: re-fetches body when cachedAt is older than 7 days',
    () async {
      await appendToInbox('old-body-test', body: 'Current content');

      final r = makeRepo();
      await r.accounts.addAccount(account, user.password);
      await r.emails.syncEmails('test', 'INBOX');

      final emails = await r.emails.observeEmails('test', 'INBOX').first;
      final emailId = emails.first.id;

      // Simulate a row cached 8 days ago.
      await r.db.into(r.db.emailBodies).insertOnConflictUpdate(
            EmailBodiesCompanion.insert(
              emailId: emailId,
              textBody: const Value('old text'),
              cachedAt: Value(DateTime.now().subtract(const Duration(days: 8))),
            ),
          );

      final body = await r.emails.getEmailBody(emailId);
      expect(body.textBody, contains('Current content'));
    },
  );

  // Sends a plain test mail from the test user to itself.
  Future<void> sendToSelf(EmailRepositoryImpl emails, String subject) =>
      emails.sendEmail(
        'test',
        EmailDraft(
          from: EmailAddress(name: user.email, email: user.email),
          to: [EmailAddress(name: user.email, email: user.email)],
          cc: [],
          subject: subject,
          body: 'Integration test message',
        ),
      );

  test('sendEmail delivers via SMTP and appends copy to Sent folder', () async {
    final subject = 'send-${DateTime.now().millisecondsSinceEpoch}';
    final r = makeRepo();
    await r.accounts.addAccount(account, user.password);

    await sendToSelf(r.emails, subject);

    final client = await connectImap(env: env, user: user);
    try {
      final sent = await client.selectMailboxByPath('Sent');
      expect(sent.messagesExists, greaterThan(0));
    } finally {
      await client.logout();
    }
  });

  // #918: the user sends a mail, opens Sent, and it has to be there — not only
  // after the background loop next happens to sync that folder.
  test('sendEmail shows the mail in Sent right away, exactly once', () async {
    final subject = 'sent-now-${DateTime.now().millisecondsSinceEpoch}';
    final r = makeRepo();
    await r.accounts.addAccount(account, user.password);

    // The Sent folder is resolved by role, so the cache row has to exist —
    // this is what the mailbox sync writes from Stalwart's \Sent SPECIAL-USE
    // flag.
    await r.db.into(r.db.mailboxes).insert(
          MailboxesCompanion.insert(
            id: 'test:Sent',
            accountId: 'test',
            path: 'Sent',
            name: 'Sent',
            role: const Value('sent'),
          ),
        );

    await sendToSelf(r.emails, subject);

    var matching = (await r.emails.observeEmails('test', 'Sent').first)
        .where((e) => e.subject == subject)
        .toList();
    expect(
      matching,
      hasLength(1),
      reason: 'the sent copy must be visible without any sync',
    );

    // Stalwart supports UIDPLUS, so the row we wrote carries the server's UID
    // and the sync that fetches it updates that row instead of adding a second.
    await r.emails.syncEmails('test', 'Sent');
    matching = (await r.emails.observeEmails('test', 'Sent').first)
        .where((e) => e.subject == subject)
        .toList();
    expect(matching, hasLength(1));
    expect(matching.single.isLocal, isFalse);
  });

  // #1400: before the mailbox sync has told us which folder is Sent, the
  // copy goes to the fallback "Sent" without a role. Its arrival must not be
  // paired with the inbox note of the same mail-to-self, or the real inbox
  // delivery is left as a second inbox row next to the note. The inbox is
  // known, so the note exists.
  test('mail to self sent before the Sent role is known: one row per folder',
      () async {
    final subject = 'no-sent-role-${DateTime.now().millisecondsSinceEpoch}';
    final r = makeRepo();
    await r.accounts.addAccount(account, user.password);
    // The inbox is known (the note is written into the role-'inbox' folder);
    // no folder has the sent role yet.
    await r.db.into(r.db.mailboxes).insert(
          MailboxesCompanion.insert(
            id: 'test:INBOX',
            accountId: 'test',
            path: 'INBOX',
            name: 'INBOX',
            role: const Value('inbox'),
          ),
        );

    await r.emails.enqueueSend(
      'test',
      EmailDraft(
        from: EmailAddress(name: user.email, email: user.email),
        to: [EmailAddress(name: user.email, email: user.email)],
        cc: const [],
        subject: subject,
        body: 'note to self',
      ),
    );
    await r.emails.flushOutbox('test', user.password);

    Future<List<model.Email>> rowsIn(String path) async =>
        (await r.emails.observeEmails('test', path).first)
            .where((e) => e.subject == subject)
            .toList();

    await r.emails.syncEmails('test', 'Sent');
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (DateTime.now().isBefore(deadline)) {
      await r.emails.syncEmails('test', 'INBOX');
      if ((await rowsIn('INBOX')).any((e) => !e.isLocal)) break;
    }

    expect(await rowsIn('INBOX'), hasLength(1), reason: 'one inbox row');
    expect((await rowsIn('INBOX')).single.isLocal, isFalse);
    expect(await rowsIn('Sent'), hasLength(1), reason: 'one Sent row');
  });

  test('searchEmails returns messages matching query', () async {
    final uniqueWord = 'searchable-${DateTime.now().millisecondsSinceEpoch}';
    await appendToInbox(uniqueWord);

    final r = makeRepo();
    await r.accounts.addAccount(account, user.password);
    await r.emails.syncEmails('test', 'INBOX');

    final results = await r.emails.searchEmails('test', 'INBOX', uniqueWord);
    expect(results, hasLength(1));
    expect(results.first.subject, uniqueWord);
  });

  test('searchEmails returns empty list when no messages match', () async {
    await appendToInbox('unrelated subject');

    final r = makeRepo();
    await r.accounts.addAccount(account, user.password);
    await r.emails.syncEmails('test', 'INBOX');

    final results = await r.emails.searchEmails(
      'test',
      'INBOX',
      'xyzzy-no-match',
    );
    expect(results, isEmpty);
  });

  test('flushPendingChanges applies flag_seen to server', () async {
    await appendToInbox('flag-test');

    final r = makeRepo();
    await r.accounts.addAccount(account, user.password);
    await r.emails.syncEmails('test', 'INBOX');

    final emails = await r.emails.observeEmails('test', 'INBOX').first;
    await r.emails.setFlag(emails.first.id, seen: true);
    await r.emails.flushPendingChanges('test', user.password);

    final client = await connectImap(env: env, user: user);
    try {
      await client.selectMailboxByPath('INBOX');
      final seen = await client.uidSearchMessages(searchCriteria: 'SEEN');
      expect(seen.matchingSequence?.toList() ?? [], isNotEmpty);
    } finally {
      await client.logout();
    }
  });

  test('a STORE the server answers with BAD fails at once (#1316)', () async {
    await appendToInbox('bad-flag-test');

    final logs = RecordingAppLogRepository();
    final r = makeRepo(appLogger: AppLogger(logs));
    await r.accounts.addAccount(account, user.password);
    await r.emails.syncEmails('test', 'INBOX');
    final email = (await r.emails.observeEmails('test', 'INBOX').first).single;
    // `(` cannot be in a keyword: Stalwart answers `BAD Unsupported flag.`
    await r.db.into(r.db.pendingChanges).insert(
          PendingChangesCompanion.insert(
            accountId: 'test',
            resourceType: 'Email',
            resourceId: email.id,
            changeType: 'add_keywords',
            payload: jsonEncode({
              'uid': email.uid,
              'mailboxPath': 'INBOX',
              'keywords': ['bad(flag'],
            }),
            createdAt: DateTime.now(),
          ),
        );

    await r.emails.flushPendingChanges('test', user.password);

    final change = await r.db.select(r.db.pendingChanges).getSingle();
    expect(change.state, 'failed', reason: change.lastError);
    expect(change.attempts, 1);
    expect(change.lastError, startsWith('BAD '));
    final failed = await r.emails.observeFailedMutations('test').first;
    expect(failed.single.failed, isTrue);
    await pumpEventQueue();
    final warn =
        logs.rows.singleWhere((l) => l.event == 'pending_change.bad_command');
    expect(warn.message, contains(change.lastError));
  });

  test('flushPendingChanges moves email to destination folder', () async {
    await appendToInbox('move-test');

    final setup = await connectImap(env: env, user: user);
    try {
      await _ensureMailbox(setup, 'Trash');
    } finally {
      await setup.logout();
    }

    final r = makeRepo();
    await r.accounts.addAccount(account, user.password);
    await r.emails.syncEmails('test', 'INBOX');

    final emails = await r.emails.observeEmails('test', 'INBOX').first;
    await r.emails.moveEmail(emails.first.id, 'Trash');
    await r.emails.flushPendingChanges('test', user.password);

    final client = await connectImap(env: env, user: user);
    try {
      final inbox = await client.selectMailboxByPath('INBOX');
      expect(inbox.messagesExists, 0);
      final trash = await client.selectMailboxByPath('Trash');
      expect(trash.messagesExists, greaterThan(0));
    } finally {
      await client.logout();
    }
  });

  test('flushPendingChanges deletes email from server', () async {
    await appendToInbox('delete-test');

    final r = makeRepo();
    await r.accounts.addAccount(account, user.password);
    await r.emails.syncEmails('test', 'INBOX');

    final emails = await r.emails.observeEmails('test', 'INBOX').first;
    await r.emails.deleteEmail(emails.first.id);
    await r.emails.flushPendingChanges('test', user.password);

    final client = await connectImap(env: env, user: user);
    try {
      final inbox = await client.selectMailboxByPath('INBOX');
      expect(inbox.messagesExists, 0);
    } finally {
      await client.logout();
    }
  });

  group('undo of a delete survives a sync (#1048)', () {
    Future<
        ({
          AppDatabase db,
          AccountRepositoryImpl accounts,
          EmailRepositoryImpl emails,
        })> setUpDeletable(String subject) async {
      await appendToInbox(subject);
      final setup = await connectImap(env: env, user: user);
      try {
        await _ensureMailbox(setup, 'Trash');
      } finally {
        await setup.logout();
      }
      final r = makeRepo();
      await r.accounts.addAccount(account, user.password);
      await r.db.into(r.db.mailboxes).insert(
            MailboxesCompanion.insert(
              id: 'test:Trash',
              accountId: 'test',
              path: 'Trash',
              name: 'Trash',
              role: const Value('trash'),
            ),
          );
      await r.emails.syncEmails('test', 'INBOX');
      return r;
    }

    Future<void> expectBackInInbox(
      ({
        AppDatabase db,
        AccountRepositoryImpl accounts,
        EmailRepositoryImpl emails,
      }) r,
      String subject,
    ) async {
      // Everything was sent; the moves stay acked until a read confirms
      // where the mail is (SYNC.md §6a).
      expect(
        await (r.db.select(r.db.pendingChanges)
              ..where((t) => t.state.equals('acked').not()))
            .get(),
        isEmpty,
      );
      await r.emails.syncEmails('test', 'INBOX');
      await r.emails.syncEmails('test', 'Trash');
      expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);

      final inbox = await r.emails.observeEmails('test', 'INBOX').first;
      expect(inbox.map((e) => e.subject), [subject]);
      expect(await r.emails.observeEmails('test', 'Trash').first, isEmpty);

      final client = await connectImap(env: env, user: user);
      try {
        expect((await client.selectMailboxByPath('INBOX')).messagesExists, 1);
        expect((await client.selectMailboxByPath('Trash')).messagesExists, 0);
      } finally {
        await client.logout();
      }
    }

    test('reverse move after the delete reached the server', () async {
      const subject = 'undo-after-flush';
      final r = await setUpDeletable(subject);
      final original =
          (await r.emails.observeEmails('test', 'INBOX').first).single;

      await r.emails.deleteEmail(original.id);
      await r.emails.flushPendingChanges('test', user.password);

      // What UndoService does once the row was re-keyed into Trash.
      final current = await r.emails.findEmailByMessageId(
        'test',
        original.messageId!,
        preferMailboxPath: 'Trash',
      );
      expect(current!.mailboxPath, 'Trash');
      await r.emails.moveEmail(current.id, 'INBOX');
      await r.emails.flushPendingChanges('test', user.password);

      await expectBackInInbox(r, subject);
    });

    test('reverse move queued behind a delete that could not be cancelled',
        () async {
      const subject = 'undo-before-flush';
      final r = await setUpDeletable(subject);
      final original =
          (await r.emails.observeEmails('test', 'INBOX').first).single;

      await r.emails.deleteEmail(original.id);
      // The first flush attempt failed (e.g. offline), so Undo cannot cancel
      // the move and queues the reverse move with the stale INBOX UID.
      await (r.db.update(r.db.pendingChanges)
            ..where((t) => t.resourceId.equals(original.id)))
          .write(const PendingChangesCompanion(attempts: Value(1)));
      expect(await r.emails.cancelPendingChange(original.id, 'move'), isFalse);
      await r.emails.moveEmail(original.id, 'INBOX');

      await r.emails.flushPendingChanges('test', user.password);

      await expectBackInInbox(r, subject);
    });
  });

  // Regression: the in-app "sync" button calls syncEmails directly and does
  // not invoke flushPendingChanges itself. After a local delete, the message
  // is removed from the local DB optimistically but still lives on the server
  // until the pending change is flushed. If syncEmails runs before that flush,
  // it must not resurrect the deleted row from the server.
  test('syncEmails after local delete does not resurrect message', () async {
    await appendToInbox('delete-and-sync');

    final r = makeRepo();
    await r.accounts.addAccount(account, user.password);
    await r.emails.syncEmails('test', 'INBOX');

    final emails = await r.emails.observeEmails('test', 'INBOX').first;
    expect(emails, hasLength(1));

    // User taps delete in the UI: enqueues a pending change, drops local row.
    await r.emails.deleteEmail(emails.first.id);
    expect(await r.emails.observeEmails('test', 'INBOX').first, isEmpty);

    // User taps the sync button: syncEmails runs without flushPendingChanges.
    await r.emails.syncEmails('test', 'INBOX');

    final after = await r.emails.observeEmails('test', 'INBOX').first;
    expect(
      after,
      isEmpty,
      reason: 'deleted message must not reappear on next sync',
    );

    // The pending delete must still be queued for the next flush.
    final pending = await r.db.select(r.db.pendingChanges).get();
    expect(pending, hasLength(1));
    expect(pending.first.changeType, 'delete');
  });

  test(
    'downloadAttachment fetches binary attachment bytes from IMAP',
    () async {
      final attachmentBytes = Uint8List.fromList(
        List.generate(32, (i) => i + 1),
      );
      const attachmentName = 'hello.bin';
      const attachmentMime = 'application/octet-stream';

      // Build a multipart email with a binary attachment and append it.
      final client = await connectImap(env: env, user: user);
      try {
        final builder = MessageBuilder()
          ..from = [MailAddress(user.email, user.email)]
          ..to = [MailAddress(user.email, user.email)]
          ..subject = 'attach-${DateTime.now().millisecondsSinceEpoch}'
          ..text = 'See attachment.';
        builder.addBinary(
          attachmentBytes,
          MediaType.fromText(attachmentMime),
          filename: attachmentName,
        );
        await client.appendMessage(
          builder.buildMimeMessage(),
          targetMailboxPath: 'INBOX',
        );
      } finally {
        await client.logout();
      }

      final r = makeRepo();
      await r.accounts.addAccount(account, user.password);
      await r.emails.syncEmails('test', 'INBOX');

      final emails = await r.emails.observeEmails('test', 'INBOX').first;
      expect(emails, hasLength(1));
      expect(emails.first.hasAttachment, isTrue);

      final body = await r.emails.getEmailBody(emails.first.id);
      expect(body.attachments, hasLength(1));
      expect(body.attachments.first.filename, attachmentName);
      expect(body.attachments.first.contentType, attachmentMime);
      expect(body.attachments.first.fetchPartId, isNotEmpty);

      final path = await r.emails.downloadAttachment(
        emails.first.id,
        body.attachments.first,
      );
      final downloaded = await File(path).readAsBytes();
      expect(downloaded, equals(attachmentBytes));
    },
  );

  test('local Sieve star + keyword + fileinto reach the server', () async {
    await appendToInbox('Lunch on Friday');
    final client = await connectImap(env: env, user: user);
    addTearDown(client.logout);
    await _ensureMailbox(client, 'Trash');

    final r = makeRepo();
    await r.accounts.addAccount(account, user.password);
    await r.db.into(r.db.localSieveScripts).insert(
          LocalSieveScriptsCompanion.insert(
            accountId: 'test',
            name: 'lunch',
            content: const Value(r'''
require ["fileinto", "imap4flags"];
if header :contains "subject" "lunch" {
  setflag "\\Flagged";
  addflag "Work";
  fileinto "Trash";
}
'''),
            isActive: const Value(true),
          ),
        );
    await r.emails.syncEmails('test', 'INBOX');
    expect(await r.emails.applySieveRules('test'), 1);
    await r.emails.flushPendingChanges('test', user.password);
    // Everything was sent. The star is acked: it keeps showing until a
    // read confirms it (SYNC.md §6a).
    expect(
      await (r.db.select(r.db.pendingChanges)
            ..where((t) => t.state.equals('acked').not()))
          .get(),
      isEmpty,
    );
    // The sync of Trash, where the mail is now, reads the star back and
    // drops it.
    await r.emails.syncEmails('test', 'Trash');
    expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);

    expect((await client.selectMailboxByPath('INBOX')).messagesExists, 0);
    await client.selectMailboxByPath('Trash');
    final fetch =
        await client.fetchMessages(MessageSequence.fromAll(), 'FLAGS');
    // Flag names are case-insensitive (RFC 9051 §2.3.2); Stalwart 1.x
    // stores keywords lowercased.
    final flags = [
      for (final f in fetch.messages.single.flags ?? <String>[])
        f.toLowerCase(),
    ];
    expect(flags, containsAll([r'\flagged', 'work']));
    expect(flags, isNot(contains(r'\seen')));
  });
}

/// INBOX as a fresh SELECT reports it, like the IDLE connection sees it.
Future<ImapMailboxState> _selectInbox(
  StalwartEnv env,
  StalwartTestUser user,
) async {
  final client = await connectImap(env: env, user: user);
  try {
    final mbox = await client.selectMailboxByPath(
      'INBOX',
      enableCondStore: client.serverInfo.supports('CONDSTORE'),
    );
    return ImapMailboxState(
      uidNext: mbox.uidNext,
      exists: mbox.messagesExists,
      highestModSeq: mbox.highestModSequence,
    );
  } finally {
    await client.logout();
  }
}
