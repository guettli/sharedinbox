import 'dart:convert';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:sharedinbox/core/models/account.dart';
import 'package:sharedinbox/core/repositories/mailbox_repository.dart';
import 'package:sharedinbox/core/services/app_logger.dart';
import 'package:sharedinbox/data/db/database.dart' hide Account;
import 'package:sharedinbox/data/db/mailbox_fold.dart'
    show deleteMailboxOp, mailboxResourceType;
import 'package:sharedinbox/data/repositories/account_repository_impl.dart';
import 'package:sharedinbox/data/repositories/mailbox_repository_impl.dart';

import 'account_repository_impl_test.dart' show MapSecureStorage;
import 'db_test_helper.dart';
import 'fake_imap.dart' show SnoozeSpyImapClient;
import 'helpers/jmap_test_server.dart';
import 'helpers/test_accounts.dart';
import 'recording_app_log_repository.dart';

const _jmapAccount = Account(
  id: 'jmap-1',
  displayName: 'Alice',
  email: 'alice@example.com',
  type: AccountType.jmap,
  jmapUrl: 'https://jmap.example.com/.well-known/jmap',
);

typedef _Rig = ({
  AppDatabase db,
  MailboxRepositoryImpl repo,
  RecordingAppLogRepository logs,
  AccountRepositoryImpl accounts,
});

/// An account with its server Sent folder [sentPath] and the second Sent
/// folder [plainPath] (IMAP paths, or JMAP mailbox ids).
Future<_Rig> _rig(
  Account account, {
  SnoozeSpyImapClient? imapClient,
  http.Client? httpClient,
  String sentPath = 'Sent Items',
  String plainPath = 'Sent',
}) async {
  final db = openTestDatabase();
  final accounts = AccountRepositoryImpl(db, MapSecureStorage());
  final logs = RecordingAppLogRepository();
  final repo = MailboxRepositoryImpl(
    db,
    accounts,
    imapConnect: (_, __, ___) async {
      if (imapClient == null) throw StateError('no IMAP in this test');
      return imapClient;
    },
    httpClient: httpClient,
    appLogger: AppLogger(logs),
  );
  await accounts.addAccount(account, 'pw');
  for (final (path, name, role) in [
    (sentPath, 'Sent Items', 'sent'),
    (plainPath, 'Sent', null),
  ]) {
    await db.into(db.mailboxes).insert(
          MailboxesCompanion.insert(
            id: '${account.id}:$path',
            accountId: account.id,
            path: path,
            name: name,
            srvName: Value(name),
            displayPath: Value(name),
            role: Value(role),
          ),
        );
  }
  return (db: db, repo: repo, logs: logs, accounts: accounts);
}

Future<List<PendingChangeRow>> _folderDeletes(AppDatabase db) =>
    (db.select(db.pendingChanges)
          ..where((t) => t.changeType.equals(deleteMailboxOp)))
        .get();

Future<void> _queueChange(
  AppDatabase db,
  String changeType,
  Map<String, Object?> payload, {
  String state = 'pending',
}) =>
    db.into(db.pendingChanges).insert(
          PendingChangesCompanion.insert(
            accountId: 'acc-1',
            resourceType: 'Email',
            resourceId: 'acc-1:x:1',
            changeType: changeType,
            payload: jsonEncode(payload),
            createdAt: DateTime(2026),
            state: Value(state),
          ),
        );

/// A JMAP server whose `Sent` mailbox (`c`) holds [ids]: an `Email/set`
/// moving mail out of it takes the mail out of the next `Email/query`.
/// Collects every method call in [calls].
http.Client _jmapServer(List<String> ids, List<List<dynamic>> calls) {
  final inSent = [...ids];
  return MockClient((req) async {
    if (req.url.path.contains('well-known')) {
      return jmapSessionResponse(accountId: 'acct1');
    }
    final call = jmapMethodCalls(req).single;
    calls.add(call);
    final args = call[1] as Map<String, dynamic>;
    if (call[0] == 'Email/query') {
      return jmapApiResponse([
        [
          'Email/query',
          {'ids': inSent.take(args['limit'] as int).toList()},
          call[2],
        ],
      ]);
    }
    final update = args['update'] as Map<String, dynamic>;
    inSent.removeWhere(update.containsKey);
    return jmapApiResponse([
      [
        'Email/set',
        {
          'updated': {for (final id in update.keys) id: null},
        },
        call[2],
      ],
    ]);
  });
}

void main() {
  setUpAll(configureSqliteForTests);

  group('mergeMailboxInto', () {
    test('IMAP: UID MOVEs every mail, then queues the folder delete', () async {
      final spy = SnoozeSpyImapClient(
        searchResultsByMailbox: {
          'Sent': [3, 5, 8],
        },
      );
      final r = await _rig(testImapAccount, imapClient: spy);

      final moved =
          await r.repo.mergeMailboxInto('acc-1', 'Sent', 'Sent Items');

      expect(moved, 3);
      expect(spy.selects, ['Sent']);
      expect(spy.moves, ['Sent:3,5,8->Sent Items']);
      final deletes = await _folderDeletes(r.db);
      expect(deletes.map((d) => d.resourceId), ['acc-1:Sent']);
      // Without removeEmails: a folder not empty on the server is refused.
      final payload =
          jsonDecode(deletes.single.payload) as Map<String, dynamic>;
      expect(payload['removeEmails'], isNot(true));
      final merge = r.logs.rows.where((e) => e.event == 'mailbox.merge');
      expect(merge.single.dataJson, contains('"moved":3'));
    });

    test(
        'IMAP: the UID MOVE target goes with its parents encoded and its '
        'leaf decoded (enough_mail encodes the leaf itself)', () async {
      for (final (target, wire) in [
        ('Éléments envoyés', 'Éléments envoyés'),
        ('Ordner Ä/Éléments & co', 'Ordner &AMQ-/Éléments & co'),
      ]) {
        final spy = SnoozeSpyImapClient(
          searchResultsByMailbox: {
            'Sent': [7],
          },
        );
        final r =
            await _rig(testImapAccount, imapClient: spy, sentPath: target);

        await r.repo.mergeMailboxInto('acc-1', 'Sent', target);

        expect(spy.moves, ['Sent:7->$wire']);
      }
    });

    test('IMAP: a merge again after the server refused the delete works',
        () async {
      final spy = SnoozeSpyImapClient(
        searchResultsByMailbox: {
          'Sent': [9],
        },
      );
      final r = await _rig(testImapAccount, imapClient: spy);
      // An earlier merge's delete, refused: mail arrived in the meantime.
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: mailboxResourceType,
              resourceId: 'acc-1:Sent',
              changeType: deleteMailboxOp,
              payload: '{}',
              createdAt: DateTime(2026),
              state: const Value('failed'),
            ),
          );

      expect(await r.repo.mergeMailboxInto('acc-1', 'Sent', 'Sent Items'), 1);
      final deletes = await _folderDeletes(r.db);
      expect(deletes.map((d) => d.state), isNot(contains('failed')));
      expect(deletes, hasLength(1));
    });

    test('IMAP: an empty folder is only deleted', () async {
      final spy = SnoozeSpyImapClient(searchResultsByMailbox: {});
      final r = await _rig(testImapAccount, imapClient: spy);

      expect(await r.repo.mergeMailboxInto('acc-1', 'Sent', 'Sent Items'), 0);
      expect(spy.moves, isEmpty);
      expect(await _folderDeletes(r.db), hasLength(1));
    });

    test('IMAP: moves in batches of 50', () async {
      final uids = [for (var i = 1; i <= 120; i++) i];
      final spy = SnoozeSpyImapClient(searchResultsByMailbox: {'Sent': uids});
      final r = await _rig(testImapAccount, imapClient: spy);

      expect(
        await r.repo.mergeMailboxInto('acc-1', 'Sent', 'Sent Items'),
        120,
      );
      expect(spy.moves, hasLength(3));
    });

    test('JMAP: Email/set takes each mail out of from and into into', () async {
      final calls = <List<dynamic>>[];
      final r = await _rig(
        _jmapAccount,
        httpClient: _jmapServer(['e1', 'e2'], calls),
        sentPath: 'b',
        plainPath: 'c',
      );

      final moved = await r.repo.mergeMailboxInto('jmap-1', 'c', 'b');

      expect(moved, 2);
      final methods = [for (final c in calls) c[0]];
      expect(methods, [
        'Email/query',
        'Email/set',
        'Email/query',
      ]);
      expect((calls[0][1] as Map)['filter'], {'inMailbox': 'c'});
      expect((calls[1][1] as Map)['update'], {
        for (final id in ['e1', 'e2'])
          id: {'mailboxIds/c': null, 'mailboxIds/b': true},
      });
      final deletes = await _folderDeletes(r.db);
      expect(deletes.map((d) => d.resourceId), ['jmap-1:c']);
    });

    test('JMAP: a refused update fails the merge and deletes nothing',
        () async {
      final client = MockClient((req) async {
        if (req.url.path.contains('well-known')) {
          return jmapSessionResponse(accountId: 'acct1');
        }
        final call = jmapMethodCalls(req).single;
        if (call[0] == 'Email/query') {
          return jmapApiResponse([
            [
              'Email/query',
              {
                'ids': ['e1'],
              },
              call[2],
            ],
          ]);
        }
        return jmapApiResponse([
          [
            'Email/set',
            {
              'notUpdated': {
                'e1': {'type': 'forbidden'},
              },
            },
            call[2],
          ],
        ]);
      });
      final r = await _rig(
        _jmapAccount,
        httpClient: client,
        sentPath: 'b',
        plainPath: 'c',
      );

      await expectLater(
        r.repo.mergeMailboxInto('jmap-1', 'c', 'b'),
        throwsA(isA<Exception>()),
      );
      expect(await _folderDeletes(r.db), isEmpty);
    });

    group('refuses while a change touching the folder is unsettled', () {
      for (final (label, type, payload, state) in [
        (
          'a flag change of a mail in it',
          'flag_seen',
          {'uid': 1, 'mailboxPath': 'Sent', 'seen': true},
          'pending'
        ),
        (
          'a move into it',
          'move',
          {'uid': 1, 'mailboxPath': 'INBOX', 'dest': 'Sent'},
          'pending'
        ),
        (
          'a failed move out of it',
          'move',
          {'uid': 1, 'mailboxPath': 'Sent', 'dest': 'INBOX'},
          'failed'
        ),
      ]) {
        test(label, () async {
          final spy = SnoozeSpyImapClient();
          final r = await _rig(testImapAccount, imapClient: spy);
          await _queueChange(r.db, type, payload, state: state);

          await expectLater(
            r.repo.mergeMailboxInto('acc-1', 'Sent', 'Sent Items'),
            throwsA(isA<MergeBlockedException>()),
          );
          expect(spy.selects, isEmpty, reason: 'no server command');
          expect(await _folderDeletes(r.db), isEmpty);
        });
      }

      test('but not for an acked change or one of another folder', () async {
        final spy = SnoozeSpyImapClient();
        final r = await _rig(testImapAccount, imapClient: spy);
        await _queueChange(
          r.db,
          'flag_seen',
          {'uid': 1, 'mailboxPath': 'Sent', 'seen': true},
          state: 'acked',
        );
        await _queueChange(
          r.db,
          'move',
          {'uid': 1, 'mailboxPath': 'INBOX', 'dest': 'Archive'},
        );

        expect(await r.repo.mergeMailboxInto('acc-1', 'Sent', 'Sent Items'), 0);
      });
    });

    test('a connection failure leaves everything as it was', () async {
      final r = await _rig(testImapAccount);

      await expectLater(
        r.repo.mergeMailboxInto('acc-1', 'Sent', 'Sent Items'),
        throwsA(isA<StateError>()),
      );
      expect(await _folderDeletes(r.db), isEmpty);
    });
  });

  test('duplicate Sent prompt: the answer is stored per account', () async {
    final r = await _rig(testImapAccount);
    final seen = <DateTime?>[];
    final sub = r.repo.watchDuplicateSentPromptAfter('acc-1').listen(seen.add);
    addTearDown(sub.cancel);
    await pumpEventQueue();

    final at = DateTime.utc(2026, 12, 26);
    await r.repo.setDuplicateSentPromptAfter('acc-1', at);
    await pumpEventQueue();

    expect(seen, hasLength(2));
    expect(seen.first, isNull);
    expect(seen.last?.isAtSameMomentAs(at), isTrue);
  });

  test('duplicate Sent prompt: the answer counts for the counterpart account',
      () async {
    final r = await _rig(testImapAccount);
    // The JMAP account of the same login: asked once for both.
    await r.accounts.addAccount(
      const Account(
        id: 'jmap-1',
        displayName: 'Alice',
        email: 'alice@example.com',
        type: AccountType.jmap,
        jmapUrl: 'https://imap.example.com/.well-known/jmap',
      ),
      'pw',
    );
    // Another login on that server: asked on its own.
    await r.accounts.addAccount(
      const Account(
        id: 'jmap-2',
        displayName: 'Bob',
        email: 'bob@example.com',
        type: AccountType.jmap,
        jmapUrl: 'https://imap.example.com/.well-known/jmap',
      ),
      'pw',
    );
    expect(await r.repo.counterpartAccountIds('acc-1'), ['jmap-1']);

    final at = DateTime.utc(2026, 12, 26);
    await r.repo.setDuplicateSentPromptAfter('jmap-1', at);

    Future<DateTime?> after(String id) =>
        r.repo.watchDuplicateSentPromptAfter(id).first;
    expect((await after('acc-1'))?.isAtSameMomentAs(at), isTrue);
    expect((await after('jmap-1'))?.isAtSameMomentAs(at), isTrue);
    expect(await after('jmap-2'), isNull);
  });
}
