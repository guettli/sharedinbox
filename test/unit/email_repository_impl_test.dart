import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:enough_mail/enough_mail.dart' as imap;
// ignore: implementation_imports
import 'package:enough_mail/src/private/util/client_base.dart'
    show ConnectionInfo;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:sharedinbox/core/filter/filter_expression.dart';
import 'package:sharedinbox/core/filter/similar_filter.dart';
import 'package:sharedinbox/core/models/account.dart';
import 'package:sharedinbox/core/models/email.dart';
import 'package:sharedinbox/core/repositories/app_log_repository.dart';
import 'package:sharedinbox/core/repositories/email_repository.dart'
    show SendNowOutcome, deleteExpectedMailboxZoneKey;
import 'package:sharedinbox/core/services/app_logger.dart';
import 'package:sharedinbox/data/db/database.dart' hide Account, Email;
import 'package:sharedinbox/data/imap/imap_client_factory.dart'
    show connectRetryBudget;
import 'package:sharedinbox/data/imap/object_id.dart';
import 'package:sharedinbox/data/imap/object_id_fetch.dart';
import 'package:sharedinbox/data/imap/preview_fetch.dart';
import 'package:sharedinbox/data/jmap/jmap_client.dart';
import 'package:sharedinbox/data/repositories/account_repository_impl.dart';
import 'package:sharedinbox/data/repositories/app_log_repository_impl.dart';
import 'package:sharedinbox/data/repositories/email_repository_impl.dart';
import 'package:sharedinbox/data/repositories/email_state_writer.dart';
import 'package:sharedinbox/data/repositories/mailbox_state_writer.dart';
import 'package:sharedinbox/ui/utils/global_email_search.dart';

import 'account_repository_impl_test.dart' show MapSecureStorage;
import 'db_test_helper.dart';
import 'fake_imap.dart'
    show
        FakeImapClient,
        ScriptedSmtpClient,
        SelectingFakeImapClient,
        SnoozeSpyImapClient,
        StaleAnswerHook;
import 'recording_app_log_repository.dart';
// ── Helpers ───────────────────────────────────────────────────────────────────

const _account = Account(
  id: 'acc-1',
  displayName: 'Alice',
  email: 'alice@example.com',
  imapHost: 'imap.example.com',
  smtpHost: 'smtp.example.com',
);

const _jmapAccount = Account(
  id: 'jmap-1',
  displayName: 'Alice',
  email: 'alice@example.com',
  type: AccountType.jmap,
  jmapUrl: 'https://jmap.example.com/.well-known/jmap',
);

// A matching IMAP/JMAP pair pointing at the *same* server (same host + user),
// used to exercise cross-protocol snooze mirroring (see [AccountComparison]).
const _imapPair = Account(
  id: 'imap-p',
  displayName: 'Alice',
  email: 'alice@example.com',
  imapHost: 'mail.example.com',
  smtpHost: 'smtp.example.com',
);

const _jmapPair = Account(
  id: 'jmap-p',
  displayName: 'Alice',
  email: 'alice@example.com',
  type: AccountType.jmap,
  jmapUrl: 'https://mail.example.com/.well-known/jmap',
);

http.Client _mockJmapEmails({
  required List<Map<String, dynamic>> apiResponses,
  List<Map<String, dynamic>>? requests,
  // Runs before API call [callIndex] is answered, e.g. a local edit landing
  // while that response is in flight.
  Future<void> Function(int callIndex)? beforeResponse,
}) {
  var callIndex = 0;
  return MockClient((req) async {
    if (req.url.path.contains('well-known')) {
      return http.Response(
        jsonEncode({
          'apiUrl': 'https://jmap.example.com/api/',
          'accounts': {
            'acct1': {'name': 'alice@example.com', 'isPersonal': true},
          },
          'primaryAccounts': {
            'urn:ietf:params:jmap:core': 'acct1',
            'urn:ietf:params:jmap:mail': 'acct1',
          },
          'capabilities': {},
          'username': 'alice@example.com',
          'state': 'sess1',
        }),
        200,
      );
    }
    requests?.add(jsonDecode(req.body) as Map<String, dynamic>);
    final resp = apiResponses[callIndex % apiResponses.length];
    await beforeResponse?.call(callIndex);
    callIndex++;
    return http.Response(jsonEncode(resp), 200);
  });
}

/// An `Email/get` response reporting that `e1` carries a `snz:` keyword.
Map<String, dynamic> _snzKeywordsGet() => {
      'sessionState': 'sess1',
      'methodResponses': [
        [
          'Email/get',
          {
            'accountId': 'acct1',
            'list': [
              {
                'id': 'e1',
                'keywords': {
                  r'$seen': true,
                  'snz:20260510T150000.000': true,
                },
              },
            ],
          },
          '0',
        ],
      ],
    };

/// A successful `Email/set` response.
Map<String, dynamic> _emailSetOk() => {
      'sessionState': 'sess1',
      'methodResponses': [
        [
          'Email/set',
          {'accountId': 'acct1', 'updated': {}},
          '0',
        ],
      ],
    };

/// The patch a captured `Email/set` [request] sends for [jmapId].
Object? _emailSetUpdate(Map<String, dynamic> request, String jmapId) {
  final call = (request['methodCalls'] as List).first as List;
  final update = (call[1] as Map)['update'] as Map;
  return update[jmapId];
}

/// The request sequence a full sync makes, as separate API calls.
///
/// It used to be a single call per page: `Email/query` with `Email/get` chained
/// onto its result, which asked the server for a whole page of full message
/// bodies at once — the request shape that timed out in #967. The sweep now
/// captures the state with one id-less `Email/get`, then per page issues an
/// ids-only `Email/query` followed by batched `Email/get`s.
///
/// Each entry in [pages] is one `Email/query` page; with fewer than 50 emails
/// per page each is fetched in a single batch.
List<Map<String, dynamic>> _fullSyncResponses({
  required String state,
  required List<List<Map<String, dynamic>>> pages,
  int? total,
}) {
  // One Email/get response per page assumes the page fits in a single batch; a
  // larger page makes production issue a second Email/get, which would consume
  // the next page's Email/query response and fail somewhere unhelpful.
  for (final page in pages) {
    if (page.length > 50) {
      throw ArgumentError.value(
        page.length,
        'pages',
        'a page must fit one Email/get batch (50)',
      );
    }
  }
  final every = [for (final page in pages) ...page];
  return [
    for (var i = 0; i < pages.length; i++) ...[
      {
        'sessionState': 'sess1',
        'methodResponses': [
          [
            'Email/query',
            {
              'accountId': 'acct1',
              'ids': [for (final e in pages[i]) e['id']],
              'total': total ?? every.length,
            },
            '0',
          ],
          // The id-less Email/get that captures the state rides along with
          // the first page's query.
          if (i == 0)
            [
              'Email/get',
              {'accountId': 'acct1', 'state': state, 'list': <dynamic>[]},
              '1',
            ],
        ],
      },
      _emailGetOnly(state: state, list: pages[i]),
    ],
  ];
}

/// An `Email/changes` refusal. RFC 8620 §5.2 uses one error type both for a
/// `sinceState` the server can no longer resolve and for one it cannot step to
/// an intermediate state from, so the client cannot tell them apart from the
/// response alone — see the retry in `_jmapIncrementalEmailSync` (#967).
Map<String, dynamic> _cannotCalculateChanges() => {
      'sessionState': 'sess1',
      'methodResponses': [
        [
          'error',
          {'type': 'cannotCalculateChanges'},
          '0',
        ],
      ],
    };

Map<String, dynamic> _emailChangesResponse({
  required String oldState,
  required String newState,
  List<String> created = const [],
  List<String> updated = const [],
  List<String> destroyed = const [],
}) =>
    {
      'sessionState': 'sess1',
      'methodResponses': [
        [
          'Email/changes',
          {
            'accountId': 'acct1',
            'oldState': oldState,
            'newState': newState,
            'hasMoreChanges': false,
            'created': created,
            'updated': updated,
            'destroyed': destroyed,
          },
          '0',
        ],
      ],
    };

/// [notFound] must name every requested id missing from [list], as a real
/// server does (RFC 8620 §5.1) — the client deletes on the strength of it.
Map<String, dynamic> _emailGetOnly({
  required String state,
  required List<Map<String, dynamic>> list,
  List<String> notFound = const [],
}) =>
    {
      'sessionState': 'sess1',
      'methodResponses': [
        [
          'Email/get',
          {
            'accountId': 'acct1',
            'state': state,
            'list': list,
            'notFound': notFound,
          },
          '1',
        ],
      ],
    };

Map<String, dynamic> _jmapEmail({
  required String id,
  required String mailboxId,
  String subject = 'Hello',
  bool seen = false,
  String? threadId,
  List<Map<String, dynamic>>? replyTo,
  List<Map<String, dynamic>>? bcc,
  int? size,
}) =>
    {
      'id': id,
      if (size != null) 'size': size,
      'mailboxIds': {mailboxId: true},
      'subject': subject,
      'sentAt': '2024-01-01T10:00:00Z',
      'receivedAt': '2024-01-01T10:00:01Z',
      'from': [
        {'name': 'Sender', 'email': 'sender@example.com'},
      ],
      'to': [
        {'name': 'Alice', 'email': 'alice@example.com'},
      ],
      'cc': [],
      'replyTo': replyTo,
      'bcc': bcc,
      'keywords': seen ? {r'$seen': true} : <String, dynamic>{},
      'hasAttachment': false,
      'preview': 'Hello world',
      'threadId': threadId,
    };

Future<imap.ImapClient> _noImapConnect(Account a, String u, String p) =>
    Future.error(UnsupportedError('IMAP unavailable in unit tests'));

Future<imap.SmtpClient> _noSmtpConnect(Account a, String u, String p) =>
    Future.error(UnsupportedError('SMTP unavailable in unit tests'));

Future<Map<int, String>> _noObjectIds(
  imap.ImapClient c,
  imap.MessageSequence s,
  ObjectIdKind k,
) async =>
    const {};

Future<Map<int, Uint8List>> _noPreviewSnippets(
  imap.ImapClient c,
  imap.MessageSequence s,
  int maxBytes,
) async =>
    const {};

/// Serves each message's raw body — exactly what `BODY[TEXT]<0.n>` returns —
/// as the preview snippet, so the sync path is exercised the way it runs
/// against a real server (headers from the fetch, body from the snippet).
FetchPreviewSnippetsFn _snippetsFor(Map<int, _PreviewTestMessage> messages) =>
    (imap.ImapClient _, imap.MessageSequence sequence, int __) async => {
          for (final uid in sequence.toList())
            if (messages[uid] != null) uid: messages[uid]!.bodyBytes(),
        };

({AppDatabase db, AccountRepositoryImpl accounts, EmailRepositoryImpl emails})
    _makeRepos({
  http.Client? httpClient,
  Future<imap.ImapClient> Function(Account, String, String)? imapConnect,
  Future<imap.SmtpClient> Function(Account, String, String)? smtpConnect,
  FetchObjectIdsFn? fetchObjectIds,
  FetchPreviewSnippetsFn? fetchPreviewSnippets,
  Duration? sendOperationTimeout,
  Duration? connectOperationTimeout,
  AppLogger? appLogger,
}) {
  final db = openTestDatabase();
  final storage = MapSecureStorage();
  final accounts = AccountRepositoryImpl(db, storage);
  final emails = EmailRepositoryImpl(
    db,
    accounts,
    imapConnect: imapConnect ?? _noImapConnect,
    smtpConnect: smtpConnect ?? _noSmtpConnect,
    fetchObjectIds: fetchObjectIds ?? _noObjectIds,
    fetchPreviewSnippets: fetchPreviewSnippets ?? _noPreviewSnippets,
    httpClient: httpClient,
    sendOperationTimeout: sendOperationTimeout ?? const Duration(seconds: 50),
    // A short send bound in a test bounds the connect too, unless the test
    // sets its own.
    connectOperationTimeout: connectOperationTimeout ?? sendOperationTimeout,
    appLogger: appLogger,
  );
  return (db: db, accounts: accounts, emails: emails);
}

/// Minimal in-memory [AppLogRepository] used by the JMAP push tests to
/// observe the `push_status` sequence written by `watchJmapPush`. Only the
/// insert path is exercised — everything else is inherited as a no-op from
/// [NoOpAppLogRepository].
class _PushStatusRecorder extends RecordingAppLogRepository {
  List<AppLogEntry> get entries => rows;
}

/// A [imap.MimeMessage] whose plain-text decode throws — mimics a malformed
/// MIME message that makes enough_mail raise `RangeError (end)` (#579).
class _ThrowingMimeMessage extends imap.MimeMessage {
  @override
  String? decodeTextPlainPart() =>
      throw RangeError.range(44858, 0, 44856, 'end');
}

Future<List<String>> _changeTypes(AppDatabase db) async =>
    (await db.select(db.pendingChanges).get())
        .map((c) => c.changeType)
        .toList();

/// The queued changes not applied yet: an applied move or delete stays
/// `acked` until a later read confirms it (SYNC.md §6a).
Future<List<PendingChangeRow>> _unsettled(AppDatabase db) async => [
      for (final c in await db.select(db.pendingChanges).get())
        if (c.state != 'acked') c,
    ];

imap.Mailbox _fakeMailbox(String path) => imap.Mailbox(
      encodedName: path,
      encodedPath: path,
      pathSeparator: '/',
      flags: [],
    );

/// Fake IMAP client that serves a single message whose body cannot be decoded.
class _BadBodyImapClient extends FakeImapClient {
  @override
  Future<imap.Mailbox> selectMailboxByPath(
    String path, {
    bool enableCondStore = false,
    imap.QResyncParameters? qresync,
  }) async =>
      _fakeMailbox(path);

  @override
  Future<imap.FetchImapResult> uidFetchMessage(
    int messageUid,
    String fetchContentDefinition, {
    Duration? responseTimeout,
  }) async =>
      imap.FetchImapResult([_ThrowingMimeMessage()], null);
}

/// Fake IMAP client that serves a real message whose `text/html` part is
/// quoted-printable and ends with a dangling `=` — the shape that makes
/// enough_mail's stock decoder throw `RangeError (end)` but that the QP
/// recovery wrappers salvage (#588). No trailing CRLF after the final `=`.
class _QpDanglingBodyImapClient extends FakeImapClient {
  @override
  Future<imap.Mailbox> selectMailboxByPath(
    String path, {
    bool enableCondStore = false,
    imap.QResyncParameters? qresync,
  }) async =>
      _fakeMailbox(path);

  @override
  Future<imap.FetchImapResult> uidFetchMessage(
    int messageUid,
    String fetchContentDefinition, {
    Duration? responseTimeout,
  }) async {
    final msg = imap.MimeMessage.parseFromText(
      'From: sender@example.com\r\n'
      'Subject: Test\r\n'
      'Content-Type: text/html; charset="utf-8"\r\n'
      'Content-Transfer-Encoding: quoted-printable\r\n'
      '\r\n'
      '<p>f=C3=BCr Tills</p>=',
    );
    return imap.FetchImapResult([msg], null);
  }
}

/// Fake IMAP client whose move op always fails with a non-"gone" error, so the
/// pending change is retried and its failure recorded/logged (#579).
class _MoveFailsImapClient extends FakeImapClient {
  _MoveFailsImapClient([this.error = 'server said no']) : refused = false;

  /// Every `UID MOVE` is refused for good (`NO [CANNOT]`): the change fails
  /// at once instead of being retried.
  _MoveFailsImapClient.refusing()
      : error = 'NO [CANNOT] server said no',
        refused = true;

  /// The text of the exception every `UID MOVE` throws.
  final String error;
  final bool refused;

  @override
  Future<imap.Mailbox> selectMailboxByPath(
    String path, {
    bool enableCondStore = false,
    imap.QResyncParameters? qresync,
  }) async =>
      _fakeMailbox(path);

  /// The mail is there: a server without UIDPLUS is asked for the UID of a
  /// mail without a Message-ID before its MOVE (#1327).
  @override
  Future<imap.FetchImapResult> uidFetchMessages(
    imap.MessageSequence sequence,
    String? fetchContentDefinition, {
    int? changedSinceModSequence,
    Duration? responseTimeout,
  }) async =>
      imap.FetchImapResult(
        [
          for (final uid in sequence.toList())
            imap.MimeMessage()
              ..uid = uid
              ..flags = [],
        ],
        null,
      );

  @override
  Future<imap.GenericImapResult> uidMove(
    imap.MessageSequence sequence, {
    imap.Mailbox? targetMailbox,
    String? targetMailboxPath,
  }) async =>
      throw refused
          ? imap.ImapException(imap.ImapClient(), error)
          : Exception(error);
}

/// Fake IMAP client that records the Sent-copy APPEND so the send path can be
/// asserted without a network. Both [createMailbox] and [appendMessage] are
/// recorded rather than hitting the wire.
class _SentCaptureImapClient extends FakeImapClient {
  String? appendTargetPath;
  String? createdMailbox;

  @override
  Future<imap.Mailbox> createMailbox(String path) async {
    createdMailbox = path;
    return imap.Mailbox(
      encodedName: path,
      encodedPath: path,
      pathSeparator: '/',
      flags: [],
    );
  }

  @override
  Future<imap.GenericImapResult> appendMessage(
    imap.MimeMessage message, {
    List<String>? flags,
    imap.Mailbox? targetMailbox,
    String? targetMailboxPath,
    Duration? responseTimeout,
  }) async {
    appendTargetPath = targetMailboxPath;
    return imap.GenericImapResult();
  }
}

/// Fake IMAP client that returns a *different* message than the row expects for
/// a given UID — the shape produced by an optimistic snooze/unsnooze/move whose
/// destination UID happens to collide with an unrelated message (#616). The
/// message served for [correctUid] carries [correctMessageId]; every other UID
/// yields [wrongMessageId]. `uidSearchMessages` support is inherited from
/// [SnoozeSpyImapClient] via the `searchResults` map.
class _MismatchedBodyImapClient extends SnoozeSpyImapClient {
  _MismatchedBodyImapClient({
    required this.correctMessageId,
    required this.wrongMessageId,
    required this.correctUid,
    super.searchResults,
  });

  final String correctMessageId;
  final String wrongMessageId;
  final int correctUid;
  final List<int> fetchedUids = [];

  @override
  Future<imap.FetchImapResult> uidFetchMessage(
    int messageUid,
    String fetchContentDefinition, {
    Duration? responseTimeout,
  }) async {
    fetchedUids.add(messageUid);
    final match = messageUid == correctUid;
    final mid = match ? correctMessageId : wrongMessageId;
    final subject = match ? 'Automatic reply' : 'Paket';
    final body = match ? 'Rentenversicherung body' : 'GLS package body';
    final msg = imap.MimeMessage.parseFromText(
      'Message-ID: <$mid>\r\n'
      'From: sender@example.com\r\n'
      'Subject: $subject\r\n'
      'Content-Type: text/plain; charset="utf-8"\r\n'
      '\r\n'
      '$body',
    );
    return imap.FetchImapResult([msg], null);
  }
}

// ── Tests ─────────────────────────────────────────────────────────────────────

void main() {
  setUpAll(configureSqliteForTests);

  group('EmailRepositoryImpl', () {
    test('observeEmails emits empty list when no emails', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');
      final emails = await r.emails.observeEmails('acc-1', 'INBOX').first;
      expect(emails, isEmpty);
    });

    test('getEmail returns null for unknown id', () async {
      final r = _makeRepos();
      expect(await r.emails.getEmail('no-such-id'), isNull);
    });

    test(
      'sendNow reports transientFailed and keeps the row when SMTP is down',
      () async {
        // _noSmtpConnect errors, so the guarded flush inside sendNow sees a
        // (non-permanent) failure and must surface it as a transient outcome
        // while leaving the row queued for a later retry (#755).
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');
        final rowId = await r.emails.enqueueSend(
          _account.id,
          const EmailDraft(
            from: EmailAddress(name: 'Alice', email: 'alice@example.com'),
            to: [EmailAddress(email: 'bob@example.com')],
            cc: [],
            subject: 'Hi',
            body: 'body',
          ),
        );

        final result = await r.emails.sendNow(_account.id, outboxRowId: rowId);
        expect(result.outcome, SendNowOutcome.transientFailed);
        expect(
          await r.db.select(r.db.outbox).get(),
          hasLength(1),
          reason: 'a transient failure must leave the row queued',
        );
      },
    );

    test(
      'the sync cycle flush does not wait for a send hanging on dead SMTP '
      '(#1331)',
      () async {
        // A blackholed SMTP link: the connect never answers. The retry
        // drain (sendNow) holds the account's outbox; the sync cycle's
        // flushOutbox must return at once so new mail is still fetched.
        final connect = Completer<imap.SmtpClient>();
        final r = _makeRepos(smtpConnect: (a, u, p) => connect.future);
        await r.accounts.addAccount(_account, 'pw');
        await r.emails.enqueueSend(
          _account.id,
          const EmailDraft(
            from: EmailAddress(name: 'Alice', email: 'alice@example.com'),
            to: [EmailAddress(email: 'bob@example.com')],
            cc: [],
            subject: 'Hi',
            body: 'body',
          ),
        );

        final hanging = r.emails.sendNow(_account.id);
        // Let sendNow get to the SMTP connect.
        await Future<void>.delayed(const Duration(milliseconds: 50));

        final flushed = await r.emails
            .flushOutbox(_account.id, 'pw')
            .timeout(const Duration(seconds: 2));
        expect(flushed, 0);

        connect.completeError(const SocketException('connect timed out'));
        expect((await hanging).outcome, SendNowOutcome.queued);
      },
    );

    test(
      'IMAP Sent copy is appended to the resolved Sent folder, not a '
      'hard-coded "Sent"',
      () async {
        final sentImap = _SentCaptureImapClient();
        final r = _makeRepos(
          imapConnect: (a, u, p) async => sentImap,
          smtpConnect: (a, u, p) async => ScriptedSmtpClient(),
        );
        await r.accounts.addAccount(_account, 'pw');
        // This account's real Sent folder is "Sent Items" (role sent), as on
        // Exchange/Stalwart — not literally "Sent".
        await r.db.into(r.db.mailboxes).insert(
              MailboxesCompanion.insert(
                id: 'acc-1:Sent Items',
                accountId: 'acc-1',
                path: 'Sent Items',
                name: 'Sent Items',
                role: const Value('sent'),
              ),
            );

        final rowId = await r.emails.enqueueSend(
          _account.id,
          const EmailDraft(
            from: EmailAddress(name: 'Alice', email: 'alice@example.com'),
            to: [EmailAddress(email: 'bob@example.com')],
            cc: [],
            subject: 'Hello',
            body: 'body',
          ),
        );
        final result = await r.emails.sendNow(_account.id, outboxRowId: rowId);

        expect(result.outcome, SendNowOutcome.sent);
        expect(
          sentImap.appendTargetPath,
          'Sent Items',
          reason: 'the copy must land in the resolved Sent folder',
        );
        expect(
          sentImap.createdMailbox,
          isNull,
          reason: 'must not create a stray "Sent" when a Sent folder exists',
        );
      },
    );

    test(
      'IMAP Sent copy falls back to creating "Sent" when no Sent folder is '
      'known',
      () async {
        final sentImap = _SentCaptureImapClient();
        final r = _makeRepos(
          imapConnect: (a, u, p) async => sentImap,
          smtpConnect: (a, u, p) async => ScriptedSmtpClient(),
        );
        await r.accounts.addAccount(_account, 'pw');
        // No mailboxes synced → no role=sent folder is known.

        final rowId = await r.emails.enqueueSend(
          _account.id,
          const EmailDraft(
            from: EmailAddress(name: 'Alice', email: 'alice@example.com'),
            to: [EmailAddress(email: 'bob@example.com')],
            cc: [],
            subject: 'Hello',
            body: 'body',
          ),
        );
        await r.emails.sendNow(_account.id, outboxRowId: rowId);

        expect(sentImap.createdMailbox, 'Sent');
        expect(sentImap.appendTargetPath, 'Sent');
      },
    );

    test('observeEmails reflects inserted row', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:42',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 42,
              receivedAt: DateTime(2024),
            ),
          );

      final emails = await r.emails.observeEmails('acc-1', 'INBOX').first;
      expect(emails, hasLength(1));
      expect(emails.first.id, 'acc-1:42');
      expect(emails.first.uid, 42);
    });

    test('getEmail returns inserted row', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:7',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 7,
              receivedAt: DateTime(2024, 6, 15),
            ),
          );

      final email = await r.emails.getEmail('acc-1:7');
      expect(email, isNotNull);
      expect(email!.mailboxPath, 'INBOX');
    });

    test('clearMailboxForResync only clears the target folder', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      // Seed two folders, each with an email, thread and a per-folder sync
      // checkpoint. INBOX has a cached body and no queued change; Archive
      // has a queued change.
      for (final (mb, uid) in [('INBOX', 1), ('Archive', 2)]) {
        final id = 'acc-1:$uid';
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: id,
                accountId: 'acc-1',
                mailboxPath: mb,
                uid: uid,
                receivedAt: DateTime(2024),
              ),
            );
        await r.db.into(r.db.threads).insert(
              ThreadsCompanion.insert(
                id: 't-$uid',
                accountId: 'acc-1',
                mailboxPath: mb,
                latestDate: DateTime(2024),
                latestEmailId: id,
              ),
            );
        if (mb == 'Archive') {
          await r.db.into(r.db.pendingChanges).insert(
                PendingChangesCompanion.insert(
                  accountId: 'acc-1',
                  resourceType: 'Email',
                  resourceId: id,
                  changeType: 'flag_seen',
                  payload: '{"seen":true}',
                  createdAt: DateTime(2024),
                ),
              );
        }
        await r.db.into(r.db.syncStates).insert(
              SyncStatesCompanion.insert(
                accountId: 'acc-1',
                resourceType: 'IMAP:$mb',
                state: '{"uidValidity":5,"lastUid":$uid}',
                syncedAt: DateTime(2024),
              ),
            );
      }
      await r.db.into(r.db.emailBodies).insert(
            EmailBodiesCompanion.insert(
              emailId: 'acc-1:1',
              textBody: const Value('cached body'),
            ),
          );

      await r.emails.clearMailboxForResync('acc-1', 'INBOX');

      // Mark-and-sweep (phase 6a): the INBOX row stays although the user
      // has no change of it. Only the refetch's sweep may remove it, if the
      // server no longer lists it (clean-up rule). The checkpoint keeps its
      // UIDVALIDITY and asks for a full fetch.
      expect(
        await r.emails.observeEmails('acc-1', 'INBOX').first,
        hasLength(1),
      );
      final inboxState = await (r.db.select(r.db.syncStates)
            ..where((t) => t.resourceType.equals('IMAP:INBOX')))
          .getSingle();
      expect(
        jsonDecode(inboxState.state),
        {'uidValidity': 5, 'forceFull': true},
      );
      final inboxThread = await (r.db.select(r.db.threads)
            ..where((t) => t.id.equals('t-1')))
          .getSingleOrNull();
      expect(inboxThread, isNotNull);

      // …while Archive is untouched.
      expect(
        await r.emails.observeEmails('acc-1', 'Archive').first,
        hasLength(1),
      );
      final archiveState = await (r.db.select(r.db.syncStates)
            ..where((t) => t.resourceType.equals('IMAP:Archive')))
          .getSingle();
      expect(archiveState.state, '{"uidValidity":5,"lastUid":2}');
      expect(
        await (r.db.select(r.db.pendingChanges)
              ..where((t) => t.resourceId.equals('acc-1:2')))
            .get(),
        hasLength(1),
      );

      // The cached body survives so a re-sync never re-downloads it.
      final body = await (r.db.select(r.db.emailBodies)
            ..where((t) => t.emailId.equals('acc-1:1')))
          .getSingleOrNull();
      expect(body?.textBody, 'cached body');
    });

    test('observeEmails orders by receivedAt descending', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      for (final (uid, date) in [
        (1, DateTime(2024)),
        (3, DateTime(2024, 3)),
        (2, DateTime(2024, 2)),
      ]) {
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:$uid',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: uid,
                receivedAt: date,
              ),
            );
      }

      final emails = await r.emails.observeEmails('acc-1', 'INBOX').first;
      expect(emails.map((e) => e.uid).toList(), [3, 2, 1]);
    });

    test('same UID in different mailboxes yields independent emails', () async {
      // Regression test for the UID collision bug: IMAP UIDs are mailbox-scoped,
      // so UID 50 in INBOX and UID 50 in Archive must get distinct local IDs.
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      // New ID format: accountId:mailboxPath:uid
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:INBOX:50',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 50,
              receivedAt: DateTime(2024),
              srvMailboxPath: const Value('INBOX'),
              srvUid: const Value(50),
            ),
          );
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:Archive:50',
              accountId: 'acc-1',
              mailboxPath: 'Archive',
              uid: 50,
              receivedAt: DateTime(2024, 1, 2),
              srvMailboxPath: const Value('Archive'),
              srvUid: const Value(50),
            ),
          );

      final inboxEmail = await r.emails.getEmail('acc-1:INBOX:50');
      expect(inboxEmail, isNotNull);
      expect(inboxEmail!.mailboxPath, 'INBOX');

      final archiveEmail = await r.emails.getEmail('acc-1:Archive:50');
      expect(archiveEmail, isNotNull);
      expect(archiveEmail!.mailboxPath, 'Archive');

      final inboxEmails = await r.emails.observeEmails('acc-1', 'INBOX').first;
      expect(inboxEmails, hasLength(1));
      expect(inboxEmails.first.id, 'acc-1:INBOX:50');

      final archiveEmails =
          await r.emails.observeEmails('acc-1', 'Archive').first;
      expect(archiveEmails, hasLength(1));
      expect(archiveEmails.first.id, 'acc-1:Archive:50');
    });

    test('syncEmails propagates IMAP error', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');
      expect(
        () => r.emails.syncEmails('acc-1', 'INBOX'),
        throwsA(isA<UnsupportedError>()),
      );
    });

    test('getEmailBody propagates IMAP error when not cached', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              receivedAt: DateTime(2024),
            ),
          );
      expect(
        () => r.emails.getEmailBody('acc-1:1'),
        throwsA(isA<UnsupportedError>()),
      );
    });

    test('getEmailBody returns cached body without IMAP call', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              receivedAt: DateTime(2024),
            ),
          );
      await r.db.into(r.db.emailBodies).insert(
            EmailBodiesCompanion.insert(
              emailId: 'acc-1:1',
              textBody: const Value('Hello'),
              htmlBody: const Value('<p>Hello</p>'),
              // Populate the metadata fields so the cache hit logic
              // doesn't treat the row as a legacy entry and refetch.
              headersJson: const Value('[]'),
              mimeTreeJson: const Value('{"type":"text/plain"}'),
              cachedAt: Value(DateTime.now()),
            ),
          );

      final body = await r.emails.getEmailBody('acc-1:1');
      expect(body.textBody, 'Hello');
      expect(body.htmlBody, '<p>Hello</p>');
    });

    // #1241: a cached body past the 7-day TTL (or without its structure) is
    // re-fetched; when the server cannot be reached the user gets the cached
    // copy instead of an error.
    group('stale cached body when the server is unreachable (#1241)', () {
      Future<imap.ImapClient> unreachable(Account a, String u, String p) =>
          Future.error(const SocketException('Network is unreachable'));

      Future<_Repos> withCachedBody({
        required DateTime? cachedAt,
        bool withStructure = true,
        AppLogger? appLogger,
        Future<imap.ImapClient> Function(Account, String, String)? imapConnect,
      }) async {
        final r = _makeRepos(
          appLogger: appLogger,
          imapConnect: imapConnect ?? unreachable,
        );
        await r.accounts.addAccount(_account, 'pw');
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:1',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 1,
                receivedAt: DateTime(2024),
              ),
            );
        await r.db.into(r.db.emailBodies).insert(
              EmailBodiesCompanion.insert(
                emailId: 'acc-1:1',
                textBody: const Value('Old but readable'),
                htmlBody: const Value('<p>Old but readable</p>'),
                headersJson: Value(withStructure ? '[]' : null),
                mimeTreeJson:
                    Value(withStructure ? '{"type":"text/plain"}' : null),
                cachedAt: Value(cachedAt),
              ),
            );
        return r;
      }

      test('a 30-day-old cached body is returned and the fallback is logged',
          () async {
        final recorder = _PushStatusRecorder();
        final r = await withCachedBody(
          cachedAt: DateTime.now().subtract(const Duration(days: 30)),
          appLogger: AppLogger(recorder),
        );

        final body = await r.emails.getEmailBody('acc-1:1');

        expect(body.textBody, 'Old but readable');
        expect(body.htmlBody, '<p>Old but readable</p>');
        expect(body.loadError, isNull);
        final entry = recorder.entries
            .singleWhere((e) => e.event == 'email.body.stale_cache_served');
        expect(entry.level, AppLogLevel.warn);
        expect(entry.emailId, 'acc-1:1');
        final data = jsonDecode(entry.dataJson!) as Map<String, dynamic>;
        expect(data['cacheAgeSeconds'], greaterThan(29 * 24 * 3600));
        expect(data['missingStructure'], false);
      });

      test('the cached row is left as it was', () async {
        // Whole seconds: the database stores no finer.
        final cachedAt = DateTime(2026, 1, 2, 3, 4, 5);
        final r = await withCachedBody(cachedAt: cachedAt);

        await r.emails.getEmailBody('acc-1:1');

        final row = await (r.db.select(r.db.emailBodies)
              ..where((t) => t.emailId.equals('acc-1:1')))
            .getSingle();
        expect(row.cachedAt, cachedAt);
        expect(row.textBody, 'Old but readable');
      });

      test('a bug (an Error, not an Exception) is not hidden', () async {
        final r = await withCachedBody(
          cachedAt: DateTime.now().subtract(const Duration(days: 30)),
          imapConnect: _noImapConnect,
        );

        expect(
          () => r.emails.getEmailBody('acc-1:1'),
          throwsA(isA<UnsupportedError>()),
        );
      });

      test('a JMAP account gets its stale cached body too', () async {
        final r = _makeRepos(
          httpClient: MockClient(
            (req) async => throw const SocketException('unreachable'),
          ),
        );
        await r.accounts.addAccount(_jmapAccount, 'pw');
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'jmap-1:e1',
                accountId: 'jmap-1',
                mailboxPath: 'mbx1',
                uid: 0,
                receivedAt: DateTime(2024),
                srvJmapId: const Value('e1'),
              ),
            );
        await r.db.into(r.db.emailBodies).insert(
              EmailBodiesCompanion.insert(
                emailId: 'jmap-1:e1',
                textBody: const Value('Old JMAP body'),
                headersJson: const Value('[]'),
                mimeTreeJson: const Value('{"type":"text/plain"}'),
                cachedAt:
                    Value(DateTime.now().subtract(const Duration(days: 30))),
              ),
            );

        final body = await r.emails.getEmailBody('jmap-1:e1');

        expect(body.textBody, 'Old JMAP body');
      });

      test('a legacy row without structure or cachedAt is returned too',
          () async {
        final r = await withCachedBody(cachedAt: null, withStructure: false);

        final body = await r.emails.getEmailBody('acc-1:1');

        expect(body.textBody, 'Old but readable');
      });

      test('forceRefresh still reports the server error', () async {
        final r = await withCachedBody(
          cachedAt: DateTime.now().subtract(const Duration(days: 30)),
        );

        expect(
          () => r.emails.getEmailBody('acc-1:1', forceRefresh: true),
          throwsA(isA<SocketException>()),
        );
      });

      test('a prefetch still reports the server error', () async {
        final r = await withCachedBody(
          cachedAt: DateTime.now().subtract(const Duration(days: 30)),
        );

        expect(
          () => r.emails.getEmailBody('acc-1:1', prefetch: true),
          throwsA(isA<SocketException>()),
        );
      });
    });

    // ── "Did opening this mail need the Internet?" logging (#642) ─────────────
    group('getEmailBody logs how the body was loaded (#642)', () {
      AppLogEntry loadedEntry(_PushStatusRecorder recorder) =>
          recorder.entries.singleWhere((e) => e.event == 'email.body.loaded');

      test('a fresh cache hit logs internet: false, source: cache', () async {
        final recorder = _PushStatusRecorder();
        final r = _makeRepos(appLogger: AppLogger(recorder));
        await r.accounts.addAccount(_account, 'pw');
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:1',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 1,
                receivedAt: DateTime(2024),
              ),
            );
        await r.db.into(r.db.emailBodies).insert(
              EmailBodiesCompanion.insert(
                emailId: 'acc-1:1',
                textBody: const Value('Hello'),
                headersJson: const Value('[]'),
                mimeTreeJson: const Value('{"type":"text/plain"}'),
                cachedAt: Value(DateTime.now()),
              ),
            );

        await r.emails.getEmailBody('acc-1:1');

        final entry = loadedEntry(recorder);
        expect(entry.level, AppLogLevel.info);
        expect(entry.emailId, 'acc-1:1');
        final data = jsonDecode(entry.dataJson!) as Map<String, dynamic>;
        expect(data['internet'], false);
        expect(data['source'], 'cache');
        expect(data['trigger'], 'open');
      });

      test('a cache miss that fetches over IMAP logs internet: true', () async {
        final recorder = _PushStatusRecorder();
        final r = _makeRepos(
          appLogger: AppLogger(recorder),
          imapConnect: (Account _, String __, String ___) async =>
              _PreviewBodyImapClient(),
        );
        await r.accounts.addAccount(_account, 'pw');
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:INBOX:1',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 1,
                receivedAt: DateTime(2024),
                srvMailboxPath: const Value('INBOX'),
                srvUid: const Value(1),
              ),
            );

        await r.emails.getEmailBody('acc-1:INBOX:1');

        final entry = loadedEntry(recorder);
        expect(entry.level, AppLogLevel.info);
        expect(entry.emailId, 'acc-1:INBOX:1');
        expect(entry.accountId, 'acc-1');
        final data = jsonDecode(entry.dataJson!) as Map<String, dynamic>;
        expect(data['internet'], true);
        expect(data['source'], 'imap');
        expect(data['trigger'], 'open');
      });

      test('a background prefetch is tagged trigger: prefetch', () async {
        final recorder = _PushStatusRecorder();
        final r = _makeRepos(
          appLogger: AppLogger(recorder),
          imapConnect: (Account _, String __, String ___) async =>
              _PreviewBodyImapClient(),
        );
        await r.accounts.addAccount(_account, 'pw');
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:INBOX:1',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 1,
                receivedAt: DateTime(2024),
                srvMailboxPath: const Value('INBOX'),
                srvUid: const Value(1),
              ),
            );

        await r.emails.getEmailBody('acc-1:INBOX:1', prefetch: true);

        final data =
            jsonDecode(loadedEntry(recorder).dataJson!) as Map<String, dynamic>;
        expect(data['trigger'], 'prefetch');
        expect(data['internet'], true);
      });
    });

    // ── JMAP body parsing ────────────────────────────────────────────────────

    group('parseJmapBody type guarding', () {
      // JMAP's textBody/htmlBody fall back to the other representation for
      // single-part mail (RFC 8621 §4.1.4). The parser must key on the part's
      // MIME `type` so the cached columns match the IMAP path, which uses the
      // type-specific decodeTextPlainPart()/decodeTextHtmlPart() (#514).

      test('HTML-only mail leaves textBody null, keeps htmlBody', () {
        final r = _makeRepos();
        final (textBody, htmlBody, _) = r.emails.parseJmapBodyForTest({
          'textBody': [
            {'partId': '1', 'type': 'text/html'},
          ],
          'htmlBody': [
            {'partId': '1', 'type': 'text/html'},
          ],
          'bodyValues': {
            '1': {'value': '<html><body>Hi</body></html>'},
          },
        });
        expect(textBody, isNull);
        expect(htmlBody, '<html><body>Hi</body></html>');
      });

      test('plain-only mail leaves htmlBody null, keeps textBody', () {
        final r = _makeRepos();
        final (textBody, htmlBody, _) = r.emails.parseJmapBodyForTest({
          'textBody': [
            {'partId': '1', 'type': 'text/plain'},
          ],
          'htmlBody': [
            {'partId': '1', 'type': 'text/plain'},
          ],
          'bodyValues': {
            '1': {'value': 'Plain hello'},
          },
        });
        expect(textBody, 'Plain hello');
        expect(htmlBody, isNull);
      });

      test('multipart/alternative fills both from their matching parts', () {
        final r = _makeRepos();
        final (textBody, htmlBody, _) = r.emails.parseJmapBodyForTest({
          'textBody': [
            {'partId': '1', 'type': 'text/plain'},
          ],
          'htmlBody': [
            {'partId': '2', 'type': 'text/html'},
          ],
          'bodyValues': {
            '1': {'value': 'Plain hello'},
            '2': {'value': '<p>Hello</p>'},
          },
        });
        expect(textBody, 'Plain hello');
        expect(htmlBody, '<p>Hello</p>');
      });
    });

    // ── Threading tests ──────────────────────────────────────────────────────

    test('observeThreads returns aggregated thread rows from DB', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      final now = DateTime.now();
      await r.db.into(r.db.threads).insert(
            ThreadsCompanion.insert(
              id: 'tid1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              subject: const Value('Thread 1'),
              latestDate: now,
              messageCount: const Value(2),
              hasUnread: const Value(true),
              latestEmailId: 'acc-1:2',
              emailIdsJson: const Value('["acc-1:1", "acc-1:2"]'),
            ),
          );

      final threads = await r.emails.observeThreads('acc-1', 'INBOX').first;
      expect(threads, hasLength(1));
      expect(threads.first.threadId, 'tid1');
      expect(threads.first.subject, 'Thread 1');
      expect(threads.first.messageCount, 2);
      expect(threads.first.hasUnread, isTrue);
      expect(threads.first.emailIds, ['acc-1:1', 'acc-1:2']);
    });

    test('a rebuilt thread carries hasAttachment from its messages', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      // Two messages of one thread: uid 7 has an attachment and stays on the
      // server, uid 5 is gone. Reconciling deletes uid 5 and rebuilds the
      // thread row from what is left.
      for (final (uid, att) in [(5, false), (7, true)]) {
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:INBOX:$uid',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: uid,
                receivedAt: DateTime(2024, 1, uid),
                threadId: const Value('tid-att'),
                hasAttachment: Value(att),
                srvUid: Value(uid),
              ),
            );
      }
      await r.db.into(r.db.threads).insert(
            ThreadsCompanion.insert(
              id: 'tid-att',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              latestDate: DateTime(2024, 1, 7),
              latestEmailId: 'acc-1:INBOX:7',
            ),
          );

      await r.emails.reconcileDeletedImapForTest(
        'acc-1',
        'INBOX',
        const [7],
        serverMessageCount: 1,
      );

      final threads = await r.emails.observeThreads('acc-1', 'INBOX').first;
      expect(threads.single.messageCount, 1);
      expect(threads.single.hasAttachment, isTrue);
    });

    test('observeThreads returns starred threads before unstarred', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      // Insert four threads: two starred (one old, one very old) and two
      // unstarred (one newest, one middle). Starred must come first even
      // though an unstarred thread has the newest date.
      Future<void> insertThread(
        String id,
        DateTime date, {
        required bool flagged,
      }) {
        return r.db.into(r.db.threads).insert(
              ThreadsCompanion.insert(
                id: id,
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                latestDate: date,
                isFlagged: Value(flagged),
                latestEmailId: '$id-latest',
              ),
            );
      }

      await insertThread('unstarred-new', DateTime(2024, 6), flagged: false);
      await insertThread('starred-old', DateTime(2024, 2), flagged: true);
      await insertThread('unstarred-mid', DateTime(2024, 4), flagged: false);
      await insertThread('starred-mid', DateTime(2024, 3), flagged: true);

      final threads = await r.emails.observeThreads('acc-1', 'INBOX').first;
      expect(
        threads.map((t) => t.threadId).toList(),
        ['starred-mid', 'starred-old', 'unstarred-new', 'unstarred-mid'],
      );
    });

    test(
      'observeThreadAcrossFolders gathers thread copies from every folder',
      () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');

        // Same conversation, one copy in INBOX and one in Sent (#754).
        Future<void> insertEmail(
          String id,
          int uid,
          String mailbox,
          DateTime sentAt,
        ) {
          return r.db.into(r.db.emails).insert(
                EmailsCompanion.insert(
                  id: id,
                  accountId: 'acc-1',
                  mailboxPath: mailbox,
                  uid: uid,
                  receivedAt: sentAt,
                  sentAt: Value(sentAt),
                  threadId: const Value('tid1'),
                ),
              );
        }

        await insertEmail('acc-1:2', 2, 'Sent', DateTime(2024, 1, 2));
        await insertEmail('acc-1:1', 1, 'INBOX', DateTime(2024));
        // A different thread that must not leak in.
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:3',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 3,
                receivedAt: DateTime(2024, 1, 3),
                threadId: const Value('other'),
              ),
            );

        final emails =
            await r.emails.observeThreadAcrossFolders('acc-1', 'tid1').first;

        // Both folders, ordered oldest first.
        expect(emails.map((e) => e.id).toList(), ['acc-1:1', 'acc-1:2']);
        expect(emails.map((e) => e.mailboxPath).toList(), ['INBOX', 'Sent']);
      },
    );

    test(
      'observeAllInboxThreads returns starred threads before unstarred',
      () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');
        const account2 = Account(
          id: 'acc-2',
          displayName: 'Bob',
          email: 'bob@example.com',
          imapHost: 'imap.example.com',
          smtpHost: 'smtp.example.com',
        );
        await r.accounts.addAccount(account2, 'pw');

        for (final (accountId, path) in [
          ('acc-1', 'INBOX'),
          ('acc-2', 'INBOX'),
        ]) {
          await r.db.into(r.db.mailboxes).insert(
                MailboxesCompanion.insert(
                  id: '$accountId:$path',
                  accountId: accountId,
                  path: path,
                  name: path,
                  role: const Value('inbox'),
                ),
              );
        }

        Future<void> insertThread(
          String accountId,
          String id,
          DateTime date, {
          required bool flagged,
        }) {
          return r.db.into(r.db.threads).insert(
                ThreadsCompanion.insert(
                  id: id,
                  accountId: accountId,
                  mailboxPath: 'INBOX',
                  latestDate: date,
                  isFlagged: Value(flagged),
                  latestEmailId: '$id-latest',
                ),
              );
        }

        await insertThread('acc-1', 't-a', DateTime(2024, 6), flagged: false);
        await insertThread('acc-2', 't-b', DateTime(2024, 2), flagged: true);
        await insertThread('acc-1', 't-c', DateTime(2024, 5), flagged: true);
        await insertThread('acc-2', 't-d', DateTime(2024, 4), flagged: false);

        final threads = await r.emails.observeAllInboxThreads().first;
        expect(
          threads.map((t) => t.threadId).toList(),
          ['t-c', 't-b', 't-a', 't-d'],
        );
      },
    );

    test(
      'observeStarredThreads lists the starred threads of the other folders, '
      'once per conversation, without Trash, Junk, All Mail and Starred',
      () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');
        for (final (path, role) in [
          ('INBOX', 'inbox'),
          ('Work', null),
          ('[Gmail]/Trash', 'trash'),
          ('[Gmail]/Spam', 'junk'),
          ('[Gmail]/All Mail', 'all'),
          ('[Gmail]/Starred', 'flagged'),
        ]) {
          await r.db.into(r.db.mailboxes).insert(
                MailboxesCompanion.insert(
                  id: 'acc-1:$path',
                  accountId: 'acc-1',
                  path: path,
                  name: path,
                  role: Value(role),
                ),
              );
        }

        Future<void> insertThread(
          String path,
          String id,
          DateTime date, {
          bool flagged = true,
          String accountId = 'acc-1',
        }) {
          return r.db.into(r.db.threads).insert(
                ThreadsCompanion.insert(
                  id: id,
                  accountId: accountId,
                  mailboxPath: path,
                  latestDate: date,
                  isFlagged: Value(flagged),
                  latestEmailId: '$id-$path',
                ),
              );
        }

        await insertThread('INBOX', 't-inbox', DateTime(2024, 3));
        await insertThread('Work', 't-work', DateTime(2024, 5));
        // The same conversation under a second label: listed once.
        await insertThread('INBOX', 't-both', DateTime(2024, 4));
        await insertThread('Work', 't-both', DateTime(2024, 4));
        await insertThread(
          'INBOX',
          't-plain',
          DateTime(2024, 6),
          flagged: false,
        );
        await insertThread('[Gmail]/Trash', 't-trash', DateTime(2024, 7));
        await insertThread('[Gmail]/Spam', 't-spam', DateTime(2024, 7));
        await insertThread('[Gmail]/All Mail', 't-all', DateTime(2024, 7));
        await insertThread('[Gmail]/Starred', 't-old', DateTime(2024, 7));
        // A folder the account no longer lists.
        await insertThread('Gone', 't-gone', DateTime(2024, 7));

        final threads = await r.emails.observeStarredThreads('acc-1').first;
        expect(
          threads.map((t) => (t.threadId, t.mailboxPath)).toList(),
          [
            ('t-work', 'Work'),
            ('t-both', 'INBOX'),
            ('t-inbox', 'INBOX'),
          ],
        );

        final page =
            await r.emails.observeStarredThreads('acc-1', limit: 2).first;
        expect(
          page.map((t) => t.threadId).toList(),
          ['t-work', 't-both'],
          reason: 'the limit counts conversations, not folder rows',
        );
      },
    );

    group('sweepOrphanThreads (#523)', () {
      // Seeds one real email in `Done` plus [orphanCount] thread rows whose ids
      // are not backed by that email — the "18 threads, 1 email" shape from
      // #523. Follows the `seedInboxThread(r, ...)` pattern used below.
      Future<void> seedOrphans(
        ({
          AppDatabase db,
          AccountRepositoryImpl accounts,
          EmailRepositoryImpl emails
        }) r, {
        required int orphanCount,
      }) async {
        await r.accounts.addAccount(_account, 'pw');

        // One real email whose thread row is legitimately backed.
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:1',
                accountId: 'acc-1',
                mailboxPath: 'Done',
                uid: 1,
                receivedAt: DateTime(2024),
                threadId: const Value('tid-live'),
              ),
            );
        await r.db.into(r.db.threads).insert(
              ThreadsCompanion.insert(
                id: 'tid-live',
                accountId: 'acc-1',
                mailboxPath: 'Done',
                latestDate: DateTime(2024),
                latestEmailId: 'acc-1:1',
              ),
            );
        // Orphan thread rows backed by no email in the folder.
        for (var i = 0; i < orphanCount; i++) {
          await r.db.into(r.db.threads).insert(
                ThreadsCompanion.insert(
                  id: 'orphan-$i',
                  accountId: 'acc-1',
                  mailboxPath: 'Done',
                  latestDate: DateTime(2024),
                  latestEmailId: 'orphan-$i-latest',
                ),
              );
        }
      }

      test('removes orphan rows and keeps the backed thread', () async {
        final r = _makeRepos();
        await seedOrphans(r, orphanCount: 17);

        // Before: the folder view shows all 18 phantom+real rows.
        expect(
          await r.emails.observeThreads('acc-1', 'Done').first,
          hasLength(18),
        );

        final removed = await r.emails.sweepOrphanThreads('acc-1', 'Done');
        expect(removed, 17);

        final remaining = await r.emails.observeThreads('acc-1', 'Done').first;
        expect(remaining, hasLength(1));
        expect(remaining.single.threadId, 'tid-live');
      });

      test('is a no-op on a healthy folder', () async {
        final r = _makeRepos();
        await seedOrphans(r, orphanCount: 0);
        expect(await r.emails.sweepOrphanThreads('acc-1', 'Done'), 0);
        expect(
          await r.emails.observeThreads('acc-1', 'Done').first,
          hasLength(1),
        );
      });

      test('removes every thread when the folder has no emails', () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');
        for (var i = 0; i < 3; i++) {
          await r.db.into(r.db.threads).insert(
                ThreadsCompanion.insert(
                  id: 'ghost-$i',
                  accountId: 'acc-1',
                  mailboxPath: 'Done',
                  latestDate: DateTime(2024),
                  latestEmailId: 'ghost-$i-latest',
                ),
              );
        }
        expect(await r.emails.sweepOrphanThreads('acc-1', 'Done'), 3);
        expect(await r.emails.observeThreads('acc-1', 'Done').first, isEmpty);
      });

      test('does not touch another folder', () async {
        final r = _makeRepos();
        await seedOrphans(r, orphanCount: 2);
        await r.db.into(r.db.threads).insert(
              ThreadsCompanion.insert(
                id: 'orphan-0',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                latestDate: DateTime(2024),
                latestEmailId: 'inbox-latest',
              ),
            );
        await r.emails.sweepOrphanThreads('acc-1', 'Done');
        // The identically-named row in INBOX is untouched (per-folder scope).
        expect(
          await r.emails.observeThreads('acc-1', 'INBOX').first,
          hasLength(1),
        );
      });
    });

    group('observeAllInboxThreads counterpart de-duplication', () {
      // Inserts an inbox mailbox, a message and its inbox thread for [account].
      // The thread's latest message carries [messageId] so counterpart copies
      // of the same server message can be collapsed.
      Future<void> seedInboxThread(
        ({
          AppDatabase db,
          AccountRepositoryImpl accounts,
          EmailRepositoryImpl emails
        }) r, {
        required String accountId,
        required String threadId,
        required String emailId,
        required String? messageId,
        DateTime? date,
      }) async {
        date ??= DateTime(2024, 6);
        final existingInbox = await (r.db.select(r.db.mailboxes)
              ..where(
                (t) => t.accountId.equals(accountId) & t.role.equals('inbox'),
              ))
            .getSingleOrNull();
        if (existingInbox == null) {
          await r.db.into(r.db.mailboxes).insert(
                MailboxesCompanion.insert(
                  id: '$accountId:INBOX',
                  accountId: accountId,
                  path: 'INBOX',
                  name: 'INBOX',
                  role: const Value('inbox'),
                ),
              );
        }
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: emailId,
                accountId: accountId,
                mailboxPath: 'INBOX',
                uid: 0,
                receivedAt: date,
                messageId: Value(messageId),
              ),
            );
        await r.db.into(r.db.threads).insert(
              ThreadsCompanion.insert(
                id: threadId,
                accountId: accountId,
                mailboxPath: 'INBOX',
                latestDate: date,
                latestEmailId: emailId,
              ),
            );
      }

      test('collapses counterpart copies to the IMAP row', () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_imapPair, 'pw');
        await r.accounts.addAccount(_jmapPair, 'pw');

        // Same message, different Message-ID flavours (IMAP keeps the angle
        // brackets, JMAP drops them) — must still be recognised as one mail.
        await seedInboxThread(
          r,
          accountId: 'imap-p',
          threadId: 'imap-t',
          emailId: 'imap-p:5',
          messageId: '<abc@example.com>',
        );
        await seedInboxThread(
          r,
          accountId: 'jmap-p',
          threadId: 'jmap-t',
          emailId: 'jmap-p:e1',
          messageId: 'abc@example.com',
        );

        final threads = await r.emails.observeAllInboxThreads().first;
        expect(threads, hasLength(1));
        expect(threads.first.accountId, 'imap-p');
        expect(threads.first.threadId, 'imap-t');
      });

      test('keeps both copies for non-counterpart accounts', () async {
        final r = _makeRepos();
        // Same host but both IMAP → not a comparable pair; and a genuinely
        // different account. Either way, the shared Message-ID must not merge.
        await r.accounts.addAccount(_account, 'pw');
        const account2 = Account(
          id: 'acc-2',
          displayName: 'Bob',
          email: 'bob@example.com',
          imapHost: 'imap.example.com',
          smtpHost: 'smtp.example.com',
        );
        await r.accounts.addAccount(account2, 'pw');

        await seedInboxThread(
          r,
          accountId: 'acc-1',
          threadId: 'a-t',
          emailId: 'acc-1:1',
          messageId: 'shared@example.com',
        );
        await seedInboxThread(
          r,
          accountId: 'acc-2',
          threadId: 'b-t',
          emailId: 'acc-2:1',
          messageId: 'shared@example.com',
        );

        final threads = await r.emails.observeAllInboxThreads().first;
        expect(
          threads.map((t) => t.threadId).toSet(),
          {'a-t', 'b-t'},
        );
      });

      test('never merges counterpart threads without a Message-ID', () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_imapPair, 'pw');
        await r.accounts.addAccount(_jmapPair, 'pw');

        await seedInboxThread(
          r,
          accountId: 'imap-p',
          threadId: 'imap-t',
          emailId: 'imap-p:5',
          messageId: null,
        );
        await seedInboxThread(
          r,
          accountId: 'jmap-p',
          threadId: 'jmap-t',
          emailId: 'jmap-p:e1',
          messageId: null,
        );

        final threads = await r.emails.observeAllInboxThreads().first;
        expect(
          threads.map((t) => t.threadId).toSet(),
          {'imap-t', 'jmap-t'},
        );
      });
    });

    test('observeEmailsInThread returns all emails for a thread', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              threadId: const Value('tid1'),
              receivedAt: DateTime(2024),
            ),
          );
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:2',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 2,
              threadId: const Value('tid1'),
              receivedAt: DateTime(2024, 2),
            ),
          );

      final emails =
          await r.emails.observeEmailsInThread('acc-1', 'INBOX', 'tid1').first;
      expect(emails, hasLength(2));
      expect(emails.map((e) => e.id).toSet(), {'acc-1:1', 'acc-1:2'});
    });

    group('computeThreadIdForTest (IMAP reference-chain walking)', () {
      test('root-only: no References/In-Reply-To → own Message-ID', () {
        expect(
          EmailRepositoryImpl.computeThreadIdForTest(
            messageId: 'root@example.com',
            inReplyTo: null,
            references: null,
            subject: 'Original',
            date: DateTime.utc(2024, 3),
          ),
          'root@example.com',
        );
      });

      test('deep chain: References first entry (= oldest ancestor) wins', () {
        // JWZ: every reply carries the whole chain in References, oldest first.
        expect(
          EmailRepositoryImpl.computeThreadIdForTest(
            messageId: 'reply3@example.com',
            inReplyTo: 'reply2@example.com',
            references: 'root@example.com reply1@example.com '
                'reply2@example.com',
            subject: 'Re: Original',
            date: DateTime.utc(2024, 3, 3),
          ),
          'root@example.com',
        );
      });

      test('broken chain: no References → falls back to In-Reply-To', () {
        // Some clients drop References but keep In-Reply-To. The reply must
        // still land in the same thread as its immediate parent.
        expect(
          EmailRepositoryImpl.computeThreadIdForTest(
            messageId: 'reply@example.com',
            inReplyTo: 'root@example.com',
            references: null,
            subject: 'Re: Original',
            date: DateTime.utc(2024, 3, 2),
          ),
          'root@example.com',
        );
      });

      test('subject fallback: no headers → subj:yyyy-mm:<normalised subject>',
          () {
        expect(
          EmailRepositoryImpl.computeThreadIdForTest(
            messageId: null,
            inReplyTo: null,
            references: null,
            subject: 'Re: Fwd: Project Alpha',
            date: DateTime.utc(2024, 5, 15),
          ),
          'subj:2024-05:project alpha',
        );
      });

      test('subject fallback groups matching subjects within same month', () {
        final key1 = EmailRepositoryImpl.computeThreadIdForTest(
          messageId: null,
          inReplyTo: null,
          references: null,
          subject: 'Project Alpha',
          date: DateTime.utc(2024, 5, 2, 8),
        );
        final key2 = EmailRepositoryImpl.computeThreadIdForTest(
          messageId: null,
          inReplyTo: null,
          references: null,
          subject: 'Re: Project Alpha',
          date: DateTime.utc(2024, 5, 30, 23, 59),
        );
        expect(key1, isNotNull);
        expect(key1, key2);
      });

      test('subject fallback splits threads across month boundaries', () {
        final key1 = EmailRepositoryImpl.computeThreadIdForTest(
          messageId: null,
          inReplyTo: null,
          references: null,
          subject: 'Project Alpha',
          date: DateTime.utc(2024, 5, 31),
        );
        final key2 = EmailRepositoryImpl.computeThreadIdForTest(
          messageId: null,
          inReplyTo: null,
          references: null,
          subject: 'Project Alpha',
          date: DateTime.utc(2024, 6),
        );
        expect(key1, isNot(key2));
      });

      test('everything missing: returns null so caller uses emailId', () {
        // Subject omitted (defaults to null) — the true "no signal" case.
        expect(
          EmailRepositoryImpl.computeThreadIdForTest(
            messageId: null,
            inReplyTo: null,
            references: null,
            date: DateTime.utc(2024),
          ),
          isNull,
        );
        // Empty subject after normalisation also yields null.
        expect(
          EmailRepositoryImpl.computeThreadIdForTest(
            messageId: null,
            inReplyTo: null,
            references: null,
            subject: '',
            date: DateTime.utc(2024),
          ),
          isNull,
        );
      });
    });

    // ── Search tests ─────────────────────────────────────────────────────────

    test('searchEmailsGlobal filters by query across accounts', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');
      await r.accounts.addAccount(
        _account.copyWith(id: 'acc-2', email: 'bob@example.com'),
        'pw',
      );

      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              subject: const Value('Pizza night'),
              receivedAt: DateTime(2024),
            ),
          );
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-2:1',
              accountId: 'acc-2',
              mailboxPath: 'INBOX',
              uid: 1,
              subject: const Value('Burger lunch'),
              receivedAt: DateTime(2024),
            ),
          );

      // Global search
      final results1 = await r.emails.searchEmailsGlobal(null, 'pizza');
      expect(results1, hasLength(1));
      expect(results1.first.subject, 'Pizza night');

      // Account-specific search
      final results2 = await r.emails.searchEmailsGlobal('acc-2', 'burger');
      expect(results2, hasLength(1));
      expect(results2.first.subject, 'Burger lunch');

      final results3 = await r.emails.searchEmailsGlobal('acc-1', 'burger');
      expect(results3, isEmpty);
    });

    test('searchEmailsGlobal matches word prefix but not suffix', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              subject: const Value('foobar baz'),
              receivedAt: DateTime(2024),
            ),
          );
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:2',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 2,
              subject: const Value('blafoo baz'),
              receivedAt: DateTime(2024),
            ),
          );

      // 'foo' is a prefix of 'foobar' — should match; 'blafoo' is not a
      // prefix match so only one result expected.
      final results = await r.emails.searchEmailsGlobal(null, 'foo');
      expect(results, hasLength(1));
      expect(results.first.subject, 'foobar baz');
    });

    test('searchEmailsGlobal treats a punctuated query as an adjacent phrase',
        () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      // The domain 'foo.com' appears as adjacent tokens in this mail only.
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              subject: const Value('Welcome to foo.com'),
              receivedAt: DateTime(2024),
            ),
          );
      // 'foo' and 'com' both occur here, but far apart — the old prefix query
      // ('foo* com*') wrongly matched this; the phrase query must not (#806).
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:2',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 2,
              subject: const Value('foo news about a random com thing'),
              receivedAt: DateTime(2024),
            ),
          );

      // 'foo.com' only matches the mail where the tokens are adjacent.
      final domain = await r.emails.searchEmailsGlobal(null, 'foo.com');
      expect(domain.map((e) => e.id), ['acc-1:1']);

      // 'foo com' keeps the implicit-AND behaviour and matches both mails.
      final words = await r.emails.searchEmailsGlobal(null, 'foo com');
      expect(words.map((e) => e.id), containsAll(['acc-1:1', 'acc-1:2']));
      expect(words, hasLength(2));
    });

    test('searchEmailsGlobal finds words with non-ASCII letters', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      final subjects = [
        'Grüße von Jürgen Müller',
        'Привет из Москвы',
        'Write to info@bäcker.de',
      ];
      for (final (i, subject) in subjects.indexed) {
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:$i',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: i,
                subject: Value(subject),
                receivedAt: DateTime(2024),
              ),
            );
      }

      // An ASCII-only word split used to turn 'Müller' into the phrase
      // "M ller" and 'Привет' into an empty query.
      for (final (query, id) in [
        ('Müller', 'acc-1:0'),
        ('grüße', 'acc-1:0'),
        ('Jürgen Mül', 'acc-1:0'),
        ('Привет', 'acc-1:1'),
        ('москв', 'acc-1:1'),
        ('Mu\u0308ller', 'acc-1:0'), // decomposed ü, as some keyboards send
        ('bäcker.de', 'acc-1:2'),
      ]) {
        final results = await r.emails.searchEmailsGlobal(null, query);
        expect(results.map((e) => e.id), [id], reason: query);
      }
    });

    test('searchEmailsGlobal treats AND, OR and NOT as words', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              subject: const Value('NOT urgent: lunch OR dinner'),
              receivedAt: DateTime(2024),
            ),
          );

      // Unquoted, FTS5 read these as operators and threw a syntax error.
      for (final query in ['NOT urgent', 'lunch OR', 'AND']) {
        final results = await r.emails.searchEmailsGlobal(null, query);
        expect(
          results.map((e) => e.id),
          query == 'AND' ? isEmpty : ['acc-1:1'],
          reason: query,
        );
      }
    });

    test('searchEmailsGlobal matches a single word only in the body', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      // Subject/preview do NOT contain the term — only the cached body does.
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              subject: const Value('Trip planning'),
              receivedAt: DateTime(2024),
            ),
          );
      await r.db.into(r.db.emailBodies).insert(
            EmailBodiesCompanion.insert(
              emailId: 'acc-1:1',
              textBody: const Value('Please book the flamingo sanctuary tour'),
            ),
          );

      final results = await r.emails.searchEmailsGlobal(null, 'flamingo');
      expect(results, hasLength(1));
      expect(results.first.id, 'acc-1:1');
    });

    test('searchEmailsGlobal keeps AND-across-words semantics in the body',
        () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:2',
              accountId: 'acc-1',
              mailboxPath: 'Archive',
              uid: 2,
              subject: const Value('Weekend outing'),
              receivedAt: DateTime(2023),
            ),
          );
      await r.db.into(r.db.emailBodies).insert(
            EmailBodiesCompanion.insert(
              emailId: 'acc-1:2',
              textBody: const Value('Reserve the pelican lagoon cruise'),
            ),
          );

      // Both words present in the body — implicit AND matches.
      final both = await r.emails.searchEmailsGlobal(null, 'pelican cruise');
      expect(both, hasLength(1));

      // One word missing from the body — AND semantics reject the row.
      final partial = await r.emails.searchEmailsGlobal(null, 'pelican walrus');
      expect(partial, isEmpty);
    });

    test('searchEmailsGlobal returns nothing when the body does not match',
        () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:3',
              accountId: 'acc-1',
              mailboxPath: 'Sent',
              uid: 3,
              subject: const Value('Invoice due'),
              receivedAt: DateTime(2022),
            ),
          );
      await r.db.into(r.db.emailBodies).insert(
            EmailBodiesCompanion.insert(
              emailId: 'acc-1:3',
              textBody: const Value('Payment received for order eighty'),
            ),
          );

      final results = await r.emails.searchEmailsGlobal(null, 'kangaroo');
      expect(results, isEmpty);
    });

    test('searchEmailsGlobal picks up body inserts via the FTS trigger',
        () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:4',
              accountId: 'acc-1',
              mailboxPath: 'Drafts',
              uid: 4,
              subject: const Value('Standup notes'),
              receivedAt: DateTime(2021),
            ),
          );

      // No body yet — nothing to match.
      expect(
        await r.emails.searchEmailsGlobal(null, 'dolphin'),
        isEmpty,
      );

      // Inserting the body after the email must keep the FTS index in sync
      // via the email_body_fts_ai trigger.
      await r.db.into(r.db.emailBodies).insert(
            EmailBodiesCompanion.insert(
              emailId: 'acc-1:4',
              textBody: const Value('The dolphin workshop starts at noon'),
            ),
          );

      final results = await r.emails.searchEmailsGlobal(null, 'dolphin');
      expect(results, hasLength(1));
      expect(results.first.id, 'acc-1:4');
    });

    test('searchEmails filters by mailboxPath using local FTS5', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      // Insert matching email in INBOX.
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              subject: const Value('Meeting agenda'),
              receivedAt: DateTime(2024),
            ),
          );
      // Insert matching email in a different mailbox — must not appear.
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:2',
              accountId: 'acc-1',
              mailboxPath: 'Sent',
              uid: 2,
              subject: const Value('Meeting follow-up'),
              receivedAt: DateTime(2024),
            ),
          );

      final results = await r.emails.searchEmails('acc-1', 'INBOX', 'meeting');
      expect(results, hasLength(1));
      expect(results.first.subject, 'Meeting agenda');
      expect(results.first.mailboxPath, 'INBOX');
    });

    test('searchEmailsGlobal includes emails matched by note text', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      // Email whose subject does NOT match — but its note does.
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              messageId: const Value('<msg1@example.com>'),
              subject: const Value('Weekly report'),
              receivedAt: DateTime(2024),
            ),
          );
      // Add a note referencing the email's messageId.
      await r.db.into(r.db.emailNotes).insert(
            EmailNotesCompanion.insert(
              id: 'note-1',
              accountId: 'acc-1',
              messageId: '<msg1@example.com>',
              noteText: 'Urgent follow-up needed',
              serverId: '42',
              createdAt: DateTime(2024),
            ),
          );

      final results = await r.emails.searchEmailsGlobal(null, 'urgent');
      expect(results, hasLength(1));
      expect(results.first.subject, 'Weekly report');
    });

    test('searchEmails includes emails matched by note text in mailbox',
        () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              messageId: const Value('<msg1@example.com>'),
              subject: const Value('Project update'),
              receivedAt: DateTime(2024),
            ),
          );
      // Email in a different mailbox — its note must not appear in INBOX search.
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:2',
              accountId: 'acc-1',
              mailboxPath: 'Sent',
              uid: 2,
              messageId: const Value('<msg2@example.com>'),
              subject: const Value('Other email'),
              receivedAt: DateTime(2024),
            ),
          );
      await r.db.into(r.db.emailNotes).insert(
            EmailNotesCompanion.insert(
              id: 'note-1',
              accountId: 'acc-1',
              messageId: '<msg1@example.com>',
              noteText: 'remember to call client',
              serverId: '42',
              createdAt: DateTime(2024),
            ),
          );
      await r.db.into(r.db.emailNotes).insert(
            EmailNotesCompanion.insert(
              id: 'note-2',
              accountId: 'acc-1',
              messageId: '<msg2@example.com>',
              noteText: 'remember to call client',
              serverId: '43',
              createdAt: DateTime(2024),
            ),
          );

      final results = await r.emails.searchEmails('acc-1', 'INBOX', 'client');
      expect(results, hasLength(1));
      expect(results.first.subject, 'Project update');
      expect(results.first.mailboxPath, 'INBOX');
    });

    test('searchEmailsGlobal note search uses FTS prefix semantics', () async {
      // Notes search runs against the email_notes_fts virtual table and uses
      // the same _toFtsQuery prefix builder as subject search: a query of
      // 'foll' must match a note containing 'follow-up' (prefix), but a query
      // of 'low' must NOT match (FTS5 indexes whole tokens, not substrings).
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              messageId: const Value('<msg1@example.com>'),
              subject: const Value('Weekly report'),
              receivedAt: DateTime(2024),
            ),
          );
      await r.db.into(r.db.emailNotes).insert(
            EmailNotesCompanion.insert(
              id: 'note-1',
              accountId: 'acc-1',
              messageId: '<msg1@example.com>',
              noteText: 'urgent follow-up needed',
              serverId: '42',
              createdAt: DateTime(2024),
            ),
          );

      final prefix = await r.emails.searchEmailsGlobal(null, 'foll');
      expect(prefix, hasLength(1));
      expect(prefix.first.subject, 'Weekly report');

      // 'low' is not a prefix of any token in the note ('urgent',
      // 'follow', 'up', 'needed'), so FTS5 must not return a match.
      final substring = await r.emails.searchEmailsGlobal(null, 'low');
      expect(substring, isEmpty);
    });

    test('searchEmailsGlobal note search picks up note inserts via FTS trigger',
        () async {
      // Inserting a note after the email already exists must keep the FTS
      // index in sync via the email_notes_fts_ai trigger.
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              messageId: const Value('<msg1@example.com>'),
              subject: const Value('Project update'),
              receivedAt: DateTime(2024),
            ),
          );

      // Sanity: before the note is inserted, the search returns nothing.
      expect(
        await r.emails.searchEmailsGlobal(null, 'unicorn'),
        isEmpty,
      );

      await r.db.into(r.db.emailNotes).insert(
            EmailNotesCompanion.insert(
              id: 'note-1',
              accountId: 'acc-1',
              messageId: '<msg1@example.com>',
              noteText: 'unicorn migration plan',
              serverId: '42',
              createdAt: DateTime(2024),
            ),
          );

      final results = await r.emails.searchEmailsGlobal(null, 'unicorn');
      expect(results, hasLength(1));
      expect(results.first.subject, 'Project update');
    });

    test('searchEmailsGlobal returns results sorted by receivedAt descending',
        () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              subject: const Value('Older report'),
              receivedAt: DateTime(2024),
            ),
          );
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:2',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 2,
              subject: const Value('Newer report'),
              receivedAt: DateTime(2024, 6),
            ),
          );

      final results = await r.emails.searchEmailsGlobal(null, 'report');
      expect(results, hasLength(2));
      expect(results[0].subject, 'Newer report');
      expect(results[1].subject, 'Older report');
    });

    test('searchEmailsGlobal returns starred results before unstarred',
        () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      // Older starred email must appear above a newer unstarred one.
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              subject: const Value('Older starred report'),
              receivedAt: DateTime(2024),
              isFlagged: const Value(true),
            ),
          );
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:2',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 2,
              subject: const Value('Newer plain report'),
              receivedAt: DateTime(2024, 6),
            ),
          );

      final results = await r.emails.searchEmailsGlobal(null, 'report');
      expect(results, hasLength(2));
      expect(results[0].subject, 'Older starred report');
      expect(results[1].subject, 'Newer plain report');
    });

    test('searchEmails returns results sorted by receivedAt descending',
        () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              subject: const Value('Older meeting'),
              receivedAt: DateTime(2024),
            ),
          );
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:2',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 2,
              subject: const Value('Newer meeting'),
              receivedAt: DateTime(2024, 6),
            ),
          );

      final results = await r.emails.searchEmails('acc-1', 'INBOX', 'meeting');
      expect(results, hasLength(2));
      expect(results[0].subject, 'Newer meeting');
      expect(results[1].subject, 'Older meeting');
    });

    test(
      'searchEmailsStructured returns results sorted by receivedAt descending',
      () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');

        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:1',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 1,
                subject: const Value('Older invoice'),
                receivedAt: DateTime(2024),
              ),
            );
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:2',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 2,
                subject: const Value('Newer invoice'),
                receivedAt: DateTime(2024, 6),
              ),
            );

        final filter = FilterGroup(
          operator: FilterOperator.and_,
          children: [
            FilterLeaf(
              field: FilterField.subject,
              comparison: FilterComparison.contains,
              value: 'invoice',
            ),
          ],
        );
        final results = await r.emails.searchEmailsStructured(null, filter);
        expect(results, hasLength(2));
        expect(results[0].subject, 'Newer invoice');
        expect(results[1].subject, 'Older invoice');
      },
    );

    test(
      'searchEmailsStructured compares the stored size; unknown never matches',
      () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');
        // small, big, and a row cached before sizes were stored (NULL).
        for (final (uid, size) in [(1, 500), (2, 2000000), (3, null)]) {
          await r.db.into(r.db.emails).insert(
                EmailsCompanion.insert(
                  id: 'acc-1:$uid',
                  accountId: 'acc-1',
                  mailboxPath: 'INBOX',
                  uid: uid,
                  receivedAt: DateTime(2024, 1, uid),
                  sizeBytes: Value(size),
                ),
              );
        }
        Future<List<String>> ids(
          FilterComparison comparison,
          String value, {
          FilterField field = FilterField.size,
        }) async =>
            (await r.emails.searchEmailsStructured(
              'acc-1',
              FilterGroup.single(field, comparison, value),
            ))
                .map((e) => e.id)
                .toList();

        expect(await ids(FilterComparison.over, '1000000'), ['acc-1:2']);
        expect(await ids(FilterComparison.over, '1MB'), ['acc-1:2']);
        expect(await ids(FilterComparison.under, '1 K'), ['acc-1:1']);
        // Garbage used to match every mail.
        expect(await ids(FilterComparison.over, 'Alice'), isEmpty);
        expect(await ids(FilterComparison.under, ''), isEmpty);
        // over/under on a text field (no editor offers it) matches nothing.
        expect(
          await ids(
            FilterComparison.over,
            'x',
            field: FilterField.subject,
          ),
          isEmpty,
        );
        expect(
          await ids(FilterComparison.under, 'x', field: FilterField.from_),
          isEmpty,
        );
      },
    );

    test(
      'searchEmailsStructured returns starred results before unstarred',
      () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');

        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:1',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 1,
                subject: const Value('Older starred invoice'),
                receivedAt: DateTime(2024),
                isFlagged: const Value(true),
              ),
            );
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:2',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 2,
                subject: const Value('Newer plain invoice'),
                receivedAt: DateTime(2024, 6),
              ),
            );

        final filter = FilterGroup(
          operator: FilterOperator.and_,
          children: [
            FilterLeaf(
              field: FilterField.subject,
              comparison: FilterComparison.contains,
              value: 'invoice',
            ),
          ],
        );
        final results = await r.emails.searchEmailsStructured(null, filter);
        expect(results, hasLength(2));
        expect(results[0].subject, 'Older starred invoice');
        expect(results[1].subject, 'Newer plain invoice');
      },
    );

    test(
      'searchEmailsStructured with header filter matches cached headers',
      () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');

        // Two emails; only the first has a matching List-Id header cached in
        // email_bodies.headers_json. The third has no body row at all, so it
        // must be excluded (documented limitation).
        for (final id in ['acc-1:1', 'acc-1:2', 'acc-1:3']) {
          await r.db.into(r.db.emails).insert(
                EmailsCompanion.insert(
                  id: id,
                  accountId: 'acc-1',
                  mailboxPath: 'INBOX',
                  uid: int.parse(id.split(':').last),
                  receivedAt: DateTime(2026, 1, int.parse(id.split(':').last)),
                ),
              );
        }
        await r.db.into(r.db.emailBodies).insert(
              EmailBodiesCompanion.insert(
                emailId: 'acc-1:1',
                headersJson: const Value(
                  '[{"name":"List-Id","value":"<news.example.com>"},'
                  '{"name":"From","value":"news@example.com"}]',
                ),
              ),
            );
        await r.db.into(r.db.emailBodies).insert(
              EmailBodiesCompanion.insert(
                emailId: 'acc-1:2',
                headersJson: const Value(
                  '[{"name":"List-Id","value":"<other.example.com>"}]',
                ),
              ),
            );

        final filter = FilterGroup(
          operator: FilterOperator.and_,
          children: [
            FilterLeaf(
              field: FilterField.header,
              comparison: FilterComparison.is_,
              value: '<news.example.com>',
              headerName: 'List-Id',
            ),
          ],
        );
        final results = await r.emails.searchEmailsStructured('acc-1', filter);
        expect(results.map((e) => e.id), ['acc-1:1']);

        final containsFilter = FilterGroup(
          operator: FilterOperator.and_,
          children: [
            FilterLeaf(
              field: FilterField.header,
              comparison: FilterComparison.contains,
              value: 'example.com',
              headerName: 'List-Id',
            ),
          ],
        );
        final containsResults = await r.emails.searchEmailsStructured(
          'acc-1',
          containsFilter,
        );
        expect(
          containsResults.map((e) => e.id),
          unorderedEquals(['acc-1:1', 'acc-1:2']),
        );
      },
    );

    test(
      'searchEmailsStructured with folder filter matches by mailbox path',
      () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');

        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:inbox',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 1,
                subject: const Value('Hello inbox'),
                receivedAt: DateTime(2026),
              ),
            );
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:archive',
                accountId: 'acc-1',
                mailboxPath: 'Archive',
                uid: 2,
                subject: const Value('Hello archive'),
                receivedAt: DateTime(2026, 2),
              ),
            );

        final inboxFilter = FilterGroup(
          operator: FilterOperator.and_,
          children: [
            FilterLeaf(
              field: FilterField.folder,
              comparison: FilterComparison.is_,
              value: 'INBOX',
            ),
          ],
        );
        final inboxResults =
            await r.emails.searchEmailsStructured('acc-1', inboxFilter);
        expect(inboxResults.map((e) => e.id), ['acc-1:inbox']);

        final archiveFilter = FilterGroup(
          operator: FilterOperator.and_,
          children: [
            FilterLeaf(
              field: FilterField.folder,
              comparison: FilterComparison.is_,
              value: 'archive',
            ),
          ],
        );
        final archiveResults =
            await r.emails.searchEmailsStructured('acc-1', archiveFilter);
        expect(archiveResults.map((e) => e.id), ['acc-1:archive']);
      },
    );

    test(
      'searchEmailsStructured folder filter matches a non-ASCII path exactly',
      () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');
        for (final (uid, path) in [
          (1, 'Geschäft/Übersicht'),
          // A `_` in the filter value must not act as a LIKE wildcard.
          (2, 'Geschäft/Xbersicht'),
          (3, 'a_b'),
          (4, 'axb'),
        ]) {
          await r.db.into(r.db.emails).insert(
                EmailsCompanion.insert(
                  id: 'acc-1:$uid',
                  accountId: 'acc-1',
                  mailboxPath: path,
                  uid: uid,
                  subject: const Value('Hello'),
                  receivedAt: DateTime(2026),
                ),
              );
        }
        Future<List<String>> idsIn(String path) async => [
              for (final e in await r.emails.searchEmailsStructured(
                'acc-1',
                FilterGroup.single(
                  FilterField.folder,
                  FilterComparison.is_,
                  path,
                ),
              ))
                e.id,
            ];

        expect(await idsIn('Geschäft/Übersicht'), ['acc-1:1']);
        expect(await idsIn('a_b'), ['acc-1:3']);
      },
    );

    test(
      'searchEmailsStructured with similarFilterFor finds near-duplicate spam',
      () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');

        const spammerFrom = '[{"name":"Spam","email":"spam@bad.com"}]';
        const otherFrom = '[{"name":"Bob","email":"bob@example.com"}]';

        // Three messages from spam@bad.com with the same subject "core",
        // differing only by Re:/Fwd:/ticket noise, plus one decoy from Bob.
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:1',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 1,
                subject: const Value('You won a prize!'),
                receivedAt: DateTime(2026),
                fromJson: const Value(spammerFrom),
              ),
            );
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:2',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 2,
                subject: const Value('Re: You won a prize!'),
                receivedAt: DateTime(2026, 2),
                fromJson: const Value(spammerFrom),
              ),
            );
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:3',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 3,
                subject: const Value('Fwd: [TKT-9] You won a prize!'),
                receivedAt: DateTime(2026, 3),
                fromJson: const Value(spammerFrom),
              ),
            );
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:4',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 4,
                subject: const Value('You won a prize!'),
                receivedAt: DateTime(2026, 4),
                fromJson: const Value(otherFrom),
              ),
            );

        final seed = Email(
          id: 'seed',
          accountId: 'acc-1',
          mailboxPath: 'INBOX',
          uid: 99,
          subject: 'Re: You won a prize!',
          receivedAt: DateTime(2026),
          from: const [EmailAddress(email: 'spam@bad.com')],
          to: const [],
          cc: const [],
          isSeen: false,
          isFlagged: false,
          hasAttachment: false,
        );
        final filter = similarFilterFor(seed);
        final results = await r.emails.searchEmailsStructured('acc-1', filter);

        // All three spam variants match; Bob's decoy does not.
        expect(
          results.map((e) => e.id),
          unorderedEquals(['acc-1:1', 'acc-1:2', 'acc-1:3']),
        );
      },
    );

    test(
      'getEmailsByAddress returns results sorted by receivedAt descending',
      () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');

        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:1',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 1,
                subject: const Value('Older hello'),
                receivedAt: DateTime(2024),
                fromJson: const Value(
                  '[{"name":"Bob","email":"bob@example.com"}]',
                ),
              ),
            );
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:2',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 2,
                subject: const Value('Newer hello'),
                receivedAt: DateTime(2024, 6),
                fromJson: const Value(
                  '[{"name":"Bob","email":"bob@example.com"}]',
                ),
              ),
            );

        final results =
            await r.emails.getEmailsByAddress(null, 'bob@example.com');
        expect(results, hasLength(2));
        expect(results[0].subject, 'Newer hello');
        expect(results[1].subject, 'Older hello');
      },
    );

    test(
      'searchAddresses returns results sorted by most recently used',
      () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');

        final older = DateTime(2024);
        final newer = DateTime(2024, 6);

        // Two emails — older one has alice@, newer one has bob@.
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:old',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 1,
                receivedAt: older,
                toAddresses: const Value(
                  '[{"name":"Alice","email":"alice@example.com"}]',
                ),
              ),
            );
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:new',
                accountId: 'acc-1',
                mailboxPath: 'Sent',
                uid: 2,
                receivedAt: newer,
                toAddresses: const Value(
                  '[{"name":"Bob","email":"bob@example.com"}]',
                ),
              ),
            );

        // Query matching both; newer (bob) should come first.
        final results = await r.emails.searchAddresses(null, 'example');
        expect(results.map((a) => a.email).toList(), [
          'bob@example.com',
          'alice@example.com',
        ]);
      },
    );

    test(
      'searchAddresses prioritises sent-folder addresses over newer received',
      () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');

        // Register the Sent mailbox so searchAddresses knows its role.
        await r.db.into(r.db.mailboxes).insert(
              MailboxesCompanion.insert(
                id: 'acc-1:Sent',
                accountId: 'acc-1',
                path: 'Sent',
                name: 'Sent',
                role: const Value('sent'),
              ),
            );

        // Older sent email: user deliberately wrote to info@foo.de.
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:sent-1',
                accountId: 'acc-1',
                mailboxPath: 'Sent',
                uid: 1,
                receivedAt: DateTime(2025),
                toAddresses: const Value(
                  '[{"name":"Foo","email":"info@foo.de"}]',
                ),
              ),
            );

        // Newer received email: spam arrived today from info@spam.de.
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:inbox-1',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 2,
                receivedAt: DateTime(2026),
                fromJson: const Value(
                  '[{"name":"Spam","email":"info@spam.de"}]',
                ),
              ),
            );

        // Even though spam is newer, the sent-folder address should win.
        final results = await r.emails.searchAddresses(null, 'info');
        expect(results.map((a) => a.email).toList(), [
          'info@foo.de',
          'info@spam.de',
        ]);
      },
    );

    // ── IMAP method tests ────────────────────────────────────────────────────

    test(
      'setFlag seen=true enqueues flag_seen change and updates local DB',
      () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:5',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 5,
                receivedAt: DateTime(2024),
              ),
            );

        await r.emails.setFlag('acc-1:5', seen: true);

        final changes = await r.db.select(r.db.pendingChanges).get();
        expect(changes, hasLength(1));
        expect(changes.first.changeType, 'flag_seen');
        expect(changes.first.payload, contains('"seen":true'));
        final email = await r.emails.getEmail('acc-1:5');
        expect(email!.isSeen, isTrue);
      },
    );

    test(
      'setFlag seen=false enqueues flag_seen change with seen=false',
      () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:5',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 5,
                receivedAt: DateTime(2024),
                isSeen: const Value(true),
              ),
            );

        await r.emails.setFlag('acc-1:5', seen: false);

        final changes = await r.db.select(r.db.pendingChanges).get();
        expect(changes.first.changeType, 'flag_seen');
        expect(changes.first.payload, contains('"seen":false'));
        final email = await r.emails.getEmail('acc-1:5');
        expect(email!.isSeen, isFalse);
      },
    );

    test('setFlag flagged=true enqueues flag_flagged change', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:5',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 5,
              receivedAt: DateTime(2024),
            ),
          );

      await r.emails.setFlag('acc-1:5', flagged: true);

      final changes = await r.db.select(r.db.pendingChanges).get();
      expect(changes.first.changeType, 'flag_flagged');
      final email = await r.emails.getEmail('acc-1:5');
      expect(email!.isFlagged, isTrue);
    });

    test(
      'setFlag flagged=false enqueues flag_flagged change with flagged=false',
      () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:5',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 5,
                receivedAt: DateTime(2024),
                isFlagged: const Value(true),
              ),
            );

        await r.emails.setFlag('acc-1:5', flagged: false);

        final changes = await r.db.select(r.db.pendingChanges).get();
        expect(changes.first.changeType, 'flag_flagged');
        expect(changes.first.payload, contains('"flagged":false'));
      },
    );

    // #644: opening an already-read message must not re-enqueue a flag change.
    // setFlag short-circuits when the requested flag already matches local
    // state, so re-marking read is a no-op instead of re-STOREing every open.
    test('setFlag seen=true is a no-op when already seen', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:5',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 5,
              receivedAt: DateTime(2024),
              isSeen: const Value(true),
            ),
          );

      await r.emails.setFlag('acc-1:5', seen: true);

      final changes = await r.db.select(r.db.pendingChanges).get();
      expect(changes, isEmpty);
    });

    // #1186: the detail screen's unawaited auto-mark-read and the user's
    // "Mark as unread" overlap. Without per-email serialization both calls
    // read the still-unread row; the unread call sees nothing to change and
    // returns, then the read call's write lands and the mail ends up read.
    test('overlapping setFlag calls apply in call order (#1186)', () async {
      final db = openTestDatabase();
      final accounts = _GatedAccountRepository(db, MapSecureStorage());
      final emails = EmailRepositoryImpl(
        db,
        accounts,
        imapConnect: _noImapConnect,
        smtpConnect: _noSmtpConnect,
        fetchObjectIds: _noObjectIds,
        fetchPreviewSnippets: _noPreviewSnippets,
      );
      await accounts.addAccount(_account, 'pw');
      await db.into(db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:5',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 5,
              receivedAt: DateTime(2024),
            ),
          );

      // The auto-mark-read has read the (unread) row and is held between its
      // read and its write when the user taps "Mark as unread".
      accounts.gate = Completer<void>();
      final autoRead = emails.setFlag('acc-1:5', seen: true);
      await accounts.entered.future;
      final markUnread = emails.setFlag('acc-1:5', seen: false);
      await pumpEventQueue();
      accounts.gate!.complete();
      await Future.wait([autoRead, markUnread]);

      final email = await emails.getEmail('acc-1:5');
      expect(email!.isSeen, isFalse);
      final changes = await (db.select(db.pendingChanges)
            ..orderBy([(t) => OrderingTerm.asc(t.id)]))
          .get();
      expect(changes, isNotEmpty);
      expect(changes.last.payload, contains('"seen":false'));
    });

    test('a failing setFlag does not block the next one for the same email',
        () async {
      final db = openTestDatabase();
      final accounts = _GatedAccountRepository(db, MapSecureStorage());
      final emails = EmailRepositoryImpl(
        db,
        accounts,
        imapConnect: _noImapConnect,
        smtpConnect: _noSmtpConnect,
        fetchObjectIds: _noObjectIds,
        fetchPreviewSnippets: _noPreviewSnippets,
      );
      await accounts.addAccount(_account, 'pw');
      await db.into(db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:5',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 5,
              receivedAt: DateTime(2024),
            ),
          );

      accounts.gate = Completer<void>();
      final failing = emails.setFlag('acc-1:5', seen: true);
      await accounts.entered.future;
      final next = emails.setFlag('acc-1:5', flagged: true);
      accounts.gate!.completeError(StateError('account lookup failed'));

      await expectLater(failing, throwsStateError);
      await next;
      final email = await emails.getEmail('acc-1:5');
      expect(email!.isFlagged, isTrue);
      expect(email.isSeen, isFalse);
    });

    // #1186: open (read), "Mark as unread", re-open before anything flushed.
    // The third change matches the first queued one but not the latest, so it
    // must not be dropped, or the server would end up unread. Each newer
    // change supersedes the queued one (SYNC-REDESIGN.md §3): the latest
    // value is what gets sent.
    test('read, unread, read again queues the latest flag change', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:5',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 5,
              receivedAt: DateTime(2024),
            ),
          );

      await r.emails.setFlag('acc-1:5', seen: true);
      await r.emails.setFlag('acc-1:5', seen: false);
      await r.emails.setFlag('acc-1:5', seen: true);

      final changes = await (r.db.select(r.db.pendingChanges)
            ..orderBy([(t) => OrderingTerm.asc(t.id)]))
          .get();
      expect(changes.map((c) => c.payload.contains('"seen":true')).toList(), [
        true,
      ]);
      expect((await r.emails.getEmail('acc-1:5'))!.isSeen, isTrue);
    });

    // #644: a repeated setFlag with an unchanged value must not pile up
    // duplicate un-attempted rows in pending_changes even if the first hasn't
    // flushed yet.
    test('setFlag does not enqueue a duplicate unchanged flag change',
        () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:5',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 5,
              receivedAt: DateTime(2024),
            ),
          );

      // First call is a genuine transition and enqueues one change; a repeated
      // call after the optimistic local flip is a no-op.
      await r.emails.setFlag('acc-1:5', seen: true);
      await r.emails.setFlag('acc-1:5', seen: true);

      final changes = await r.db.select(r.db.pendingChanges).get();
      expect(changes, hasLength(1));
    });

    // #644: a mixed call must still process the flag that genuinely differs
    // even when the other one is already at the requested value.
    test('setFlag processes only the flag that changes in a mixed call',
        () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:5',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 5,
              receivedAt: DateTime(2024),
              isSeen: const Value(true),
            ),
          );

      // Already seen, newly flagged: only flag_flagged should be enqueued.
      await r.emails.setFlag('acc-1:5', seen: true, flagged: true);

      final changes = await r.db.select(r.db.pendingChanges).get();
      expect(changes, hasLength(1));
      expect(changes.single.changeType, 'flag_flagged');
      final email = await r.emails.getEmail('acc-1:5');
      expect(email!.isFlagged, isTrue);
    });

    test(
      'moveEmail enqueues move change and updates local mailboxPath (optimistic)',
      () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:5',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 5,
                receivedAt: DateTime(2024),
              ),
            );

        await r.emails.moveEmail('acc-1:5', 'Archive');

        final changes = await r.db.select(r.db.pendingChanges).get();
        expect(changes.first.changeType, 'move');
        expect(changes.first.payload, contains('Archive'));

        final email = await r.emails.getEmail('acc-1:5');
        expect(email, isNotNull);
        expect(email!.mailboxPath, 'Archive');
      },
    );

    test(
      'moving every mail out of a folder empties it, incl. orphan thread rows',
      () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');

        // One email in 'foo' with an up-to-date thread row.
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:e',
                accountId: 'acc-1',
                mailboxPath: 'foo',
                uid: 1,
                receivedAt: DateTime(2024),
                threadId: const Value('t-current'),
              ),
            );
        await r.db.into(r.db.threads).insert(
              ThreadsCompanion.insert(
                id: 't-current',
                accountId: 'acc-1',
                mailboxPath: 'foo',
                latestDate: DateTime(2024),
                latestEmailId: 'acc-1:e',
                emailIdsJson: Value(jsonEncode(['acc-1:e'])),
              ),
            );
        // A stale/orphaned thread row that still lists the same email but whose
        // id no longer matches the email's current threadId. Such rows are left
        // behind when a thread-id derivation change (message-id / subject
        // normalisation, see #418, #500) re-threads a message on resync.
        await r.db.into(r.db.threads).insert(
              ThreadsCompanion.insert(
                id: 't-stale',
                accountId: 'acc-1',
                mailboxPath: 'foo',
                latestDate: DateTime(2024),
                latestEmailId: 'acc-1:e',
                emailIdsJson: Value(jsonEncode(['acc-1:e'])),
              ),
            );

        // The user selects all and moves every email the folder lists.
        final before = await r.emails.observeThreads('acc-1', 'foo').first;
        final allEmailIds = {for (final t in before) ...t.emailIds};
        for (final id in allEmailIds) {
          await r.emails.moveEmail(id, 'dest');
        }

        final after = await r.emails.observeThreads('acc-1', 'foo').first;
        expect(
          after,
          isEmpty,
          reason: 'foo should be empty after moving all of its mail',
        );
      },
    );

    test(
      'deleteEmail enqueues delete change and removes email from local DB',
      () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:5',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 5,
                receivedAt: DateTime(2024),
              ),
            );

        await r.emails.deleteEmail('acc-1:5');

        final changes = await r.db.select(r.db.pendingChanges).get();
        expect(changes.first.changeType, 'delete');
        expect(await r.emails.getEmail('acc-1:5'), isNull);
      },
    );
  });

  // Every per-message mutation must leave a message-scoped app_logs row so the
  // "Show Logs" action (which filters by emailId) can surface it — the gap
  // reported in #562 (deleting a mail left no log for the move-to-Trash).
  group('per-message action logging (#562)', () {
    // Builds repos whose EmailRepositoryImpl logs into the same test database,
    // returning the AppLogRepositoryImpl so tests can read back the rows via
    // the exact `AppLogFilter(emailId:)` query that "Show Logs" uses.
    ({
      AppDatabase db,
      AccountRepositoryImpl accounts,
      EmailRepositoryImpl emails,
      AppLogRepositoryImpl logs,
    }) makeLoggedRepos({
      Future<imap.ImapClient> Function(Account, String, String)? imapConnect,
      http.Client? httpClient,
    }) {
      final db = openTestDatabase();
      final storage = MapSecureStorage();
      final accounts = AccountRepositoryImpl(db, storage);
      final logs = AppLogRepositoryImpl(db);
      final emails = EmailRepositoryImpl(
        db,
        accounts,
        imapConnect: imapConnect ?? _noImapConnect,
        smtpConnect: _noSmtpConnect,
        fetchObjectIds: _noObjectIds,
        fetchPreviewSnippets: _noPreviewSnippets,
        httpClient: httpClient,
        appLogger: AppLogger(logs),
      );
      return (db: db, accounts: accounts, emails: emails, logs: logs);
    }

    // Returns the message-scoped log rows for [emailId], newest first — exactly
    // what the "Show Logs" screen streams. Logging is fire-and-forget, so pump
    // the microtask queue first to let the insert settle.
    Future<List<AppLogEntry>> logsFor(
      AppLogRepositoryImpl logs,
      String emailId,
    ) async {
      await pumpEventQueue();
      return logs.watchEntries(AppLogFilter(emailId: emailId)).first;
    }

    test('moveEmail records an email.move entry for the moved mail', () async {
      final r = makeLoggedRepos();
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:5',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 5,
              subject: const Value('Hello'),
              receivedAt: DateTime(2024),
            ),
          );

      await r.emails.moveEmail('acc-1:5', 'Archive');

      final entries = await logsFor(r.logs, 'acc-1:5');
      expect(entries, hasLength(1));
      expect(entries.single.event, 'email.move');
      expect(entries.single.message, contains('INBOX'));
      expect(entries.single.message, contains('Archive'));
      final data = jsonDecode(entries.single.dataJson!) as Map<String, dynamic>;
      expect(data['src'], 'INBOX');
      expect(data['dest'], 'Archive');
    });

    test('moveEmail logs on JMAP accounts too', () async {
      final r = makeLoggedRepos();
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'jmap-1:e1',
              accountId: 'jmap-1',
              mailboxPath: 'inbox-mbx',
              uid: 0,
              receivedAt: DateTime(2024),
              srvJmapId: const Value('e1'),
            ),
          );

      await r.emails.moveEmail('jmap-1:e1', 'archive-mbx');

      final entries = await logsFor(r.logs, 'jmap-1:e1');
      expect(entries.single.event, 'email.move');
      final data = jsonDecode(entries.single.dataJson!) as Map<String, dynamic>;
      expect(data['protocol'], 'jmap');
    });

    test('deleteEmail records email.trash when a Trash folder exists',
        () async {
      final r = makeLoggedRepos();
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.mailboxes).insert(
            MailboxesCompanion.insert(
              id: 'acc-1:Trash',
              accountId: 'acc-1',
              path: 'Trash',
              name: 'Trash',
              role: const Value('trash'),
            ),
          );
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:5',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 5,
              receivedAt: DateTime(2024),
            ),
          );

      final dest = await r.emails.deleteEmail('acc-1:5');
      expect(dest, 'Trash');

      // The mail still exists (soft delete) and its log is reachable — this is
      // the exact "delete then Show Logs in Trash" flow from the issue.
      final entries = await logsFor(r.logs, 'acc-1:5');
      expect(entries.single.event, 'email.trash');
      final data = jsonDecode(entries.single.dataJson!) as Map<String, dynamic>;
      expect(data['dest'], 'Trash');
    });

    test('deleteEmail records email.delete on a hard delete', () async {
      final r = makeLoggedRepos();
      await r.accounts.addAccount(_account, 'pw');
      // No Trash folder → hard delete; the row is removed but the deletion is
      // still recorded in the global App Log.
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:5',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 5,
              subject: const Value('Bye'),
              receivedAt: DateTime(2024),
            ),
          );

      final dest = await r.emails.deleteEmail('acc-1:5');
      expect(dest, isNull);
      expect(await r.emails.getEmail('acc-1:5'), isNull);

      await pumpEventQueue();
      final all = await r.db.select(r.db.appLogs).get();
      final deleteRows = all.where((e) => e.event == 'email.delete').toList();
      expect(deleteRows, hasLength(1));
      // The row is hidden until the server confirms the delete (and only
      // then deleted); the data names it either way.
      expect(deleteRows.single.emailId, 'acc-1:5');
      final data =
          jsonDecode(deleteRows.single.dataJson!) as Map<String, dynamic>;
      expect(data['permanent'], true);
      expect(data['emailId'], 'acc-1:5');
    });

    // A bulk delete runs in one transaction and kicks the sync loop once,
    // instead of once per message (#917) — while still trashing, queueing and
    // logging every message exactly like deleteEmail.
    test('deleteEmails trashes, queues and logs every message, kicks once',
        () async {
      final r = makeLoggedRepos();
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.mailboxes).insert(
            MailboxesCompanion.insert(
              id: 'acc-1:Trash',
              accountId: 'acc-1',
              path: 'Trash',
              name: 'Trash',
              role: const Value('trash'),
            ),
          );
      final ids = [for (var i = 1; i <= 50; i++) 'acc-1:$i'];
      for (var i = 1; i <= 50; i++) {
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:$i',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: i,
                threadId: Value('t$i'),
                receivedAt: DateTime(2024),
              ),
            );
      }
      final kicks = <String>[];
      final sub = r.emails.onChangesQueued.listen(kicks.add);
      addTearDown(sub.cancel);

      final dest = await r.emails.deleteEmails(ids);
      await pumpEventQueue();

      expect(dest, 'Trash');
      final rows = await r.db.select(r.db.emails).get();
      expect(rows, hasLength(50));
      expect(rows.every((e) => e.mailboxPath == 'Trash'), isTrue);
      final changes = await r.db.select(r.db.pendingChanges).get();
      expect(changes, hasLength(50));
      expect(changes.every((c) => c.changeType == 'move'), isTrue);
      final threads = await r.db.select(r.db.threads).get();
      expect(threads.where((t) => t.mailboxPath == 'INBOX'), isEmpty);
      expect(threads.where((t) => t.mailboxPath == 'Trash'), hasLength(50));
      final logs = await r.db.select(r.db.appLogs).get();
      expect(logs.where((e) => e.event == 'email.trash'), hasLength(50));
      expect(kicks, ['acc-1']);
    });

    test('deleteEmails hard-deletes when there is no Trash folder', () async {
      final r = makeLoggedRepos();
      await r.accounts.addAccount(_account, 'pw');
      for (var i = 1; i <= 3; i++) {
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:$i',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: i,
                receivedAt: DateTime(2024),
              ),
            );
      }

      final dest = await r.emails.deleteEmails(['acc-1:1', 'acc-1:3', 'nope']);
      await pumpEventQueue();

      expect(dest, isNull);
      // The deleted rows are hidden until the server confirms the delete.
      final rows = await r.db.select(r.db.emails).get();
      expect(
        rows.where((e) => e.mailboxPath.isNotEmpty).map((e) => e.id),
        ['acc-1:2'],
      );
      final changes = await r.db.select(r.db.pendingChanges).get();
      expect(changes.map((c) => c.changeType), ['delete', 'delete']);
      final logs = await r.db.select(r.db.appLogs).get();
      expect(logs.where((e) => e.event == 'email.delete'), hasLength(2));
    });

    test('deleteEmails skips a row that moved out of its selected mailbox',
        () async {
      // The row is already in Trash, as if a first delete moved it there. A
      // stale second delete whose selection snapshot said INBOX must NOT
      // hard-delete it from Trash (#1010).
      final r = makeLoggedRepos();
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.mailboxes).insert(
            MailboxesCompanion.insert(
              id: 'acc-1:Trash',
              accountId: 'acc-1',
              path: 'Trash',
              name: 'Trash',
              role: const Value('trash'),
            ),
          );
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:1',
              accountId: 'acc-1',
              mailboxPath: 'Trash',
              uid: 1,
              receivedAt: DateTime(2024),
            ),
          );

      final dest = await runZoned(
        () => r.emails.deleteEmails(['acc-1:1']),
        zoneValues: {
          deleteExpectedMailboxZoneKey: {'acc-1:1': 'INBOX'},
        },
      );
      await pumpEventQueue();

      expect(dest, isNull);
      final rows = await r.db.select(r.db.emails).get();
      expect(rows.map((e) => e.id), ['acc-1:1']);
      expect(rows.single.mailboxPath, 'Trash');
      expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);
      final logs = await r.db.select(r.db.appLogs).get();
      expect(logs.where((e) => e.event == 'email.delete'), isEmpty);
    });

    test('deleteEmails hard-deletes from Trash when Trash IS the selected box',
        () async {
      // The complement: a deliberate delete-from-Trash (expected == current ==
      // Trash) still hard-deletes (#1010).
      final r = makeLoggedRepos();
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.mailboxes).insert(
            MailboxesCompanion.insert(
              id: 'acc-1:Trash',
              accountId: 'acc-1',
              path: 'Trash',
              name: 'Trash',
              role: const Value('trash'),
            ),
          );
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:1',
              accountId: 'acc-1',
              mailboxPath: 'Trash',
              uid: 1,
              receivedAt: DateTime(2024),
            ),
          );

      final dest = await runZoned(
        () => r.emails.deleteEmails(['acc-1:1']),
        zoneValues: {
          deleteExpectedMailboxZoneKey: {'acc-1:1': 'Trash'},
        },
      );
      await pumpEventQueue();

      expect(dest, isNull);
      // Hidden until the server confirms the delete.
      expect(
        (await r.db.select(r.db.emails).get()).map((e) => e.mailboxPath),
        [''],
      );
      final changes = await r.db.select(r.db.pendingChanges).get();
      expect(changes.map((c) => c.changeType), ['delete']);
    });

    test('snoozeEmail records an email.snooze entry', () async {
      final r = makeLoggedRepos();
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:5',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 5,
              receivedAt: DateTime(2024),
            ),
          );

      await r.emails.snoozeEmail('acc-1:5', DateTime(2026, 5, 10, 15));

      final entries = await logsFor(r.logs, 'acc-1:5');
      expect(entries.single.event, 'email.snooze');
      final data = jsonDecode(entries.single.dataJson!) as Map<String, dynamic>;
      expect(data['until'], contains('2026-05-10T15:00:00.000'));
    });

    test('setFlag records an email.flag entry with the changed flags',
        () async {
      final r = makeLoggedRepos();
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:5',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 5,
              receivedAt: DateTime(2024),
            ),
          );

      await r.emails.setFlag('acc-1:5', seen: true, flagged: true);

      final entries = await logsFor(r.logs, 'acc-1:5');
      expect(entries.single.event, 'email.flag');
      final data = jsonDecode(entries.single.dataJson!) as Map<String, dynamic>;
      expect(data['seen'], true);
      expect(data['flagged'], true);
    });

    // #644: re-marking an already-read message read must not spam the
    // per-message log with another "Marked … read" entry on every open.
    test('setFlag writes no email.flag entry when the flag is unchanged',
        () async {
      final r = makeLoggedRepos();
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:5',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 5,
              receivedAt: DateTime(2024),
              isSeen: const Value(true),
            ),
          );

      await r.emails.setFlag('acc-1:5', seen: true);

      final entries = await logsFor(r.logs, 'acc-1:5');
      expect(entries, isEmpty);
    });

    test('markAllAsRead records an email.mark_read entry per message',
        () async {
      final r = makeLoggedRepos();
      await r.accounts.addAccount(_account, 'pw');
      for (final uid in [1, 2]) {
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:$uid',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: uid,
                isSeen: const Value(false),
                receivedAt: DateTime(2024),
              ),
            );
      }

      await r.emails.markAllAsRead('acc-1', 'INBOX');

      // Each mail's own "Show Logs" view shows its read entry.
      final first = await logsFor(r.logs, 'acc-1:1');
      final second = await logsFor(r.logs, 'acc-1:2');
      expect(first.single.event, 'email.mark_read');
      expect(second.single.event, 'email.mark_read');
    });

    test('an IMAP move flush re-keys the log so it follows the message',
        () async {
      // On IMAP a move is delete+copy: the mail gets a new UID in the
      // destination. The row keeps its id, so the per-message log stays with
      // it and "Show Logs" still lists it in Trash after the next sync (#562).
      final spy = SnoozeSpyImapClient(
        copyUidValidity: 1,
        copyUidSourceToTarget: const {5: 42},
      );
      final r = makeLoggedRepos(imapConnect: (_, __, ___) async => spy);
      await r.accounts.addAccount(_account, 'pw');

      const oldId = 'acc-1:INBOX:5';
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: oldId,
              accountId: 'acc-1',
              mailboxPath: 'Archive', // optimistically moved
              uid: 5,
              receivedAt: DateTime(2024),
            ),
          );
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'Email',
              resourceId: oldId,
              changeType: 'move',
              payload: jsonEncode({
                'uid': 5,
                'mailboxPath': 'INBOX',
                'dest': 'Archive',
              }),
              createdAt: DateTime.now(),
            ),
          );
      // A per-message log recorded against the pre-flush id.
      await r.logs.insert(
        level: AppLogLevel.info,
        event: 'email.move',
        message: 'Moved "x" from INBOX to Archive',
        emailId: oldId,
      );

      await r.emails.flushPendingChanges('acc-1', 'pw');

      expect(await emailIdAt(r.db, 'Archive', 42), oldId);
      final moved = await logsFor(r.logs, oldId);
      expect(moved.single.event, 'email.move');
    });

    group('email.fetched (#920)', () {
      test('an IMAP sync logs the fetch once, as the first entry of the mail',
          () async {
        final messages = {
          42: _PreviewTestMessage(
            subject: 'Hello',
            from: 'sender@example.com',
            text: 'Body',
            messageId: '<m42@example.com>',
          ),
        };
        final r = makeLoggedRepos(
          imapConnect: (_, __, ___) async =>
              _PreviewSyncImapClient(messages: messages),
        );
        await r.accounts.addAccount(_account, 'pw');

        await r.emails.syncEmails('acc-1', 'INBOX');

        final emailId = await emailIdAt(r.db, 'INBOX', 42);
        final fetched = await logsFor(r.logs, emailId);
        expect(fetched.single.event, 'email.fetched');
        expect(fetched.single.level, AppLogLevel.info);
        expect(fetched.single.accountId, 'acc-1');
        expect(fetched.single.mailboxPath, 'INBOX');
        expect(fetched.single.message, contains('Hello'));
        final data =
            jsonDecode(fetched.single.dataJson!) as Map<String, dynamic>;
        expect(data['protocol'], 'imap');

        // Re-fetching the already-stored mail must not log it again.
        await r.emails.syncEmails('acc-1', 'INBOX');
        await r.emails.setFlag(emailId, flagged: true);

        final entries = await logsFor(r.logs, emailId);
        expect(entries.map((e) => e.event), ['email.flag', 'email.fetched']);
      });

      test('a JMAP sync logs only mails that are new locally', () async {
        final r = makeLoggedRepos(
          httpClient: _mockJmapEmails(
            apiResponses: [
              _emailChangesResponse(
                oldState: 'est1',
                newState: 'est2',
                created: ['e3'],
                updated: ['e1'],
              ),
              _emailGetOnly(
                state: 'est2',
                list: [
                  _jmapEmail(id: 'e1', mailboxId: 'mbx1', subject: 'First'),
                  _jmapEmail(id: 'e3', mailboxId: 'mbx1', subject: 'Third'),
                ],
              ),
            ],
          ),
        );
        await r.accounts.addAccount(_jmapAccount, 'pw');
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'jmap-1:e1',
                accountId: 'jmap-1',
                mailboxPath: 'mbx1',
                uid: 0,
                subject: const Value('First'),
                receivedAt: DateTime(2024),
                srvJmapId: const Value('e1'),
              ),
            );
        for (final resourceType in ['Email', 'JMAP:Reconcile:mbx1']) {
          await r.db.into(r.db.syncStates).insertOnConflictUpdate(
                SyncStatesCompanion.insert(
                  accountId: 'jmap-1',
                  resourceType: resourceType,
                  state: resourceType == 'Email'
                      ? 'est1'
                      : DateTime.now().toIso8601String(),
                  syncedAt: DateTime.now(),
                ),
              );
        }

        await r.emails.syncEmails('jmap-1', 'mbx1');

        expect(await logsFor(r.logs, 'jmap-1:e1'), isEmpty);
        final created = await logsFor(r.logs, await emailIdOfJmap(r.db, 'e3'));
        expect(created.single.event, 'email.fetched');
        expect(created.single.accountId, 'jmap-1');
        expect(created.single.mailboxPath, 'mbx1');
        final data =
            jsonDecode(created.single.dataJson!) as Map<String, dynamic>;
        expect(data['protocol'], 'jmap');
      });
    });
  });

  group('getEmailBody decode resilience (#579)', () {
    test('survives a malformed body and logs the failure', () async {
      final recorder = _PushStatusRecorder();
      final r = _makeRepos(
        imapConnect: (_, __, ___) async => _BadBodyImapClient(),
        appLogger: AppLogger(recorder),
      );
      await r.accounts.addAccount(_account, 'pw');
      const emailId = 'acc-1:INBOX:5';
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: emailId,
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 5,
              srvUid: const Value(5),
              receivedAt: DateTime(2024),
            ),
          );

      // Before #579 the RangeError thrown by decodeTextPlainPart propagated to
      // the detail screen; now getEmailBody salvages what it can and returns.
      final body = await r.emails.getEmailBody(emailId);

      expect(body.decodeFailed, isTrue);
      expect(body.textBody, isNull);

      final entry = recorder.entries
          .firstWhere((e) => e.event == 'email.body.decode_failed');
      expect(entry.level, AppLogLevel.error);
      expect(entry.emailId, emailId);
      expect(entry.accountId, 'acc-1');
      expect(entry.mailboxPath, 'INBOX');
    });

    test('recovers a quoted-printable body with a dangling = (#588)', () async {
      final recorder = _PushStatusRecorder();
      final r = _makeRepos(
        imapConnect: (_, __, ___) async => _QpDanglingBodyImapClient(),
        appLogger: AppLogger(recorder),
      );
      await r.accounts.addAccount(_account, 'pw');
      const emailId = 'acc-1:INBOX:5';
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: emailId,
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 5,
              srvUid: const Value(5),
              receivedAt: DateTime(2024),
            ),
          );

      // The stock decoder would throw and blank the whole HTML part; the QP
      // recovery wrapper salvages the content, so the body decodes cleanly and
      // is not flagged as partial.
      final body = await r.emails.getEmailBody(emailId);

      expect(body.decodeFailed, isFalse);
      expect(body.htmlBody, contains('für Tills'));
      expect(
        recorder.entries.where((e) => e.event == 'email.body.decode_failed'),
        isEmpty,
      );
    });
  });

  group('queued IMAP changes and UIDVALIDITY', () {
    const resourceId = 'acc-1:INBOX:5';

    Future<_Repos> rig(_UidValiditySpyImapClient client) async {
      final r = _makeRepos(imapConnect: (_, __, ___) async => client);
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: resourceId,
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 5,
              receivedAt: DateTime(2024),
              messageId: const Value('<m@example.com>'),
            ),
          );
      await r.db.into(r.db.syncStates).insert(
            SyncStatesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'IMAP:INBOX',
              state: jsonEncode({'uidValidity': 1, 'lastUid': 5}),
              syncedAt: DateTime(2024),
            ),
          );
      return r;
    }

    Future<Map<String, dynamic>> queuedPayload(_Repos r) async {
      final row = (await r.db.select(r.db.pendingChanges).get()).single;
      return jsonDecode(row.payload) as Map<String, dynamic>;
    }

    test('a queued change carries the folder UIDVALIDITY and Message-ID',
        () async {
      final r = await rig(_UidValiditySpyImapClient(uidValidity: 1));

      await r.emails.setFlag(resourceId, seen: true);

      final payload = await queuedPayload(r);
      expect(payload['uid'], 5);
      expect(payload['uidValidity'], 1);
      expect(payload['messageId'], '<m@example.com>');
    });

    test('a folder without a checkpoint queues an unstamped change', () async {
      final client = _UidValiditySpyImapClient(uidValidity: 2);
      final r = await rig(client);
      await r.db.delete(r.db.syncStates).go();
      await r.emails.setFlag(resourceId, seen: true);

      expect((await queuedPayload(r)).containsKey('uidValidity'), isFalse);
      await r.emails.flushPendingChanges('acc-1', 'pw');
      expect(client.calls.single, startsWith('store add 5 '));
    });

    test('after a reset the row id may name another message: no guess',
        () async {
      // Queued for message M at UID 5 under UIDVALIDITY 1 …
      final client = _UidValiditySpyImapClient(
        uidValidity: 2,
        onSearch: (_, criteria) =>
            criteria.contains('other@example.com') ? [5] : const [],
      );
      final r = await rig(client);
      await r.emails.setFlag(resourceId, seen: true);
      // … then sync re-inserted the folder: the same id is now message B.
      const other = EmailsCompanion(messageId: Value('<other@example.com>'));
      await (r.db.update(r.db.emails)..where((t) => t.id.equals(resourceId)))
          .write(other);

      await r.emails.flushPendingChanges('acc-1', 'pw');

      // B must not get M's read flag; the change is kept as failed.
      expect(client.calls, isEmpty);
      final change = (await r.db.select(r.db.pendingChanges).get()).single;
      expect(change.state, 'failed');
    });

    test('unchanged UIDVALIDITY acts on the queued UID', () async {
      final client = _UidValiditySpyImapClient(uidValidity: 1);
      final r = await rig(client);
      await r.emails.setFlag(resourceId, seen: true);

      await r.emails.flushPendingChanges('acc-1', 'pw');

      expect(client.calls.single, startsWith('store add 5 '));
      expect(client.lastSearchCriteria, isNull);
      expect(await unsettledChanges(r.db), isEmpty);
    });

    test('changed UIDVALIDITY finds the message again by Message-ID', () async {
      final client = _UidValiditySpyImapClient(
        uidValidity: 2,
        searchResultsByMailbox: {
          'INBOX': [9],
        },
      );
      final r = await rig(client);
      await r.emails.setFlag(resourceId, seen: true);

      await r.emails.flushPendingChanges('acc-1', 'pw');

      // UID 5 may be someone else's mail now: the flag goes to UID 9.
      expect(client.calls.single, startsWith('store add 9 '));
      expect(await unsettledChanges(r.db), isEmpty);
    });

    test('changed UIDVALIDITY and no match never touches the stale UID',
        () async {
      final client = _UidValiditySpyImapClient(uidValidity: 2);
      final r = await rig(client);
      await r.emails.deleteEmail(resourceId);

      await r.emails.flushPendingChanges('acc-1', 'pw');

      expect(client.calls, isEmpty);
      expect(client.expunged, isFalse);
      // Failed, not retried against a UID that may be someone else's mail.
      final change = (await r.db.select(r.db.pendingChanges).get()).single;
      expect(change.state, 'failed');
      expect(change.lastError, contains('UIDVALIDITY'));
      expect(client.searches, contains(contains('m@example.com')));
    });

    test('a batched move with a changed UIDVALIDITY is re-resolved per row',
        () async {
      final client = _UidValiditySpyImapClient(
        uidValidity: 2,
        searchResultsByMailbox: {
          'INBOX': [9],
        },
      );
      final r = await rig(client);
      for (final uid in [6, 7]) {
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:INBOX:$uid',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: uid,
                receivedAt: DateTime(2024),
                messageId: Value('<m$uid@example.com>'),
              ),
            );
      }
      for (final uid in [5, 6, 7]) {
        await r.emails.moveEmail('acc-1:INBOX:$uid', 'Archive');
      }

      await r.emails.flushPendingChanges('acc-1', 'pw');

      // No batched MOVE of the stale UIDs 5,6,7; each row was looked up again.
      expect(client.moves.where((m) => m.contains(',')), isEmpty);
      expect(client.moves.where((m) => m.startsWith('INBOX:5')), isEmpty);
    });

    test('changed UIDVALIDITY and two matches is not guessed', () async {
      final client = _UidValiditySpyImapClient(
        uidValidity: 2,
        searchResultsByMailbox: {
          'INBOX': [9, 11],
        },
      );
      final r = await rig(client);
      await r.emails.setFlag(resourceId, flagged: true);

      await r.emails.flushPendingChanges('acc-1', 'pw');

      expect(client.calls, isEmpty);
    });
  });

  group('IMAP flushPendingChanges', () {
    test('records attempt and error when IMAP throws', () async {
      // A command fails; a failed connect is no attempt (#1224).
      final r = _makeRepos(
        imapConnect: (_, __, ___) async =>
            SelectingFakeImapClient(selectError: Exception('server said no')),
      );
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'Email',
              resourceId: 'acc-1:5',
              changeType: 'flag_seen',
              payload: '{"uid":5,"mailboxPath":"INBOX","seen":true}',
              createdAt: DateTime.now(),
            ),
          );
      await r.emails.flushPendingChanges('acc-1', 'pw');
      final changes = await r.db.select(r.db.pendingChanges).get();
      expect(changes, hasLength(1));
      expect(changes.first.attempts, 1);
      expect(changes.first.lastError, isNotNull);
    });

    test('an IMAP change is stuck after max attempts (5) and backs off',
        () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');
      // Pre-seed a flag_seen at attempts=4
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: _account.id,
              resourceType: 'Email',
              resourceId: '${_account.id}:1',
              changeType: 'flag_seen',
              payload: '{"uid":1,"mailboxPath":"INBOX","seen":true}',
              createdAt: DateTime.now(),
              attempts: const Value(4),
            ),
          );

      // Force a failing command so the attempt counter increments (a failed
      // connect would not count, #1224).
      final failingEmails = EmailRepositoryImpl(
        r.db,
        r.accounts,
        imapConnect: (_, __, ___) async =>
            SelectingFakeImapClient(selectError: Exception('forced failure')),
        smtpConnect: _noSmtpConnect,
      );

      await failingEmails.flushPendingChanges(_account.id, 'pw');

      // 4+1 = 5 = _maxChangeAttempts → stuck: kept, retried after a backoff.
      final change = (await r.db.select(r.db.pendingChanges).get()).single;
      expect(change.state, 'stuck');
      expect(change.attempts, 5);
      expect(change.lastError, contains('forced failure'));
      expect(change.leaseUntil, isNotNull);
      final mutations =
          await failingEmails.observeFailedMutations(_account.id).first;
      expect(mutations.single.stuck, isTrue);
      expect(mutations.single.failed, isFalse);

      // A stuck change is not flushed again before its next try.
      final spy = SnoozeSpyImapClient();
      final next = EmailRepositoryImpl(
        r.db,
        r.accounts,
        imapConnect: (_, __, ___) async => spy,
        smtpConnect: _noSmtpConnect,
      );
      expect(await next.flushPendingChanges(_account.id, 'pw'), 0);
      expect(spy.selectedMailbox, isNull);
      expect(
        (await r.db.select(r.db.pendingChanges).get()).single.attempts,
        5,
      );
    });

    test('logs a retry warning when a move flush fails (#579)', () async {
      final recorder = _PushStatusRecorder();
      final r = _makeRepos(
        imapConnect: (_, __, ___) async => _MoveFailsImapClient(),
        appLogger: AppLogger(recorder),
      );
      await r.accounts.addAccount(_account, 'pw');
      const resourceId = 'acc-1:INBOX:5';
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: resourceId,
              accountId: 'acc-1',
              mailboxPath: 'Archive',
              uid: 5,
              receivedAt: DateTime(2024),
            ),
          );
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'Email',
              resourceId: resourceId,
              changeType: 'move',
              payload: jsonEncode({
                'uid': 5,
                'mailboxPath': 'INBOX',
                'dest': 'Archive',
              }),
              createdAt: DateTime.now(),
            ),
          );

      await r.emails.flushPendingChanges('acc-1', 'pw');

      // The change is kept for a retry and its error stored on the row …
      final change = (await r.db.select(r.db.pendingChanges).get()).single;
      expect(change.attempts, 1);
      expect(change.lastError, isNotNull);
      // … and — the point of #579 — it is now also in the App Log, tagged with
      // the message id so it surfaces in the per-message "Show Logs" view.
      final warn =
          recorder.entries.firstWhere((e) => e.event == 'pending_change.retry');
      expect(warn.level, AppLogLevel.warn);
      expect(warn.emailId, resourceId);
      expect(warn.accountId, 'acc-1');
      expect(warn.dataJson, contains('move'));
    });

    test('logs a warning when a change is stuck after max attempts', () async {
      final recorder = _PushStatusRecorder();
      final r = _makeRepos(
        imapConnect: (_, __, ___) async => _MoveFailsImapClient(),
        appLogger: AppLogger(recorder),
      );
      await r.accounts.addAccount(_account, 'pw');
      const resourceId = 'acc-1:INBOX:5';
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: resourceId,
              accountId: 'acc-1',
              mailboxPath: 'Archive',
              uid: 5,
              receivedAt: DateTime(2024),
            ),
          );
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'Email',
              resourceId: resourceId,
              changeType: 'move',
              payload: jsonEncode({
                'uid': 5,
                'mailboxPath': 'INBOX',
                'dest': 'Archive',
              }),
              createdAt: DateTime.now(),
              attempts: const Value(4),
            ),
          );

      await r.emails.flushPendingChanges('acc-1', 'pw');

      // 4+1 = 5 = _maxChangeAttempts → stuck, logged at warn level; the
      // mail stays where the user put it.
      expect(
        (await r.db.select(r.db.pendingChanges).get()).single.state,
        'stuck',
      );
      expect((await r.emails.getEmail(resourceId))!.mailboxPath, 'Archive');
      final warn =
          recorder.entries.firstWhere((e) => e.event == 'pending_change.stuck');
      expect(warn.level, AppLogLevel.warn);
      expect(warn.emailId, resourceId);
      expect(warn.message, contains('not synced yet, next try at'));
    });

    test('a move into a subfolder of a non-ASCII parent encodes the parent',
        () async {
      final spy = SnoozeSpyImapClient();
      final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:5',
              accountId: 'acc-1',
              mailboxPath: 'Geschäft/Rechnungen',
              uid: 5,
              receivedAt: DateTime(2024),
            ),
          );
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'Email',
              resourceId: 'acc-1:5',
              changeType: 'move',
              payload: jsonEncode({
                'uid': 5,
                'mailboxPath': 'INBOX',
                'dest': 'Geschäft/Rechnungen',
              }),
              createdAt: DateTime.now(),
            ),
          );

      await r.emails.flushPendingChanges('acc-1', 'pw');

      expect(await unsettledChanges(r.db), isEmpty);
      // enough_mail encodes the leaf itself: the parent must come encoded,
      // or `Geschäft` goes on the wire raw.
      expect(spy.movedToMailbox, 'Gesch&AOQ-ft/Rechnungen');
    });

    test(
      'snooze flush selects src mailbox and moves email to Snoozed',
      () async {
        final spy = SnoozeSpyImapClient();
        final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
        await r.accounts.addAccount(_account, 'pw');
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:5',
                accountId: 'acc-1',
                mailboxPath: 'Snoozed',
                uid: 5,
                receivedAt: DateTime(2024),
              ),
            );
        await r.db.into(r.db.pendingChanges).insert(
              PendingChangesCompanion.insert(
                accountId: 'acc-1',
                resourceType: 'Email',
                resourceId: 'acc-1:5',
                changeType: 'snooze',
                payload: jsonEncode({
                  'uid': 5,
                  'src': 'INBOX',
                  'dest': 'Snoozed',
                  'until': '2026-05-10T15:00:00.000',
                }),
                createdAt: DateTime.now(),
              ),
            );

        await r.emails.flushPendingChanges('acc-1', 'pw');

        // Change successfully applied — removed from queue.
        expect(await unsettledChanges(r.db), isEmpty);
        // Source mailbox extracted from 'src', not 'mailboxPath'.
        expect(spy.selectedMailbox, 'INBOX');
        // The Snoozed folder's create is its own queued op (phase 5b).
        expect(spy.createdMailbox, isNull);
        expect(spy.movedToMailbox, 'Snoozed');
      },
    );

    test(
      'move flush records the UID from COPYUID; the row keeps its id, body '
      'and attachments',
      () async {
        final spy = SnoozeSpyImapClient(
          copyUidValidity: 1,
          copyUidSourceToTarget: const {5: 42},
        );
        final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
        await r.accounts.addAccount(_account, 'pw');

        const oldId = 'acc-1:INBOX:5';
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: oldId,
                accountId: 'acc-1',
                mailboxPath: 'Archive', // already optimistically moved
                uid: 5,
                receivedAt: DateTime(2024),
                messageId: const Value('<msg-1@example.com>'),
                threadId: const Value('thr-1'),
              ),
            );
        await r.db.into(r.db.emailBodies).insert(
              EmailBodiesCompanion.insert(
                emailId: oldId,
                textBody: const Value('cached body'),
              ),
            );
        // A downloaded attachment: its folder is named after the id.
        await r.db.into(r.db.attachmentFiles).insert(
              AttachmentFilesCompanion.insert(
                emailId: oldId,
                filename: 'a.pdf',
                size: 1,
                downloadedAt: DateTime(2024),
              ),
            );
        await r.db.into(r.db.pendingChanges).insert(
              PendingChangesCompanion.insert(
                accountId: 'acc-1',
                resourceType: 'Email',
                resourceId: oldId,
                changeType: 'move',
                payload: jsonEncode({
                  'uid': 5,
                  'mailboxPath': 'INBOX',
                  'dest': 'Archive',
                }),
                createdAt: DateTime.now(),
              ),
            );

        await r.emails.flushPendingChanges('acc-1', 'pw');

        // Pending change drained.
        // Applied: acked until a read confirms the new location.
        expect(await _unsettled(r.db), isEmpty);

        // Same row, now at the destination's UID.
        expect(await emailIdAt(r.db, 'Archive', 42), oldId);
        final moved = await r.emails.getEmail(oldId);
        expect(moved!.uid, 42);
        expect(moved.mailboxPath, 'Archive');

        // Body cache and downloaded attachment stay with the row.
        final bodies = await r.db.select(r.db.emailBodies).get();
        expect(bodies, hasLength(1));
        expect(bodies.first.emailId, oldId);
        expect(bodies.first.textBody, 'cached body');
        expect(await r.db.select(r.db.attachmentFiles).get(), hasLength(1));
      },
    );

    test(
      'move flush falls back to UID SEARCH HEADER Message-ID without UIDPLUS',
      () async {
        const messageId = '<msg-1@example.com>';
        const criteria = 'HEADER Message-ID "$messageId"';
        final spy = SnoozeSpyImapClient(
          // No copyUidValidity → no COPYUID in the MOVE response.
          searchResults: const {
            criteria: [99],
          },
        );
        final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
        await r.accounts.addAccount(_account, 'pw');

        const oldId = 'acc-1:INBOX:5';
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: oldId,
                accountId: 'acc-1',
                mailboxPath: 'Archive',
                uid: 5,
                receivedAt: DateTime(2024),
                messageId: const Value(messageId),
              ),
            );
        await r.db.into(r.db.pendingChanges).insert(
              PendingChangesCompanion.insert(
                accountId: 'acc-1',
                resourceType: 'Email',
                resourceId: oldId,
                changeType: 'move',
                payload: jsonEncode({
                  'uid': 5,
                  'mailboxPath': 'INBOX',
                  'dest': 'Archive',
                }),
                createdAt: DateTime.now(),
              ),
            );

        await r.emails.flushPendingChanges('acc-1', 'pw');

        expect(spy.lastSearchCriteria, criteria);
        expect(await emailIdAt(r.db, 'Archive', 99), oldId);
        final moved = await r.emails.getEmail(oldId);
        expect(moved!.uid, 99);
      },
    );

    group('Undo of a delete (#1048)', () {
      const oldId = 'acc-1:INBOX:5';
      const messageId = '<msg-1@example.com>';

      Future<void> seedInboxEmail(AppDatabase db) => db.into(db.emails).insert(
            EmailsCompanion.insert(
              id: oldId,
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 5,
              receivedAt: DateTime(2024),
              messageId: const Value(messageId),
            ),
          );

      Future<void> queueMove(
        AppDatabase db, {
        required int uid,
        required String src,
        required String dest,
        String resourceId = oldId,
      }) =>
          db.into(db.pendingChanges).insert(
                PendingChangesCompanion.insert(
                  accountId: 'acc-1',
                  resourceType: 'Email',
                  resourceId: resourceId,
                  changeType: 'move',
                  payload: jsonEncode({
                    'uid': uid,
                    'mailboxPath': src,
                    'dest': dest,
                    'messageId': messageId,
                  }),
                  createdAt: DateTime.now(),
                ),
              );

      test('a change cancelled after the flush snapshot is not applied',
          () async {
        final spy = SnoozeSpyImapClient();
        late final ({
          AppDatabase db,
          AccountRepositoryImpl accounts,
          EmailRepositoryImpl emails,
        }) r;
        var cancelled = false;
        r = _makeRepos(
          imapConnect: (_, __, ___) async {
            // Undo tapped while the flush is still connecting.
            cancelled = await r.emails.cancelPendingChange(oldId, 'move');
            return spy;
          },
        );
        await r.accounts.addAccount(_account, 'pw');
        await seedInboxEmail(r.db);
        await queueMove(r.db, uid: 5, src: 'INBOX', dest: 'Trash');

        await r.emails.flushPendingChanges('acc-1', 'pw');

        expect(cancelled, isTrue);
        expect(spy.moves, isEmpty);
      });

      test('a change being applied can no longer be cancelled', () async {
        bool? cancelled;
        late final ({
          AppDatabase db,
          AccountRepositoryImpl accounts,
          EmailRepositoryImpl emails,
        }) r;
        final spy = SnoozeSpyImapClient(
          copyUidValidity: 1,
          copyUidSourceToTarget: const {5: 42},
          // Undo tapped while the MOVE is on the wire.
          onUidMove: () async =>
              cancelled ??= await r.emails.cancelPendingChange(oldId, 'move'),
        );
        r = _makeRepos(imapConnect: (_, __, ___) async => spy);
        await r.accounts.addAccount(_account, 'pw');
        await seedInboxEmail(r.db);
        await queueMove(r.db, uid: 5, src: 'INBOX', dest: 'Trash');

        await r.emails.flushPendingChanges('acc-1', 'pw');

        // The cancel must fail so Undo enqueues a real reverse move.
        expect(cancelled, isFalse);
        expect(spy.moves, ['INBOX:5->Trash']);
        expect(await emailIdAt(r.db, 'Trash', 42), oldId);
      });

      test(
          'reverse move queued behind the original targets the re-keyed UID '
          'in the same flush', () async {
        // Delete while offline: the move to Trash failed once, so Undo could
        // not cancel it and queued the reverse move (still carrying the INBOX
        // UID) behind it.
        final spy = SnoozeSpyImapClient(
          copyUidValidity: 1,
          copyUidSourceToTarget: const {5: 42, 42: 7},
        );
        final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
        await r.accounts.addAccount(_account, 'pw');
        await seedInboxEmail(r.db);
        await r.emails.moveEmail(oldId, 'Trash');
        await (r.db.update(r.db.pendingChanges)
              ..where((t) => t.resourceId.equals(oldId)))
            .write(const PendingChangesCompanion(attempts: Value(1)));
        await r.emails.moveEmail(oldId, 'INBOX');

        await r.emails.flushPendingChanges('acc-1', 'pw');

        expect(spy.moves, ['INBOX:5->Trash', 'Trash:42->INBOX']);
        expect(await _unsettled(r.db), isEmpty);
        final restored =
            await r.emails.getEmail(await emailIdAt(r.db, 'INBOX', 7));
        expect(restored, isNotNull);
        expect(restored!.mailboxPath, 'INBOX');
      });

      test('move with a stale UID re-resolves it by Message-ID', () async {
        // The reverse move was queued with the pre-delete INBOX UID; on the
        // server the message sits in Trash under UID 205. The first MOVE is
        // an OK no-op without COPYUID.
        final spy = SnoozeSpyImapClient(
          copyUidValidity: 1,
          copyUidSourceToTarget: const {205: 7},
          searchResultsByMailbox: const {
            'Trash': [205],
          },
        );
        final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
        await r.accounts.addAccount(_account, 'pw');
        await seedInboxEmail(r.db);
        await queueMove(r.db, uid: 5, src: 'Trash', dest: 'INBOX');

        await r.emails.flushPendingChanges('acc-1', 'pw');

        expect(spy.moves, ['Trash:5->INBOX', 'Trash:205->INBOX']);
        expect(await _unsettled(r.db), isEmpty);
        expect(await emailIdAt(r.db, 'INBOX', 7), oldId);
      });

      test(
          'move already applied on the server is re-keyed to the destination '
          '(#1201)', () async {
        // An earlier attempt moved the message, but neither COPYUID nor the
        // first Message-ID search found it in the destination (e.g. Exchange
        // indexing lag). The retry must not report it as lost.
        var destSearches = 0;
        final spy = SnoozeSpyImapClient(
          onSearch: (mailbox, _) {
            if (mailbox != 'Deleted Items') return const [];
            destSearches++;
            return destSearches > 2 ? const [77] : const [];
          },
        );
        final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
        await r.accounts.addAccount(_account, 'pw');
        await seedInboxEmail(r.db);
        await queueMove(r.db, uid: 5, src: 'INBOX', dest: 'Deleted Items');

        await r.emails.flushPendingChanges('acc-1', 'pw');

        expect(spy.moves, ['INBOX:5->Deleted Items']);
        expect(await _unsettled(r.db), isEmpty);
        expect(await emailIdAt(r.db, 'Deleted Items', 77), oldId);
        final moved = await r.emails.getEmail(oldId);
        expect(moved, isNotNull);
        expect(moved!.mailboxPath, 'Deleted Items');
      });

      test('move found only by the angle-bracketed Message-ID is re-keyed',
          () async {
        final spy = SnoozeSpyImapClient(
          onSearch: (mailbox, criteria) =>
              mailbox == 'Trash' && criteria.contains('"<msg-1@example.com>"')
                  ? const [42]
                  : const [],
        );
        final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
        await r.accounts.addAccount(_account, 'pw');
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: oldId,
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 5,
                receivedAt: DateTime(2024),
                messageId: const Value('msg-1@example.com'),
              ),
            );
        await queueMove(r.db, uid: 5, src: 'INBOX', dest: 'Trash');

        await r.emails.flushPendingChanges('acc-1', 'pw');

        expect(spy.moves, ['INBOX:5->Trash']);
        expect(await _unsettled(r.db), isEmpty);
        expect(
          await r.emails.getEmail(await emailIdAt(r.db, 'Trash', 42)),
          isNotNull,
        );
      });

      // The message is in neither mailbox (e.g. purged from Trash by another
      // client): retrying can never succeed, so the change is marked failed —
      // not silently counted as applied — and the App Log gets a warning.
      test('move whose message is in neither mailbox fails with a warning',
          () async {
        final recorder = _PushStatusRecorder();
        final spy = SnoozeSpyImapClient(
          searchResultsByMailbox: const {},
        );
        final r = _makeRepos(
          imapConnect: (_, __, ___) async => spy,
          appLogger: AppLogger(recorder),
        );
        await r.accounts.addAccount(_account, 'pw');
        await seedInboxEmail(r.db);
        await queueMove(r.db, uid: 5, src: 'Trash', dest: 'INBOX');

        final applied = await r.emails.flushPendingChanges('acc-1', 'pw');

        expect(applied, 0);
        final change = (await r.db.select(r.db.pendingChanges).get()).single;
        expect(change.state, 'failed');
        expect(change.attempts, 1);
        expect(change.lastError, isNotNull);
        final warning = recorder.entries
            .singleWhere((e) => e.event == 'pending_change.message_gone');
        expect(warning.level, AppLogLevel.warn);
        // The row named no message any more (#1268): it is gone, and the
        // warning does not point at it.
        expect(await r.db.select(r.db.emails).get(), isEmpty);
        expect(warning.emailId, isNull);
        // The mail vanished from the list: the App Log says so.
        final removed = recorder.entries
            .singleWhere((e) => e.event == 'pending_change.local_row_removed');
        expect(removed.level, AppLogLevel.warn);
        expect(removed.emailId, isNull);
        expect(removed.mailboxPath, 'INBOX');
        expect(
          removed.message,
          contains('neither its source nor its destination folder'),
        );
        final data = jsonDecode(removed.dataJson!) as Map<String, dynamic>;
        expect(data['removedEmailId'], oldId);
        expect(data['messageId'], messageId);
        expect(data['changeType'], 'move');
      });
    });

    test(
      'move flush leaves undo_actions referencing the row as they are',
      () async {
        final spy = SnoozeSpyImapClient(
          copyUidValidity: 1,
          copyUidSourceToTarget: const {5: 42},
        );
        final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
        await r.accounts.addAccount(_account, 'pw');

        const oldId = 'acc-1:INBOX:5';
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: oldId,
                accountId: 'acc-1',
                mailboxPath: 'Archive',
                uid: 5,
                receivedAt: DateTime(2024),
              ),
            );
        await r.db.into(r.db.pendingChanges).insert(
              PendingChangesCompanion.insert(
                accountId: 'acc-1',
                resourceType: 'Email',
                resourceId: oldId,
                changeType: 'move',
                payload: jsonEncode({
                  'uid': 5,
                  'mailboxPath': 'INBOX',
                  'dest': 'Archive',
                }),
                createdAt: DateTime.now(),
              ),
            );
        // An undo entry created when the user did the move, referencing oldId
        // in both emailIds and originalEmails[].id.
        await r.db.into(r.db.undoActions).insert(
              UndoActionsCompanion.insert(
                id: 'undo-1',
                accountId: 'acc-1',
                dataJson: jsonEncode({
                  'id': 'undo-1',
                  'accountId': 'acc-1',
                  'type': 'move',
                  'emailIds': [oldId],
                  'sourceMailboxPath': 'INBOX',
                  'destinationMailboxPath': 'Archive',
                  'timestamp': DateTime(2024).toIso8601String(),
                  'originalEmails': [
                    {
                      'id': oldId,
                      'accountId': 'acc-1',
                      'mailboxPath': 'INBOX',
                      'uid': 5,
                      'receivedAt': DateTime(2024).toIso8601String(),
                      'from': [],
                      'to': [],
                      'cc': [],
                      'isSeen': false,
                      'isFlagged': false,
                      'hasAttachment': false,
                    },
                  ],
                }),
                createdAt: DateTime(2024),
              ),
            );

        await r.emails.flushPendingChanges('acc-1', 'pw');

        // The row keeps its id, so Undo still finds it.
        expect(await emailIdAt(r.db, 'Archive', 42), oldId);
        final stored = await r.db.select(r.db.undoActions).getSingle();
        final json = jsonDecode(stored.dataJson) as Map<String, dynamic>;
        expect(json['emailIds'], [oldId]);
        expect(
          (json['originalEmails'] as List).first as Map<String, dynamic>,
          containsPair('id', oldId),
        );
      },
    );

    test(
      'reconciliation skips rows with a pending move so they are not wiped',
      () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');

        const oldId = 'acc-1:INBOX:5';
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: oldId,
                accountId: 'acc-1',
                mailboxPath: 'Archive', // optimistically moved
                uid: 5,
                receivedAt: DateTime(2024),
              ),
            );
        await r.db.into(r.db.pendingChanges).insert(
              PendingChangesCompanion.insert(
                accountId: 'acc-1',
                resourceType: 'Email',
                resourceId: oldId,
                changeType: 'move',
                payload: jsonEncode({
                  'uid': 5,
                  'mailboxPath': 'INBOX',
                  'dest': 'Archive',
                }),
                createdAt: DateTime.now(),
              ),
            );

        // Run the deletion-reconciliation pass with a destination snapshot
        // that does NOT contain UID 5 — the row would be wiped without the
        // in-flight guard. serverMessageCount is non-zero so the empty-mailbox
        // guard doesn't short-circuit first; this genuinely exercises the
        // in-flight guard.
        await r.emails.reconcileDeletedImapForTest(
          'acc-1',
          'Archive',
          const [7],
          serverMessageCount: 1,
        );

        expect(await r.emails.getEmail(oldId), isNotNull);
      },
    );

    test(
      'reconciliation removes local rows when the server reports the mailbox '
      'is empty (EXISTS=0)',
      () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');

        // A cached INBOX message whose UID is no longer on the server — e.g.
        // it was deleted/moved to Trash by another account or client.
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:INBOX:5',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 5,
                receivedAt: DateTime(2024),
                srvMailboxPath: const Value('INBOX'),
                srvUid: const Value(5),
              ),
            );

        // Server authoritatively reports the mailbox is empty: SEARCH ALL
        // returned no UIDs AND SELECT reported EXISTS=0.
        await r.emails.reconcileDeletedImapForTest(
          'acc-1',
          'INBOX',
          const [],
          serverMessageCount: 0,
        );

        expect(
          await r.emails.getEmail('acc-1:INBOX:5'),
          isNull,
          reason: 'a remotely-emptied folder must clear locally',
        );
      },
    );

    test(
      'reconciliation keeps local rows when search returns nothing but the '
      'server still claims messages exist (suspicious response)',
      () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');

        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:INBOX:5',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 5,
                receivedAt: DateTime(2024),
                srvMailboxPath: const Value('INBOX'),
                srvUid: const Value(5),
              ),
            );

        // SEARCH ALL came back empty, but SELECT said EXISTS=3 — an incomplete
        // or buggy response. The cache must be preserved.
        await r.emails.reconcileDeletedImapForTest(
          'acc-1',
          'INBOX',
          const [],
          serverMessageCount: 3,
        );

        expect(await r.emails.getEmail('acc-1:INBOX:5'), isNotNull);
      },
    );
  });

  group('Snooze', () {
    test('snoozeEmail enqueues snooze change and updates local DB', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:5',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 5,
              receivedAt: DateTime(2024),
            ),
          );

      final until = DateTime(2026, 5, 10, 15);
      await r.emails.snoozeEmail('acc-1:5', until);

      final email = await r.emails.getEmail('acc-1:5');
      expect(email!.snoozedUntil, until);
      expect(email.mailboxPath, 'Snoozed');
      expect(email.snoozedFromMailboxPath, 'INBOX');

      // The Snoozed folder's create is its own queued op (phase 5b).
      final changes = await (r.db.select(r.db.pendingChanges)
            ..where((t) => t.resourceType.equals('Email')))
          .get();
      expect(changes, hasLength(1));
      expect(changes.first.changeType, 'snooze');
      expect(changes.first.payload, contains('2026-05-10T15:00:00.000'));
    });

    test('snoozeEmail on a missing email id does not throw (#866)', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      // The row can vanish between opening the snooze picker and confirming.
      // snoozeEmail must degrade to a no-op instead of crashing with
      // "Bad state: No element".
      await expectLater(
        r.emails.snoozeEmail('does-not-exist', DateTime(2026, 5, 10, 15)),
        completes,
      );

      final changes = await r.db.select(r.db.pendingChanges).get();
      expect(changes, isEmpty);
    });

    test('wakeUpEmails enqueues unsnooze for expired emails', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');
      // Seed Inbox mailbox
      await r.db.into(r.db.mailboxes).insert(
            MailboxesCompanion.insert(
              id: 'acc-1:INBOX',
              accountId: 'acc-1',
              path: 'INBOX',
              name: 'Inbox',
              role: const Value('inbox'),
            ),
          );

      final past = DateTime.now().subtract(const Duration(hours: 1));
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:5',
              accountId: 'acc-1',
              mailboxPath: 'Snoozed',
              uid: 5,
              receivedAt: DateTime(2024),
              snoozedUntil: Value(past),
              snoozedFromMailboxPath: const Value('INBOX'),
            ),
          );

      final count = await r.emails.wakeUpEmails('acc-1');
      expect(count, 1);

      final email = await r.emails.getEmail('acc-1:5');
      expect(email!.snoozedUntil, isNull);
      expect(email.mailboxPath, 'INBOX');

      final changes = await r.db.select(r.db.pendingChanges).get();
      expect(changes, hasLength(1));
      expect(changes.first.changeType, 'unsnooze');
    });

    // A JMAP move used to rewrite only `mailboxPath`, so a snoozed mail the
    // user filed by hand kept `snoozedUntil` and the wake-up pulled it back to
    // the Inbox from wherever it now lived — even out of Trash.
    test('moving a snoozed JMAP mail ends the snooze; wake-up leaves it put',
        () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.db.into(r.db.mailboxes).insert(
            MailboxesCompanion.insert(
              id: 'jmap-1:mbx-inbox',
              accountId: 'jmap-1',
              path: 'mbx-inbox',
              name: 'Inbox',
              role: const Value('inbox'),
            ),
          );
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'jmap-1:e1',
              accountId: 'jmap-1',
              mailboxPath: 'mbx-inbox',
              uid: 0,
              receivedAt: DateTime(2024),
              srvJmapId: const Value('e1'),
            ),
          );

      // Snoozed until a moment that has passed by the time wake-up runs.
      await r.emails.snoozeEmail(
        'jmap-1:e1',
        DateTime.now().subtract(const Duration(minutes: 1)),
      );
      await r.emails.moveEmail('jmap-1:e1', 'mbx-archive');

      final moved = await r.emails.getEmail('jmap-1:e1');
      expect(moved!.mailboxPath, 'mbx-archive');
      expect(moved.snoozedUntil, isNull);
      expect(moved.snoozedFromMailboxPath, isNull);
      // The flush must also drop the server-side `snz:` keyword, or the next
      // sync reads the snooze back.
      final move = await (r.db.select(r.db.pendingChanges)
            ..where((t) => t.changeType.equals('move')))
          .getSingle();
      expect(
        (jsonDecode(move.payload) as Map<String, dynamic>)['clearSnooze'],
        isTrue,
      );

      expect(await r.emails.wakeUpEmails('jmap-1'), 0);

      final after = await r.emails.getEmail('jmap-1:e1');
      expect(after!.mailboxPath, 'mbx-archive');
      expect(await _changeTypes(r.db), isNot(contains('unsnooze')));
    });

    test('moving a mail that is not snoozed does not ask to clear a snooze',
        () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'jmap-1:e1',
              accountId: 'jmap-1',
              mailboxPath: 'mbx-inbox',
              uid: 0,
              receivedAt: DateTime(2024),
              srvJmapId: const Value('e1'),
            ),
          );

      await r.emails.moveEmail('jmap-1:e1', 'mbx-archive');

      final move = await r.db.select(r.db.pendingChanges).getSingle();
      expect(jsonDecode(move.payload), isNot(contains('clearSnooze')));
    });

    // Defensive: a row whose expired snooze survived outside the Snoozed
    // folder (another client filed it, sync read a stale `snz:` keyword back)
    // must not be yanked to the Inbox.
    test('wakeUpEmails leaves an expired snooze outside Snoozed in place',
        () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.db.into(r.db.mailboxes).insert(
            MailboxesCompanion.insert(
              id: 'jmap-1:mbx-snoozed',
              accountId: 'jmap-1',
              path: 'mbx-snoozed',
              name: 'Snoozed',
              role: const Value('snoozed'),
            ),
          );
      final past = DateTime.now().subtract(const Duration(hours: 1));
      for (final (id, path) in const [
        ('jmap-1:filed', 'mbx-trash'),
        ('jmap-1:waiting', 'mbx-snoozed'),
      ]) {
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: id,
                accountId: 'jmap-1',
                mailboxPath: path,
                uid: 0,
                receivedAt: DateTime(2024),
                snoozedUntil: Value(past),
                srvJmapId: Value(id.substring('jmap-1:'.length)),
              ),
            );
      }

      expect(await r.emails.wakeUpEmails('jmap-1'), 1);

      final filed = await r.emails.getEmail('jmap-1:filed');
      expect(filed!.mailboxPath, 'mbx-trash');
      expect(filed.snoozedUntil, isNull);
      final waiting = await r.emails.getEmail('jmap-1:waiting');
      expect(waiting!.mailboxPath, 'INBOX');
      // The stale `snz:` keyword is stripped on the server too, so sync
      // stops reading the snooze back.
      Future<List<(String, String)>> changes() async =>
          (await r.db.select(r.db.pendingChanges).get())
              .map((c) => (c.resourceId, c.changeType))
              .toList();
      expect(
        await changes(),
        unorderedEquals([
          ('jmap-1:filed', 'clear_snooze'),
          ('jmap-1:waiting', 'unsnooze'),
        ]),
      );

      // Sync reads the keyword back before the cleanup flushed: waking again
      // must not queue a second cleanup.
      await (r.db.update(r.db.emails)
            ..where((t) => t.id.equals('jmap-1:filed')))
          .write(EmailsCompanion(snoozedUntil: Value(past)));
      expect(await r.emails.wakeUpEmails('jmap-1'), 0);
      expect(await changes(), hasLength(2));
    });

    // Both a move out of Snoozed and the wake-up's keyword-only cleanup must
    // drop the server-side `snz:` keyword in the same Email/set.
    for (final (changeType, payload, expected) in [
      (
        'move',
        {'src': 'mbx-snoozed', 'dest': 'mbx-archive', 'clearSnooze': true},
        {
          'mailboxIds': {'mbx-archive': true},
          'keywords/snz:20260510T150000.000': null,
        },
      ),
      (
        'clear_snooze',
        {'uid': 0, 'mailboxPath': 'mbx-archive'},
        {'keywords/snz:20260510T150000.000': null},
      ),
    ]) {
      test('JMAP $changeType flush removes the snz: keywords', () async {
        final requests = <Map<String, dynamic>>[];
        final r = _makeRepos(
          httpClient: _mockJmapEmails(
            requests: requests,
            apiResponses: [
              _snzKeywordsGet(),
              _emailSetOk(),
            ],
          ),
        );
        await r.accounts.addAccount(_jmapAccount, 'pw');
        await r.db.into(r.db.pendingChanges).insert(
              PendingChangesCompanion.insert(
                accountId: 'jmap-1',
                resourceType: 'Email',
                resourceId: 'jmap-1:e1',
                changeType: changeType,
                payload: jsonEncode({...payload, 'jmapId': 'e1'}),
                createdAt: DateTime.now(),
              ),
            );

        await r.emails.flushPendingChanges('jmap-1', 'pw');

        expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);
        expect(_emailSetUpdate(requests.last, 'e1'), expected);
      });
    }

    for (final (changeType, payload, expected) in [
      (
        'move',
        {
          'uid': 5,
          'mailboxPath': 'Snoozed',
          'dest': 'Archive',
          'clearSnooze': true,
        },
        [
          'store remove 5 snz:20260510T150000.000',
          'move Snoozed:5->Archive',
        ],
      ),
      (
        'clear_snooze',
        {'uid': 5, 'mailboxPath': 'Snoozed'},
        ['store remove 5 snz:20260510T150000.000'],
      ),
    ]) {
      test('IMAP $changeType flush removes the snz: flags (before any MOVE)',
          () async {
        final spy = SnoozeSpyImapClient(
          messageFlags: const [r'\Seen', 'snz:20260510T150000.000'],
        );
        final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
        await r.accounts.addAccount(_account, 'pw');
        await r.db.into(r.db.pendingChanges).insert(
              PendingChangesCompanion.insert(
                accountId: 'acc-1',
                resourceType: 'Email',
                resourceId: 'acc-1:Snoozed:5',
                changeType: changeType,
                payload: jsonEncode(payload),
                createdAt: DateTime.now(),
              ),
            );

        await r.emails.flushPendingChanges('acc-1', 'pw');

        expect(spy.calls, expected);
        expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);
      });
    }

    test('IMAP move retried by Message-ID strips the flags on the found UID',
        () async {
      // The first MOVE is an OK no-op on a stale UID (#1048); the retry must
      // strip the snooze from the message it actually moves.
      final spy = SnoozeSpyImapClient(
        copyUidValidity: 1,
        copyUidSourceToTarget: const {205: 7},
        searchResultsByMailbox: const {
          'Snoozed': [205],
        },
        messageFlags: const ['snz:20260510T150000.000'],
      );
      final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:Snoozed:5',
              accountId: 'acc-1',
              mailboxPath: 'Snoozed',
              uid: 5,
              receivedAt: DateTime(2024),
              messageId: const Value('<m1@example.com>'),
              srvMailboxPath: const Value('Snoozed'),
              srvUid: const Value(5),
            ),
          );
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'Email',
              resourceId: 'acc-1:Snoozed:5',
              changeType: 'move',
              payload: jsonEncode({
                'uid': 5,
                'mailboxPath': 'Snoozed',
                'dest': 'Archive',
                'messageId': '<m1@example.com>',
                'clearSnooze': true,
              }),
              createdAt: DateTime.now(),
            ),
          );

      await r.emails.flushPendingChanges('acc-1', 'pw');

      expect(spy.calls, [
        'store remove 5 snz:20260510T150000.000',
        'move Snoozed:5->Archive',
        'store remove 205 snz:20260510T150000.000',
        'move Snoozed:205->Archive',
      ]);
      expect(await unsettledChanges(r.db), isEmpty);
    });

    Future<void> insertInboxMove(
      AppDatabase db,
      int uid, {
      String dest = 'Trash',
    }) async {
      await db.into(db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:INBOX:$uid',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: uid,
              receivedAt: DateTime(2024),
              messageId: Value('<m$uid@example.com>'),
            ),
          );
      await db.into(db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'Email',
              resourceId: 'acc-1:INBOX:$uid',
              changeType: 'move',
              payload: jsonEncode({
                'uid': uid,
                'mailboxPath': 'INBOX',
                'dest': dest,
                'messageId': '<m$uid@example.com>',
              }),
              createdAt: DateTime.now(),
            ),
          );
    }

    // Another client already deleted the message: the MOVE is an OK no-op and
    // the Message-ID is in neither mailbox. Retrying can never succeed, so the
    // change is marked failed instead of re-running ~6 commands on every sync.
    test('IMAP move of a message gone from both mailboxes is marked failed',
        () async {
      final spy = SnoozeSpyImapClient(searchResultsByMailbox: const {});
      final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
      await r.accounts.addAccount(_account, 'pw');
      await insertInboxMove(r.db, 9080);

      final applied = await r.emails.flushPendingChanges('acc-1', 'pw');

      expect(applied, 0);
      expect(spy.calls, ['move INBOX:9080->Trash']);
      final change = await r.db.select(r.db.pendingChanges).getSingle();
      expect(change.state, 'failed');
      expect(change.lastError, contains('in neither mailbox'));

      // Not flushed again on the next sync.
      spy.calls.clear();
      expect(await r.emails.flushPendingChanges('acc-1', 'pw'), 0);
      expect(spy.calls, isEmpty);
    });

    // The snooze ended while this device was off, and another client filed
    // the mail away from Snoozed meanwhile. The wake-up, queued from the
    // stale row, finds it in neither folder: moot, not a failed change the
    // user has to Discard.
    group('IMAP wake-up of a mail gone from Snoozed and the Inbox', () {
      const snoozedId = 'acc-1:Snoozed:74';

      Future<
          ({
            AppDatabase db,
            AccountRepositoryImpl accounts,
            EmailRepositoryImpl emails
          })> wakeGoneMail({
        required SnoozeSpyImapClient spy,
        AppLogger? appLogger,
      }) async {
        final r = _makeRepos(
          imapConnect: (_, __, ___) async => spy,
          appLogger: appLogger,
        );
        await r.accounts.addAccount(_account, 'pw');
        await r.db.into(r.db.mailboxes).insert(
              MailboxesCompanion.insert(
                id: 'acc-1:INBOX',
                accountId: 'acc-1',
                path: 'INBOX',
                name: 'Inbox',
                role: const Value('inbox'),
              ),
            );
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: snoozedId,
                accountId: 'acc-1',
                mailboxPath: 'Snoozed',
                uid: 74,
                receivedAt: DateTime(2024),
                subject: const Value('Ballet'),
                messageId: const Value('<m74@example.com>'),
                snoozedUntil: Value(
                  DateTime.now().subtract(const Duration(days: 2)),
                ),
                snoozedFromMailboxPath: const Value('INBOX'),
              ),
            );
        expect(await r.emails.wakeUpEmails('acc-1'), 1);
        return r;
      }

      test('is dropped as done, with an info entry', () async {
        final recorder = _PushStatusRecorder();
        final spy = SnoozeSpyImapClient(searchResultsByMailbox: const {});
        final r = await wakeGoneMail(spy: spy, appLogger: AppLogger(recorder));

        final applied = await r.emails.flushPendingChanges('acc-1', 'pw');

        expect(applied, 1);
        expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);
        // The stale row is gone; sync shows the mail where it is now.
        expect(await r.db.select(r.db.emails).get(), isEmpty);
        final moot = recorder.entries
            .singleWhere((e) => e.event == 'pending_change.unsnooze_moot');
        expect(moot.level, AppLogLevel.info);
        expect(moot.message, contains('"Ballet"'));
        expect(moot.emailId, isNull);
        expect(
          recorder.entries
              .where((e) => e.event == 'pending_change.message_gone'),
          isEmpty,
        );
        // One info entry, no warning about the row leaving the list.
        expect(moot.message, contains('removed it from this device'));
        expect(
          recorder.entries.where((e) => e.level == AppLogLevel.warn),
          isEmpty,
        );
        final mootData = jsonDecode(moot.dataJson!) as Map<String, dynamic>;
        expect(mootData['removedEmailId'], snoozedId);

        // Nothing left to flush or to wake.
        spy.calls.clear();
        expect(await r.emails.flushPendingChanges('acc-1', 'pw'), 0);
        expect(spy.calls, isEmpty);
        expect(await r.emails.wakeUpEmails('acc-1'), 0);
      });

      test('takes a read mark queued behind it along', () async {
        final recorder = _PushStatusRecorder();
        final spy = SnoozeSpyImapClient(searchResultsByMailbox: const {});
        final r = await wakeGoneMail(spy: spy, appLogger: AppLogger(recorder));
        await r.emails.setFlag(snoozedId, seen: true);
        final readMark = (await r.db.select(r.db.pendingChanges).get())
            .singleWhere((c) => c.changeType == 'flag_seen');

        await r.emails.flushPendingChanges('acc-1', 'pw');

        // Not sent to the INBOX UID the mail never got.
        expect(spy.calls.where((c) => c.startsWith('store add')), isEmpty);
        expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);
        expect(await r.db.select(r.db.emails).get(), isEmpty);
        final moot = recorder.entries
            .singleWhere((e) => e.event == 'pending_change.unsnooze_moot');
        final data = jsonDecode(moot.dataJson!) as Map<String, dynamic>;
        expect(data['droppedChangeIds'], [readMark.id]);
      });

      test('drops nothing when a move is queued behind a read mark', () async {
        final recorder = _PushStatusRecorder();
        final spy = SnoozeSpyImapClient(searchResultsByMailbox: const {});
        final r = await wakeGoneMail(spy: spy, appLogger: AppLogger(recorder));
        await r.emails.setFlag(snoozedId, seen: true);
        await r.emails.moveEmail(snoozedId, 'Archive');

        await r.emails.flushPendingChanges('acc-1', 'pw');

        final changes = await r.db.select(r.db.pendingChanges).get();
        expect(
          changes.map((c) => c.changeType),
          containsAll(['unsnooze', 'flag_seen', 'move']),
        );
        expect(
          changes.singleWhere((c) => c.changeType == 'unsnooze').state,
          'failed',
        );
        expect(
          recorder.entries
              .where((e) => e.event == 'pending_change.unsnooze_moot'),
          isEmpty,
        );
      });

      test('still fails when the user moved the woken mail since', () async {
        final recorder = _PushStatusRecorder();
        final spy = SnoozeSpyImapClient(searchResultsByMailbox: const {});
        final r = await wakeGoneMail(spy: spy, appLogger: AppLogger(recorder));
        await r.emails.moveEmail(snoozedId, 'Archive');

        await r.emails.flushPendingChanges('acc-1', 'pw');

        final changes = await r.db.select(r.db.pendingChanges).get();
        final unsnooze = changes.singleWhere((c) => c.changeType == 'unsnooze');
        expect(unsnooze.state, 'failed');
        expect(unsnooze.lastError, contains('in neither mailbox'));
        final move = changes.singleWhere((c) => c.changeType == 'move');
        expect(move.state, 'failed');
        expect(
          recorder.entries
              .where((e) => e.event == 'pending_change.unsnooze_moot'),
          isEmpty,
        );
      });
    });

    test('IMAP move whose MOVE had no effect on a present message is retried',
        () async {
      final spy = SnoozeSpyImapClient(
        searchResultsByMailbox: const {
          'INBOX': [9080],
        },
      );
      final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
      await r.accounts.addAccount(_account, 'pw');
      await insertInboxMove(r.db, 9080);

      await r.emails.flushPendingChanges('acc-1', 'pw');

      final pending = await r.db.select(r.db.pendingChanges).getSingle();
      expect(pending.attempts, 1);
      expect(pending.lastError, contains('still in INBOX'));
    });

    // The connection dropped mid-flush (e.g. a network switch on mobile).
    // Every further command would fail only after a response timeout, so the
    // flush must stop and leave the remaining changes for the next sync.
    for (final (name, makeError) in <(String, Object Function())>[
      (
        'socket error',
        () => const SocketException('Software caused connection abort'),
      ),
      ('closed socket', () => StateError('Cannot add event after closing')),
      (
        'response timeout',
        () => imap.ImapException(imap.ImapClient(), 'timeout'),
      ),
    ]) {
      test('IMAP flush stops at a lost connection ($name)', () async {
        var moves = 0;
        final spy = SnoozeSpyImapClient(
          copyUidValidity: 1,
          copyUidSourceToTarget: const {1: 11},
          onUidMove: () async {
            if (++moves == 2) throw makeError();
          },
        );
        final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
        await r.accounts.addAccount(_account, 'pw');
        for (final uid in [1, 2, 3, 4]) {
          await insertInboxMove(r.db, uid);
        }

        final applied = await r.emails.flushPendingChanges('acc-1', 'pw');

        expect(applied, 1);
        expect(moves, 2, reason: 'no command after the connection was lost');
        final pending = (await (r.db.select(r.db.pendingChanges)
                  ..orderBy([(t) => OrderingTerm.asc(t.id)]))
                .get())
            .where((p) => p.state != 'acked');
        expect(pending.map((p) => p.resourceId), [
          'acc-1:INBOX:2',
          'acc-1:INBOX:3',
          'acc-1:INBOX:4',
        ]);
        expect(pending.map((p) => p.attempts), [1, 0, 0]);
      });
    }

    Future<List<PendingChangeRow>> pendingInOrder(AppDatabase db) =>
        (db.select(db.pendingChanges)..orderBy([(t) => OrderingTerm.asc(t.id)]))
            .get();

    // #1224: a failed connect never reached the server, so it must not use
    // up an attempt — after _maxChangeAttempts offline syncs the user's
    // queued actions were silently dropped.
    test('IMAP flush with a failed connect leaves attempts untouched',
        () async {
      final r = _makeRepos(
        imapConnect: (_, __, ___) async =>
            throw const SocketException('Network is unreachable'),
      );
      await r.accounts.addAccount(_account, 'pw');
      await insertInboxMove(r.db, 1);

      for (var i = 0; i < 6; i++) {
        expect(await r.emails.flushPendingChanges('acc-1', 'pw'), 0);
      }

      final pending = await r.db.select(r.db.pendingChanges).getSingle();
      expect(pending.attempts, 0);
      expect(pending.lastError, isNull);
    });

    group('batched moves (#1224)', () {
      test('consecutive moves with one source and target share a UID MOVE',
          () async {
        final spy = _uidPlusSpy(
          copyUidSourceToTarget: const {1: 11, 2: 12, 3: 13},
        );
        final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
        await r.accounts.addAccount(_account, 'pw');
        for (final uid in [1, 2, 3]) {
          await insertInboxMove(r.db, uid);
        }

        expect(await r.emails.flushPendingChanges('acc-1', 'pw'), 3);

        expect(spy.calls, ['move INBOX:1,2,3->Trash']);
        expect(spy.selects, ['INBOX']);
        expect(await _unsettled(r.db), isEmpty);
        for (final (oldUid, newUid) in [(1, 11), (2, 12), (3, 13)]) {
          // The row keeps its id and records the mail's new UID.
          expect(await emailIdAt(r.db, 'Trash', newUid), 'acc-1:INBOX:$oldUid');
        }
      });

      test('a row the COPYUID does not map is applied on its own', () async {
        final spy = _uidPlusSpy(
          copyUidSourceToTarget: const {1: 11, 3: 13},
          searchResultsByMailbox: const {
            'Trash': [12],
          },
        );
        final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
        await r.accounts.addAccount(_account, 'pw');
        for (final uid in [1, 2, 3]) {
          await insertInboxMove(r.db, uid);
        }

        expect(await r.emails.flushPendingChanges('acc-1', 'pw'), 3);

        expect(spy.calls, [
          'move INBOX:1,2,3->Trash',
          'move INBOX:2->Trash',
        ]);
        expect(await _unsettled(r.db), isEmpty);
        expect(
          await r.emails.getEmail(await emailIdAt(r.db, 'Trash', 12)),
          isNotNull,
        );
      });

      test('a batch never jumps over a change in between, or mixes targets',
          () async {
        final spy = _uidPlusSpy(
          copyUidSourceToTarget: const {1: 11, 2: 12, 3: 13, 4: 14},
        );
        final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
        await r.accounts.addAccount(_account, 'pw');
        await insertInboxMove(r.db, 1);
        await r.db.into(r.db.pendingChanges).insert(
              PendingChangesCompanion.insert(
                accountId: 'acc-1',
                resourceType: 'Email',
                resourceId: 'acc-1:INBOX:9',
                changeType: 'add_keywords',
                payload: jsonEncode({
                  'uid': 9,
                  'mailboxPath': 'INBOX',
                  'keywords': ['k'],
                }),
                createdAt: DateTime.now(),
              ),
            );
        await insertInboxMove(r.db, 2);
        await insertInboxMove(r.db, 3, dest: 'Archive');
        await insertInboxMove(r.db, 4, dest: 'Archive');

        expect(await r.emails.flushPendingChanges('acc-1', 'pw'), 5);

        expect(spy.calls, [
          'move INBOX:1->Trash',
          'store add 9 k',
          'move INBOX:2->Trash',
          'move INBOX:3,4->Archive',
        ]);
      });

      test('a connection lost on the batch MOVE stops the flush', () async {
        final spy = _uidPlusSpy(
          onUidMove: () async =>
              throw const SocketException('Software caused connection abort'),
        );
        final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
        await r.accounts.addAccount(_account, 'pw');
        for (final uid in [1, 2]) {
          await insertInboxMove(r.db, uid);
        }
        await insertInboxMove(r.db, 3, dest: 'Archive');

        expect(await r.emails.flushPendingChanges('acc-1', 'pw'), 0);

        final pending = await pendingInOrder(r.db);
        expect(pending.map((p) => p.attempts), [1, 1, 0]);
      });

      test('without UIDPLUS, moves are not batched', () async {
        final spy = SnoozeSpyImapClient(
          copyUidValidity: 1,
          copyUidSourceToTarget: const {1: 11, 2: 12},
        );
        final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
        await r.accounts.addAccount(_account, 'pw');
        await insertInboxMove(r.db, 1);
        await insertInboxMove(r.db, 2);

        expect(await r.emails.flushPendingChanges('acc-1', 'pw'), 2);
        expect(spy.calls, ['move INBOX:1->Trash', 'move INBOX:2->Trash']);
      });

      // A row the batch already moved is done, even when the connection drops
      // on a later row's fallback; rows not reached get their claim back.
      test('a connection lost on a fallback row keeps the batch result',
          () async {
        var moves = 0;
        final spy = _uidPlusSpy(
          copyUidSourceToTarget: const {1: 11},
          onUidMove: () async {
            if (++moves == 2) {
              throw const SocketException('Software caused connection abort');
            }
          },
        );
        final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
        await r.accounts.addAccount(_account, 'pw');
        for (final uid in [1, 2, 3]) {
          await insertInboxMove(r.db, uid);
        }

        expect(await r.emails.flushPendingChanges('acc-1', 'pw'), 1);

        expect(
          await r.emails.getEmail(await emailIdAt(r.db, 'Trash', 11)),
          isNotNull,
        );
        final pending = [
          for (final p in await pendingInOrder(r.db))
            if (p.state != 'acked') p,
        ];
        expect(pending.map((p) => p.resourceId), [
          'acc-1:INBOX:2',
          'acc-1:INBOX:3',
        ]);
        expect(pending.map((p) => p.attempts), [1, 0]);
      });

      // Nothing reached the server: the claims are given back, so a dropped
      // connection costs no attempts and Undo can still cancel.
      test('a connection lost before the batch MOVE charges no attempt',
          () async {
        final spy = _SelectFailsImapClient(
          const SocketException('Software caused connection abort'),
        )..serverInfo.capabilities = const [imap.Capability('UIDPLUS')];
        final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
        await r.accounts.addAccount(_account, 'pw');
        await insertInboxMove(r.db, 1);
        await insertInboxMove(r.db, 2);

        expect(await r.emails.flushPendingChanges('acc-1', 'pw'), 0);

        expect(spy.calls, isEmpty);
        final pending = await pendingInOrder(r.db);
        expect(pending.map((p) => p.attempts), [0, 0]);
        expect(
          await r.emails.cancelPendingChange('acc-1:INBOX:1', 'move'),
          isTrue,
        );
      });
    });

    // #1224: with UIDPLUS, a MOVE without COPYUID moved nothing. The source
    // (still selected) is searched first, without a SELECT round trip.
    group('MOVE that visibly moved nothing (UIDPLUS, no COPYUID)', () {
      test('a vanished message fails with one SELECT less', () async {
        final spy = _uidPlusSpy();
        final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
        await r.accounts.addAccount(_account, 'pw');
        await insertInboxMove(r.db, 9080);

        await r.emails.flushPendingChanges('acc-1', 'pw');

        expect(spy.calls, ['move INBOX:9080->Trash']);
        // INBOX for the MOVE, Trash to check an earlier attempt's MOVE did
        // not land there — no SELECT INBOX again for the source search.
        expect(spy.selects, ['INBOX', 'Trash']);
        expect(
          (await r.db.select(r.db.pendingChanges).getSingle()).state,
          'failed',
        );
      });

      test('a stale UID is re-found in the source and moved', () async {
        final spy = _uidPlusSpy(
          searchResultsByMailbox: const {
            'INBOX': [205],
          },
          copyUidSourceToTarget: const {205: 7},
        );
        final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
        await r.accounts.addAccount(_account, 'pw');
        await insertInboxMove(r.db, 5);

        expect(await r.emails.flushPendingChanges('acc-1', 'pw'), 1);

        expect(spy.calls, [
          'move INBOX:5->Trash',
          'move INBOX:205->Trash',
        ]);
        // The source search needs no SELECT; the destination is checked
        // before moving another copy.
        expect(spy.selects, ['INBOX', 'Trash', 'INBOX']);
        expect(
          await r.emails.getEmail(await emailIdAt(r.db, 'Trash', 7)),
          isNotNull,
        );
      });

      test('a message an earlier attempt already moved is re-keyed', () async {
        final spy = _uidPlusSpy(
          searchResultsByMailbox: const {
            'Trash': [77],
          },
        );
        final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
        await r.accounts.addAccount(_account, 'pw');
        await insertInboxMove(r.db, 5);

        expect(await r.emails.flushPendingChanges('acc-1', 'pw'), 1);

        expect(await _unsettled(r.db), isEmpty);
        expect(
          await r.emails.getEmail(await emailIdAt(r.db, 'Trash', 77)),
          isNotNull,
        );
      });
    });

    // #1224: whatever the error's wording, a client that reports itself
    // disconnected ends the flush.
    test('IMAP flush stops when the client reports it is disconnected',
        () async {
      var moves = 0;
      late final SnoozeSpyImapClient spy;
      spy = SnoozeSpyImapClient(
        onUidMove: () async {
          moves++;
          spy.fakeConnected = false;
          throw Exception('write failed');
        },
      );
      final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
      await r.accounts.addAccount(_account, 'pw');
      await insertInboxMove(r.db, 1);
      await insertInboxMove(r.db, 2, dest: 'Archive');

      await r.emails.flushPendingChanges('acc-1', 'pw');

      expect(moves, 1);
      final pending = await pendingInOrder(r.db);
      expect(pending.map((p) => p.attempts), [1, 0]);
    });

    // A connection lost during the source Message-ID search — the one that
    // decides "gone" — must not read as "no match" (which would drop the
    // change); the flush stops instead.
    test('IMAP flush keeps a move whose Message-ID search lost the connection',
        () async {
      final spy = _SearchFailsImapClient(
        StateError('Cannot add event after closing'),
        failIn: 'INBOX',
      );
      final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
      await r.accounts.addAccount(_account, 'pw');
      await insertInboxMove(r.db, 9080);
      await insertInboxMove(r.db, 9079);

      final applied = await r.emails.flushPendingChanges('acc-1', 'pw');

      expect(applied, 0);
      expect(spy.calls, ['move INBOX:9080->Trash']);
      final pending = await (r.db.select(r.db.pendingChanges)
            ..orderBy([(t) => OrderingTerm.asc(t.id)]))
          .get();
      expect(pending.map((p) => p.attempts), [1, 0]);
    });

    // A source search that fails for another reason (NO/BAD, UNAVAILABLE…)
    // is not proof the message is gone: the move is retried, and the flush
    // carries on with the next change on the still-healthy connection.
    test('IMAP move whose source Message-ID search failed is retried',
        () async {
      final spy = _SearchFailsImapClient(
        imap.ImapException(imap.ImapClient(), 'SEARCH failed [UNAVAILABLE]'),
        failIn: 'INBOX',
      );
      final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
      await r.accounts.addAccount(_account, 'pw');
      await insertInboxMove(r.db, 9080);
      await insertInboxMove(r.db, 9079);

      final applied = await r.emails.flushPendingChanges('acc-1', 'pw');

      expect(applied, 0);
      expect(spy.calls, [
        'move INBOX:9080->Trash',
        'move INBOX:9079->Trash',
      ]);
      final pending = await (r.db.select(r.db.pendingChanges)
            ..orderBy([(t) => OrderingTerm.asc(t.id)]))
          .get();
      expect(pending.map((p) => p.attempts), [1, 1]);
      expect(pending.first.lastError, contains('search in INBOX failed'));
    });

    // Undo re-snoozing a row rebuilt from its snapshot queues the snooze with
    // a UID that no longer exists: STORE + MOVE are OK no-ops, so the flush
    // must re-find the message by Message-ID instead of dropping the change.
    test('IMAP snooze with a stale UID re-finds the message by Message-ID',
        () async {
      final spy = SnoozeSpyImapClient(
        copyUidValidity: 1,
        copyUidSourceToTarget: const {300: 9},
        searchResultsByMailbox: const {
          'Archive': [300],
        },
      );
      final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:Archive:5',
              accountId: 'acc-1',
              mailboxPath: 'Archive',
              uid: 5,
              receivedAt: DateTime(2024),
              messageId: const Value('<m1@example.com>'),
              srvMailboxPath: const Value('Archive'),
              srvUid: const Value(5),
            ),
          );

      await r.emails.snoozeEmail('acc-1:Archive:5', DateTime(2030));
      final snooze = await (r.db.select(r.db.pendingChanges)
            ..where((t) => t.resourceType.equals('Email')))
          .getSingle();
      expect(
        (jsonDecode(snooze.payload) as Map<String, dynamic>)['messageId'],
        '<m1@example.com>',
      );
      await r.emails.flushPendingChanges('acc-1', 'pw');

      expect(spy.calls, [
        'store add 5 snz:20300101T000000.000',
        'move Archive:5->Snoozed',
        'store add 300 snz:20300101T000000.000',
        'move Archive:300->Snoozed',
      ]);
      expect(await unsettledChanges(r.db), isEmpty);
      final snoozed =
          await r.emails.getEmail(await emailIdAt(r.db, 'Snoozed', 9));
      expect(snoozed!.snoozedUntil, DateTime(2030));
    });

    test('IMAP snooze already applied on the server is re-keyed (#1201)',
        () async {
      var destSearches = 0;
      final spy = SnoozeSpyImapClient(
        onSearch: (mailbox, _) {
          if (mailbox != 'Snoozed') return const [];
          destSearches++;
          return destSearches > 2 ? const [9] : const [];
        },
      );
      final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:Archive:5',
              accountId: 'acc-1',
              mailboxPath: 'Archive',
              uid: 5,
              receivedAt: DateTime(2024),
              messageId: const Value('<m1@example.com>'),
              srvMailboxPath: const Value('Archive'),
              srvUid: const Value(5),
            ),
          );

      await r.emails.snoozeEmail('acc-1:Archive:5', DateTime(2030));
      await r.emails.flushPendingChanges('acc-1', 'pw');

      expect(spy.calls, [
        'store add 5 snz:20300101T000000.000',
        'move Archive:5->Snoozed',
        'store add 9 snz:20300101T000000.000',
      ]);
      expect(await unsettledChanges(r.db), isEmpty);
      final snoozed =
          await r.emails.getEmail(await emailIdAt(r.db, 'Snoozed', 9));
      expect(snoozed!.snoozedUntil, DateTime(2030));
    });

    test('snoozing again drops a queued snz: keyword cleanup', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'jmap-1:e1',
              accountId: 'jmap-1',
              mailboxPath: 'mbx-archive',
              uid: 0,
              receivedAt: DateTime(2024),
              snoozedUntil: Value(
                DateTime.now().subtract(const Duration(hours: 1)),
              ),
              srvJmapId: const Value('e1'),
            ),
          );
      await r.emails.wakeUpEmails('jmap-1');
      expect(await _changeTypes(r.db), ['clear_snooze']);

      await r.emails.snoozeEmail('jmap-1:e1', DateTime(2030));

      // The cleanup would otherwise strip the keyword this snooze adds. No
      // Snoozed folder is known yet: its creation is queued first.
      expect(await _changeTypes(r.db), ['create_mailbox', 'snooze']);
    });

    test('IMAP clear_snooze on a vanished message logs a warning', () async {
      final recorder = _PushStatusRecorder();
      final spy = SnoozeSpyImapClient(messagesMissing: true);
      final r = _makeRepos(
        imapConnect: (_, __, ___) async => spy,
        appLogger: AppLogger(recorder),
      );
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'Email',
              resourceId: 'acc-1:Archive:5',
              changeType: 'clear_snooze',
              payload: jsonEncode({'uid': 5, 'mailboxPath': 'Archive'}),
              createdAt: DateTime.now(),
            ),
          );

      await r.emails.flushPendingChanges('acc-1', 'pw');

      expect(spy.calls, isEmpty);
      final warning = recorder.entries
          .singleWhere((e) => e.event == 'email.snooze_cleanup_missed');
      expect(warning.level, AppLogLevel.warn);
      expect(warning.emailId, 'acc-1:Archive:5');
    });

    test('JMAP: snooze still queued, then move — one flush ends unsnoozed',
        () async {
      final requests = <Map<String, dynamic>>[];
      final r = _makeRepos(
        httpClient: _mockJmapEmails(
          requests: requests,
          apiResponses: [
            _emailSetOk(),
            _snzKeywordsGet(),
            _emailSetOk(),
          ],
        ),
      );
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.db.into(r.db.mailboxes).insert(
            MailboxesCompanion.insert(
              id: 'jmap-1:mbx-snoozed',
              accountId: 'jmap-1',
              path: 'mbx-snoozed',
              name: 'Snoozed',
              role: const Value('snoozed'),
            ),
          );
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'jmap-1:e1',
              accountId: 'jmap-1',
              mailboxPath: 'mbx-inbox',
              uid: 0,
              receivedAt: DateTime(2024),
              srvJmapId: const Value('e1'),
            ),
          );

      await r.emails.snoozeEmail('jmap-1:e1', DateTime(2030));
      await r.emails.moveEmail('jmap-1:e1', 'mbx-archive');
      await r.emails.flushPendingChanges('jmap-1', 'pw');

      expect(await unsettledChanges(r.db), isEmpty);
      expect(requests, hasLength(3));
      expect(_emailSetUpdate(requests.first, 'e1'), {
        'keywords/snz:20300101T000000.000': true,
        'mailboxIds/mbx-snoozed': true,
        'mailboxIds/mbx-inbox': null,
      });
      expect(_emailSetUpdate(requests.last, 'e1'), {
        'mailboxIds': {'mbx-archive': true},
        'keywords/snz:20260510T150000.000': null,
      });
    });

    test('IMAP: snooze still queued, then move — one flush ends unsnoozed',
        () async {
      final spy = SnoozeSpyImapClient(
        copyUidValidity: 1,
        copyUidSourceToTarget: const {5: 42, 42: 7},
        messageFlags: const ['snz:20300101T000000.000'],
      );
      final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:INBOX:5',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 5,
              receivedAt: DateTime(2024),
              messageId: const Value('<m1@example.com>'),
              srvMailboxPath: const Value('INBOX'),
              srvUid: const Value(5),
            ),
          );

      await r.emails.snoozeEmail('acc-1:INBOX:5', DateTime(2030));
      await r.emails.moveEmail('acc-1:INBOX:5', 'Archive');
      await r.emails.flushPendingChanges('acc-1', 'pw');

      expect(spy.calls, [
        'store add 5 snz:20300101T000000.000',
        'move INBOX:5->Snoozed',
        'store remove 42 snz:20300101T000000.000',
        'move Snoozed:42->Archive',
      ]);
      expect(await unsettledChanges(r.db), isEmpty);
      final archived =
          await r.emails.getEmail(await emailIdAt(r.db, 'Archive', 7));
      expect(archived!.snoozedUntil, isNull);
    });

    test('snoozeEmail mirrors the snooze onto the counterpart account',
        () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_imapPair, 'pw');
      await r.accounts.addAccount(_jmapPair, 'pw');

      // Same message, seen via both protocols. IMAP keeps the RFC 5322 angle
      // brackets around the Message-ID; JMAP stores it without — the mirror
      // must correlate the two regardless.
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'imap-p:5',
              accountId: 'imap-p',
              mailboxPath: 'INBOX',
              uid: 5,
              receivedAt: DateTime(2024),
              messageId: const Value('<abc@example.com>'),
            ),
          );
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'jmap-p:e1',
              accountId: 'jmap-p',
              mailboxPath: 'INBOX',
              uid: 0,
              receivedAt: DateTime(2024),
              messageId: const Value('abc@example.com'),
              srvJmapId: const Value('e1'),
            ),
          );

      final until = DateTime(2026, 5, 10, 15);
      await r.emails.snoozeEmail('imap-p:5', until);

      // Source account snoozed.
      final src = await r.emails.getEmail('imap-p:5');
      expect(src!.snoozedUntil, until);

      // Counterpart account snoozed too.
      final mirror = await r.emails.getEmail('jmap-p:e1');
      expect(mirror!.snoozedUntil, until);
      expect(mirror.mailboxPath, 'Snoozed');
      expect(mirror.snoozedFromMailboxPath, 'INBOX');

      // Each account got exactly one pending change on its own queue.
      final srcChanges = await (r.db.select(r.db.pendingChanges)
            ..where(
              (t) =>
                  t.accountId.equals('imap-p') & t.resourceType.equals('Email'),
            ))
          .get();
      expect(srcChanges, hasLength(1));
      expect(srcChanges.first.changeType, 'snooze');
      final mirrorChanges = await (r.db.select(r.db.pendingChanges)
            ..where((t) => t.accountId.equals('jmap-p')))
          .get();
      expect(mirrorChanges, hasLength(1));
      expect(mirrorChanges.first.changeType, 'snooze');
    });

    test('wakeUpEmails mirrors the un-snooze onto the counterpart account',
        () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_imapPair, 'pw');
      await r.accounts.addAccount(_jmapPair, 'pw');
      for (final id in const ['imap-p', 'jmap-p']) {
        await r.db.into(r.db.mailboxes).insert(
              MailboxesCompanion.insert(
                id: '$id:INBOX',
                accountId: id,
                path: 'INBOX',
                name: 'Inbox',
                role: const Value('inbox'),
              ),
            );
      }

      final past = DateTime.now().subtract(const Duration(hours: 1));
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'imap-p:5',
              accountId: 'imap-p',
              mailboxPath: 'Snoozed',
              uid: 5,
              receivedAt: DateTime(2024),
              messageId: const Value('<abc@example.com>'),
              snoozedUntil: Value(past),
              snoozedFromMailboxPath: const Value('INBOX'),
            ),
          );
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'jmap-p:e1',
              accountId: 'jmap-p',
              mailboxPath: 'Snoozed',
              uid: 0,
              receivedAt: DateTime(2024),
              messageId: const Value('abc@example.com'),
              snoozedUntil: Value(past),
              snoozedFromMailboxPath: const Value('INBOX'),
              srvJmapId: const Value('e1'),
            ),
          );

      final count = await r.emails.wakeUpEmails('imap-p');
      expect(count, 1);

      final mirror = await r.emails.getEmail('jmap-p:e1');
      expect(mirror!.snoozedUntil, isNull);
      expect(mirror.mailboxPath, 'INBOX');

      final mirrorChanges = await (r.db.select(r.db.pendingChanges)
            ..where((t) => t.accountId.equals('jmap-p')))
          .get();
      expect(mirrorChanges, hasLength(1));
      expect(mirrorChanges.first.changeType, 'unsnooze');
    });

    test('snooze mirror skips a counterpart already snoozed to the same time',
        () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_imapPair, 'pw');
      await r.accounts.addAccount(_jmapPair, 'pw');

      final until = DateTime(2026, 5, 10, 15);
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'imap-p:5',
              accountId: 'imap-p',
              mailboxPath: 'INBOX',
              uid: 5,
              receivedAt: DateTime(2024),
              messageId: const Value('<abc@example.com>'),
            ),
          );
      // Counterpart is already snoozed to the same instant (e.g. picked up from
      // the shared server-side keyword on a previous sync).
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'jmap-p:e1',
              accountId: 'jmap-p',
              mailboxPath: 'Snoozed',
              uid: 0,
              receivedAt: DateTime(2024),
              messageId: const Value('abc@example.com'),
              snoozedUntil: Value(until),
              snoozedFromMailboxPath: const Value('INBOX'),
              srvJmapId: const Value('e1'),
            ),
          );

      await r.emails.snoozeEmail('imap-p:5', until);

      // No redundant change enqueued on the already-snoozed counterpart.
      final mirrorChanges = await (r.db.select(r.db.pendingChanges)
            ..where((t) => t.accountId.equals('jmap-p')))
          .get();
      expect(mirrorChanges, isEmpty);
    });

    test('snoozeEmail is a no-op mirror when there is no counterpart account',
        () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_imapPair, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'imap-p:5',
              accountId: 'imap-p',
              mailboxPath: 'INBOX',
              uid: 5,
              receivedAt: DateTime(2024),
              messageId: const Value('<abc@example.com>'),
            ),
          );

      await r.emails.snoozeEmail('imap-p:5', DateTime(2026, 5, 10, 15));

      final changes = await (r.db.select(r.db.pendingChanges)
            ..where((t) => t.resourceType.equals('Email')))
          .get();
      expect(changes, hasLength(1));
      expect(changes.first.accountId, 'imap-p');
    });
  });

  group('Archive/Delete/Spam mirroring', () {
    // Seeds a mailbox row. IMAP and JMAP copies of the same server mailbox live
    // under different [path]s, so the mirror must resolve the counterpart by
    // [role], never by copying the source path.
    Future<void> seedMailbox(
      AppDatabase db,
      String accountId,
      String path,
      String name, {
      String? role,
    }) =>
        db.into(db.mailboxes).insert(
              MailboxesCompanion.insert(
                id: '$accountId:$path',
                accountId: accountId,
                path: path,
                name: name,
                role: Value(role),
              ),
            );

    Future<void> seedEmail(
      AppDatabase db,
      String id,
      String accountId,
      String mailboxPath,
      String messageId,
    ) =>
        db.into(db.emails).insert(
              EmailsCompanion.insert(
                id: id,
                accountId: accountId,
                mailboxPath: mailboxPath,
                uid: 0,
                receivedAt: DateTime(2024),
                messageId: Value(messageId),
                srvJmapId: Value(accountId == 'jmap-p' ? 'e1' : null),
              ),
            );

    test('archive move on IMAP mirrors to the JMAP counterpart by role',
        () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_imapPair, 'pw');
      await r.accounts.addAccount(_jmapPair, 'pw');
      await seedMailbox(r.db, 'imap-p', 'INBOX', 'Inbox', role: 'inbox');
      await seedMailbox(r.db, 'imap-p', 'Archive', 'Archive', role: 'archive');
      await seedMailbox(r.db, 'jmap-p', 'INBOX', 'Inbox', role: 'inbox');
      // Deliberately a *different* path from the IMAP archive folder.
      await seedMailbox(r.db, 'jmap-p', 'mbox-9', 'Archive', role: 'archive');
      await seedEmail(r.db, 'imap-p:5', 'imap-p', 'INBOX', '<abc@example.com>');
      await seedEmail(r.db, 'jmap-p:e1', 'jmap-p', 'INBOX', 'abc@example.com');

      await r.emails.moveEmail('imap-p:5', 'Archive');

      // Source moved to its own archive path.
      final src = await r.emails.getEmail('imap-p:5');
      expect(src!.mailboxPath, 'Archive');
      // Counterpart moved to *its* archive path (resolved by role, not copied).
      final mirror = await r.emails.getEmail('jmap-p:e1');
      expect(mirror!.mailboxPath, 'mbox-9');

      for (final id in const ['imap-p', 'jmap-p']) {
        final changes = await (r.db.select(r.db.pendingChanges)
              ..where((t) => t.accountId.equals(id)))
            .get();
        expect(changes, hasLength(1), reason: id);
        expect(changes.first.changeType, 'move');
      }
    });

    test('archive move on JMAP mirrors to the IMAP counterpart by role',
        () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_imapPair, 'pw');
      await r.accounts.addAccount(_jmapPair, 'pw');
      await seedMailbox(r.db, 'imap-p', 'INBOX', 'Inbox', role: 'inbox');
      await seedMailbox(r.db, 'imap-p', 'Archive', 'Archive', role: 'archive');
      await seedMailbox(r.db, 'jmap-p', 'INBOX', 'Inbox', role: 'inbox');
      await seedMailbox(r.db, 'jmap-p', 'mbox-9', 'Archive', role: 'archive');
      await seedEmail(r.db, 'imap-p:5', 'imap-p', 'INBOX', '<abc@example.com>');
      await seedEmail(r.db, 'jmap-p:e1', 'jmap-p', 'INBOX', 'abc@example.com');

      await r.emails.moveEmail('jmap-p:e1', 'mbox-9');

      final mirror = await r.emails.getEmail('imap-p:5');
      expect(mirror!.mailboxPath, 'Archive');
    });

    // Stalwart names its trash folder "Deleted Items", so a second folder
    // called "Trash" carries role `trash` as well. The mirror must land in the
    // folder the user actually picked — mirroring into the sibling trash folder
    // files the shared server message in two folders at once, which the
    // single-folder local model cannot represent (#910).
    test('move mirror disambiguates two same-role folders by name', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_imapPair, 'pw');
      await r.accounts.addAccount(_jmapPair, 'pw');
      await seedMailbox(r.db, 'imap-p', 'INBOX', 'Inbox', role: 'inbox');
      await seedMailbox(r.db, 'imap-p', 'Trash', 'Trash', role: 'trash');
      await seedMailbox(
        r.db,
        'imap-p',
        'Deleted Items',
        'Deleted Items',
        role: 'trash',
      );
      await seedMailbox(r.db, 'jmap-p', 'mbx-inbox', 'Inbox', role: 'inbox');
      // The decoy sorts first both by insertion and by id, so a role-only match
      // lands on it whatever order the rows come back in.
      await seedMailbox(r.db, 'jmap-p', 'mbx-a-trash', 'Trash', role: 'trash');
      await seedMailbox(
        r.db,
        'jmap-p',
        'mbx-b-deleted',
        'Deleted Items',
        role: 'trash',
      );
      await seedEmail(r.db, 'imap-p:5', 'imap-p', 'INBOX', '<abc@example.com>');
      await seedEmail(
        r.db,
        'jmap-p:e1',
        'jmap-p',
        'mbx-inbox',
        'abc@example.com',
      );

      await r.emails.moveEmail('imap-p:5', 'Deleted Items');

      final mirror = await r.emails.getEmail('jmap-p:e1');
      expect(mirror!.mailboxPath, 'mbx-b-deleted');
      final changes = await (r.db.select(r.db.pendingChanges)
            ..where((t) => t.accountId.equals('jmap-p')))
          .get();
      expect(changes, hasLength(1));
      expect(
        jsonDecode(changes.first.payload),
        {'src': 'mbx-inbox', 'dest': 'mbx-b-deleted', 'jmapId': 'e1'},
      );
    });

    test('spam move mirrors to the counterpart junk mailbox', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_imapPair, 'pw');
      await r.accounts.addAccount(_jmapPair, 'pw');
      await seedMailbox(r.db, 'imap-p', 'INBOX', 'Inbox', role: 'inbox');
      await seedMailbox(r.db, 'imap-p', 'Junk', 'Junk', role: 'junk');
      await seedMailbox(r.db, 'jmap-p', 'INBOX', 'Inbox', role: 'inbox');
      await seedMailbox(r.db, 'jmap-p', 'mbox-junk', 'Spam', role: 'junk');
      await seedEmail(r.db, 'imap-p:5', 'imap-p', 'INBOX', '<abc@example.com>');
      await seedEmail(r.db, 'jmap-p:e1', 'jmap-p', 'INBOX', 'abc@example.com');

      await r.emails.moveEmail('imap-p:5', 'Junk');

      final mirror = await r.emails.getEmail('jmap-p:e1');
      expect(mirror!.mailboxPath, 'mbox-junk');
    });

    test('delete-to-Trash mirrors onto the counterpart Trash', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_imapPair, 'pw');
      await r.accounts.addAccount(_jmapPair, 'pw');
      await seedMailbox(r.db, 'imap-p', 'INBOX', 'Inbox', role: 'inbox');
      await seedMailbox(r.db, 'imap-p', 'Trash', 'Trash', role: 'trash');
      await seedMailbox(r.db, 'jmap-p', 'INBOX', 'Inbox', role: 'inbox');
      await seedMailbox(r.db, 'jmap-p', 'mbox-t', 'Trash', role: 'trash');
      await seedEmail(r.db, 'imap-p:5', 'imap-p', 'INBOX', '<abc@example.com>');
      await seedEmail(r.db, 'jmap-p:e1', 'jmap-p', 'INBOX', 'abc@example.com');

      final dest = await r.emails.deleteEmail('imap-p:5');
      expect(dest, 'Trash');

      final src = await r.emails.getEmail('imap-p:5');
      expect(src!.mailboxPath, 'Trash');
      final mirror = await r.emails.getEmail('jmap-p:e1');
      expect(mirror!.mailboxPath, 'mbox-t');

      for (final id in const ['imap-p', 'jmap-p']) {
        final changes = await (r.db.select(r.db.pendingChanges)
              ..where((t) => t.accountId.equals(id)))
            .get();
        expect(changes, hasLength(1), reason: id);
        expect(changes.first.changeType, 'move');
      }
    });

    test('hard delete (already in Trash) mirrors a hard delete', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_imapPair, 'pw');
      await r.accounts.addAccount(_jmapPair, 'pw');
      await seedMailbox(r.db, 'imap-p', 'Trash', 'Trash', role: 'trash');
      await seedMailbox(r.db, 'jmap-p', 'mbox-t', 'Trash', role: 'trash');
      await seedEmail(r.db, 'imap-p:5', 'imap-p', 'Trash', '<abc@example.com>');
      await seedEmail(r.db, 'jmap-p:e1', 'jmap-p', 'mbox-t', 'abc@example.com');

      final dest = await r.emails.deleteEmail('imap-p:5');
      expect(dest, isNull);

      // Both copies are permanently removed.
      expect(await r.emails.getEmail('imap-p:5'), isNull);
      expect(await r.emails.getEmail('jmap-p:e1'), isNull);

      for (final id in const ['imap-p', 'jmap-p']) {
        final changes = await (r.db.select(r.db.pendingChanges)
              ..where((t) => t.accountId.equals(id)))
            .get();
        expect(changes, hasLength(1), reason: id);
        expect(changes.first.changeType, 'delete');
      }
    });

    test(
        'move mirror is a no-op when the counterpart has not synced the message',
        () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_imapPair, 'pw');
      await r.accounts.addAccount(_jmapPair, 'pw');
      await seedMailbox(r.db, 'imap-p', 'INBOX', 'Inbox', role: 'inbox');
      await seedMailbox(r.db, 'imap-p', 'Archive', 'Archive', role: 'archive');
      await seedMailbox(r.db, 'jmap-p', 'mbox-9', 'Archive', role: 'archive');
      // No jmap-p email row: the counterpart hasn't cached this message yet.
      await seedEmail(r.db, 'imap-p:5', 'imap-p', 'INBOX', '<abc@example.com>');

      await r.emails.moveEmail('imap-p:5', 'Archive');

      final changes = await (r.db.select(r.db.pendingChanges)
            ..where((t) => t.accountId.equals('jmap-p')))
          .get();
      expect(changes, isEmpty);
    });

    test('move mirror skips a counterpart already in the destination',
        () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_imapPair, 'pw');
      await r.accounts.addAccount(_jmapPair, 'pw');
      await seedMailbox(r.db, 'imap-p', 'INBOX', 'Inbox', role: 'inbox');
      await seedMailbox(r.db, 'imap-p', 'Archive', 'Archive', role: 'archive');
      await seedMailbox(r.db, 'jmap-p', 'mbox-9', 'Archive', role: 'archive');
      await seedEmail(r.db, 'imap-p:5', 'imap-p', 'INBOX', '<abc@example.com>');
      // Counterpart is already archived (e.g. from a previous sync).
      await seedEmail(r.db, 'jmap-p:e1', 'jmap-p', 'mbox-9', 'abc@example.com');

      await r.emails.moveEmail('imap-p:5', 'Archive');

      final changes = await (r.db.select(r.db.pendingChanges)
            ..where((t) => t.accountId.equals('jmap-p')))
          .get();
      expect(changes, isEmpty);
    });

    test('move is a no-op mirror when there is no counterpart account',
        () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_imapPair, 'pw');
      await seedMailbox(r.db, 'imap-p', 'INBOX', 'Inbox', role: 'inbox');
      await seedMailbox(r.db, 'imap-p', 'Archive', 'Archive', role: 'archive');
      await seedEmail(r.db, 'imap-p:5', 'imap-p', 'INBOX', '<abc@example.com>');

      await r.emails.moveEmail('imap-p:5', 'Archive');

      final changes = await r.db.select(r.db.pendingChanges).get();
      expect(changes, hasLength(1));
      expect(changes.first.accountId, 'imap-p');
    });
  });

  // Issue #478: one server added twice — once via IMAP, once via JMAP — so
  // every message has two independent local copies. observeAllInboxThreads
  // collapses each counterpart pair to a single row (see the de-duplication
  // group above). Acting on the visible copy must take the twin out of the
  // inbox too; otherwise the "next" mail after the action is the very same
  // message reached through the other protocol.
  group('combined inbox: acting on one copy never re-surfaces its twin (#478)',
      () {
    // Seeds an INBOX copy of a message (mailbox + email + thread) for
    // [accountId]. Both protocol copies of the same server message share a
    // Message-ID (bracketed for IMAP, bare for JMAP) so the pair collapses.
    Future<void> seedInboxCopy(
      ({
        AppDatabase db,
        AccountRepositoryImpl accounts,
        EmailRepositoryImpl emails
      }) r, {
      required String accountId,
      required String emailId,
      required String threadId,
      required String subject,
      required String messageId,
      required DateTime date,
    }) async {
      final existingInbox = await (r.db.select(r.db.mailboxes)
            ..where(
              (t) => t.accountId.equals(accountId) & t.role.equals('inbox'),
            ))
          .getSingleOrNull();
      if (existingInbox == null) {
        await r.db.into(r.db.mailboxes).insert(
              MailboxesCompanion.insert(
                id: '$accountId:INBOX',
                accountId: accountId,
                path: 'INBOX',
                name: 'Inbox',
                role: const Value('inbox'),
              ),
            );
      }
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: emailId,
              accountId: accountId,
              mailboxPath: 'INBOX',
              uid: 0,
              receivedAt: date,
              subject: Value(subject),
              messageId: Value(messageId),
              threadId: Value(threadId),
            ),
          );
      await r.db.into(r.db.threads).insert(
            ThreadsCompanion.insert(
              id: threadId,
              accountId: accountId,
              mailboxPath: 'INBOX',
              subject: Value(subject),
              latestDate: date,
              latestEmailId: emailId,
            ),
          );
    }

    // Two messages, each present in both accounts. 'First' is newest so it
    // sits at the top of the combined inbox.
    Future<void> seedTwoDuplicatedMails(
      ({
        AppDatabase db,
        AccountRepositoryImpl accounts,
        EmailRepositoryImpl emails
      }) r,
    ) async {
      await seedInboxCopy(
        r,
        accountId: 'imap-p',
        emailId: 'imap-p:first',
        threadId: 'imap-first',
        subject: 'First',
        messageId: '<first@example.com>',
        date: DateTime(2024, 6, 2),
      );
      await seedInboxCopy(
        r,
        accountId: 'jmap-p',
        emailId: 'jmap-p:first',
        threadId: 'jmap-first',
        subject: 'First',
        messageId: 'first@example.com',
        date: DateTime(2024, 6, 2),
      );
      await seedInboxCopy(
        r,
        accountId: 'imap-p',
        emailId: 'imap-p:second',
        threadId: 'imap-second',
        subject: 'Second',
        messageId: '<second@example.com>',
        date: DateTime(2024, 6),
      );
      await seedInboxCopy(
        r,
        accountId: 'jmap-p',
        emailId: 'jmap-p:second',
        threadId: 'jmap-second',
        subject: 'Second',
        messageId: 'second@example.com',
        date: DateTime(2024, 6),
      );
    }

    test('archiving the first mail does not resurface its JMAP twin', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_imapPair, 'pw');
      await r.accounts.addAccount(_jmapPair, 'pw');
      // Only the IMAP account has an Archive folder: Stalwart has no Archive
      // mailbox until one is created, and the JMAP counterpart discovers it
      // only on a later mailbox sync — so at archive time the mirror cannot
      // resolve an equivalent destination on the counterpart.
      await r.db.into(r.db.mailboxes).insert(
            MailboxesCompanion.insert(
              id: 'imap-p:Archive',
              accountId: 'imap-p',
              path: 'Archive',
              name: 'Archive',
              role: const Value('archive'),
            ),
          );
      await seedTwoDuplicatedMails(r);

      // Combined inbox shows each mail once, newest first.
      var threads = await r.emails.observeAllInboxThreads().first;
      expect(threads.map((t) => t.subject), ['First', 'Second']);

      // Archive the first (visible, IMAP) copy.
      await r.emails.moveEmail('imap-p:first', 'Archive');

      // The next mail must be the genuinely different 'Second', not the JMAP
      // copy of 'First'.
      threads = await r.emails.observeAllInboxThreads().first;
      expect(
        threads.map((t) => t.subject),
        ['Second'],
        reason: 'the archived mail must not reappear via the JMAP account',
      );
    });

    test('deleting the first mail does not resurface its JMAP twin', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_imapPair, 'pw');
      await r.accounts.addAccount(_jmapPair, 'pw');
      // Only the IMAP account has a Trash folder; the JMAP counterpart must
      // still leave the inbox (falling back to a hard delete).
      await r.db.into(r.db.mailboxes).insert(
            MailboxesCompanion.insert(
              id: 'imap-p:Trash',
              accountId: 'imap-p',
              path: 'Trash',
              name: 'Trash',
              role: const Value('trash'),
            ),
          );
      await seedTwoDuplicatedMails(r);

      await r.emails.deleteEmail('imap-p:first');

      final threads = await r.emails.observeAllInboxThreads().first;
      expect(
        threads.map((t) => t.subject),
        ['Second'],
        reason: 'the deleted mail must not reappear via the JMAP account',
      );
    });

    test('snoozing the first mail does not resurface its JMAP twin', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_imapPair, 'pw');
      await r.accounts.addAccount(_jmapPair, 'pw');
      await seedTwoDuplicatedMails(r);

      await r.emails.snoozeEmail('imap-p:first', DateTime(2026, 5, 10, 15));

      final threads = await r.emails.observeAllInboxThreads().first;
      expect(
        threads.map((t) => t.subject),
        ['Second'],
        reason: 'the snoozed mail must not reappear via the JMAP account',
      );
    });
  });

  group('JMAP getEmailBody', () {
    http.Client mockBodyClient({
      String text = 'Hello from JMAP',
      String html = '<p>Hello from JMAP</p>',
    }) =>
        MockClient((req) async {
          if (req.url.path.contains('well-known')) {
            return http.Response(
              jsonEncode({
                'apiUrl': 'https://jmap.example.com/api/',
                'accounts': {
                  'acct1': {'name': 'alice@example.com', 'isPersonal': true},
                },
                'primaryAccounts': {
                  'urn:ietf:params:jmap:core': 'acct1',
                  'urn:ietf:params:jmap:mail': 'acct1',
                },
                'capabilities': {},
                'username': 'alice@example.com',
                'state': 'sess1',
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode({
              'sessionState': 'sess1',
              'methodResponses': [
                [
                  'Email/get',
                  {
                    'accountId': 'acct1',
                    'state': 'es1',
                    'list': [
                      {
                        'id': 'e1',
                        'textBody': [
                          {'partId': '1', 'type': 'text/plain'},
                        ],
                        'htmlBody': [
                          {'partId': '2', 'type': 'text/html'},
                        ],
                        'bodyValues': {
                          '1': {'value': text, 'isTruncated': false},
                          '2': {'value': html, 'isTruncated': false},
                        },
                        'attachments': [],
                      },
                    ],
                  },
                  '0',
                ],
              ],
            }),
            200,
          );
        });

    test('fetches body via JMAP Email/get and caches it', () async {
      final r = _makeRepos(httpClient: mockBodyClient());
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'jmap-1:e1',
              accountId: 'jmap-1',
              mailboxPath: 'mbx1',
              uid: 0,
              receivedAt: DateTime(2024),
              srvJmapId: const Value('e1'),
            ),
          );

      final body = await r.emails.getEmailBody('jmap-1:e1');

      expect(body.textBody, 'Hello from JMAP');
      expect(body.htmlBody, '<p>Hello from JMAP</p>');

      // Second call should return cached body without HTTP call.
      final cached = await r.emails.getEmailBody('jmap-1:e1');
      expect(cached.textBody, body.textBody);
    });

    test('returns empty body when bodyValues is absent', () async {
      final r = _makeRepos(
        httpClient: MockClient((req) async {
          if (req.url.path.contains('well-known')) {
            return http.Response(
              jsonEncode({
                'apiUrl': 'https://jmap.example.com/api/',
                'accounts': {
                  'acct1': {'name': 'alice@example.com', 'isPersonal': true},
                },
                'primaryAccounts': {
                  'urn:ietf:params:jmap:core': 'acct1',
                  'urn:ietf:params:jmap:mail': 'acct1',
                },
                'capabilities': {},
                'username': 'alice@example.com',
                'state': 'sess1',
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode({
              'sessionState': 'sess1',
              'methodResponses': [
                [
                  'Email/get',
                  {
                    'accountId': 'acct1',
                    'state': 'es1',
                    'list': [
                      {
                        'id': 'e1',
                        'textBody': [],
                        'htmlBody': [],
                        'bodyValues': <String, dynamic>{},
                        'attachments': [],
                      },
                    ],
                  },
                  '0',
                ],
              ],
            }),
            200,
          );
        }),
      );
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'jmap-1:e1',
              accountId: 'jmap-1',
              mailboxPath: 'mbx1',
              uid: 0,
              receivedAt: DateTime(2024),
              srvJmapId: const Value('e1'),
            ),
          );

      final body = await r.emails.getEmailBody('jmap-1:e1');
      expect(body.textBody, isNull);
      expect(body.htmlBody, isNull);
    });

    test('populates mimeTree from JMAP bodyStructure', () async {
      final r = _makeRepos(
        httpClient: MockClient((req) async {
          if (req.url.path.contains('well-known')) {
            return http.Response(
              jsonEncode({
                'apiUrl': 'https://jmap.example.com/api/',
                'accounts': {
                  'acct1': {'name': 'alice@example.com', 'isPersonal': true},
                },
                'primaryAccounts': {
                  'urn:ietf:params:jmap:core': 'acct1',
                  'urn:ietf:params:jmap:mail': 'acct1',
                },
                'capabilities': {},
                'username': 'alice@example.com',
                'state': 'sess1',
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode({
              'sessionState': 'sess1',
              'methodResponses': [
                [
                  'Email/get',
                  {
                    'accountId': 'acct1',
                    'state': 'es1',
                    'list': [
                      {
                        'id': 'e1',
                        'textBody': [
                          {'partId': '1', 'type': 'text/plain'},
                        ],
                        'htmlBody': [],
                        'bodyValues': {
                          '1': {'value': 'Hello', 'isTruncated': false},
                        },
                        'attachments': [],
                        'bodyStructure': {
                          'type': 'multipart/mixed',
                          'subParts': [
                            {'type': 'text/plain', 'size': 5},
                            {
                              'type': 'application/pdf',
                              'name': 'doc.pdf',
                              'size': 2048,
                            },
                          ],
                        },
                      },
                    ],
                  },
                  '0',
                ],
              ],
            }),
            200,
          );
        }),
      );
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'jmap-1:e1',
              accountId: 'jmap-1',
              mailboxPath: 'mbx1',
              uid: 0,
              receivedAt: DateTime(2024),
              srvJmapId: const Value('e1'),
            ),
          );

      final body = await r.emails.getEmailBody('jmap-1:e1');

      expect(body.mimeTree, isNotNull);
      expect(body.mimeTree!.contentType, 'multipart/mixed');
      expect(body.mimeTree!.children, hasLength(2));
      expect(body.mimeTree!.children[0].contentType, 'text/plain');
      expect(body.mimeTree!.children[1].contentType, 'application/pdf');
      expect(body.mimeTree!.children[1].filename, 'doc.pdf');
      expect(body.mimeTree!.children[1].size, 2048);

      // mimeTree must survive the cache round-trip.
      final cached = await r.emails.getEmailBody('jmap-1:e1');
      expect(cached.mimeTree, isNotNull);
      expect(cached.mimeTree!.contentType, 'multipart/mixed');
      expect(cached.mimeTree!.children, hasLength(2));
    });

    test('mimeTree is null when bodyStructure is absent', () async {
      final r = _makeRepos(httpClient: mockBodyClient());
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'jmap-1:e1',
              accountId: 'jmap-1',
              mailboxPath: 'mbx1',
              uid: 0,
              receivedAt: DateTime(2024),
              srvJmapId: const Value('e1'),
            ),
          );

      // mockBodyClient returns no bodyStructure field.
      final body = await r.emails.getEmailBody('jmap-1:e1');
      expect(body.mimeTree, isNull);
    });
  });

  group('JMAP syncEmails', () {
    test('full sync upserts emails and persists state', () async {
      final r = _makeRepos(
        httpClient: _mockJmapEmails(
          apiResponses: _fullSyncResponses(
            state: 'est1',
            pages: [
              [
                _jmapEmail(id: 'e1', mailboxId: 'mbx1', subject: 'First'),
                _jmapEmail(
                  id: 'e2',
                  mailboxId: 'mbx1',
                  subject: 'Second',
                  seen: true,
                ),
              ],
            ],
          ),
        ),
      );
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.emails.syncEmails('jmap-1', 'mbx1');

      final emails = await r.emails.observeEmails('jmap-1', 'mbx1').first;
      expect(emails, hasLength(2));
      expect(emails.map((e) => e.subject).toSet(), {'First', 'Second'});
      expect(emails.firstWhere((e) => e.subject == 'Second').isSeen, isTrue);

      final emailState = await (r.db.select(r.db.syncStates)
            ..where((t) => t.resourceType.equals('JMAP:Email:mbx1')))
          .getSingle();
      expect(emailState.state, 'est1');
    });

    test('full sync stores replyTo, bcc and size', () async {
      final r = _makeRepos(
        httpClient: _mockJmapEmails(
          apiResponses: _fullSyncResponses(
            state: 'est1',
            pages: [
              [
                _jmapEmail(
                  id: 'e1',
                  mailboxId: 'mbx1',
                  subject: 'With Reply-To',
                  replyTo: [
                    {'name': 'Support', 'email': 'support@example.com'},
                  ],
                  bcc: [
                    {'name': 'Boss', 'email': 'boss@example.com'},
                  ],
                  size: 2048,
                ),
                _jmapEmail(id: 'e2', mailboxId: 'mbx1', subject: 'Without'),
              ],
            ],
          ),
        ),
      );
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.emails.syncEmails('jmap-1', 'mbx1');

      final emails = await r.emails.observeEmails('jmap-1', 'mbx1').first;
      final withReplyTo =
          emails.firstWhere((e) => e.subject == 'With Reply-To');
      expect(withReplyTo.replyTo.single.email, 'support@example.com');
      expect(withReplyTo.replyTo.single.name, 'Support');
      expect(withReplyTo.bcc.single.email, 'boss@example.com');
      expect(withReplyTo.bcc.single.name, 'Boss');
      expect(withReplyTo.size, 2048);
      final without = emails.firstWhere((e) => e.subject == 'Without');
      expect(without.replyTo, isEmpty);
      expect(without.bcc, isEmpty);
      expect(without.size, isNull);
    });

    test('incremental sync applies created, updated, destroyed', () async {
      final r = _makeRepos(
        httpClient: _mockJmapEmails(
          apiResponses: [
            // Call 1: Email/changes
            _emailChangesResponse(
              oldState: 'est1',
              newState: 'est2',
              created: ['e3'],
              updated: ['e1'],
              destroyed: ['e2'],
            ),
            // Call 2: Email/get for created + updated
            _emailGetOnly(
              state: 'est2',
              list: [
                _jmapEmail(
                  id: 'e1',
                  mailboxId: 'mbx1',
                  subject: 'First updated',
                ),
                _jmapEmail(id: 'e3', mailboxId: 'mbx1', subject: 'Third'),
              ],
            ),
          ],
        ),
      );
      await r.accounts.addAccount(_jmapAccount, 'pw');

      // Pre-populate
      await r.db.into(r.db.emails).insertOnConflictUpdate(
            EmailsCompanion.insert(
              id: 'jmap-1:e1',
              accountId: 'jmap-1',
              mailboxPath: 'mbx1',
              uid: 0,
              subject: const Value('First'),
              receivedAt: DateTime(2024),
              srvJmapId: const Value('e1'),
            ),
          );
      await r.db.into(r.db.emails).insertOnConflictUpdate(
            EmailsCompanion.insert(
              id: 'jmap-1:e2',
              accountId: 'jmap-1',
              mailboxPath: 'mbx1',
              uid: 0,
              subject: const Value('Second'),
              receivedAt: DateTime(2024),
              srvJmapId: const Value('e2'),
            ),
          );
      await r.db.into(r.db.syncStates).insertOnConflictUpdate(
            SyncStatesCompanion.insert(
              accountId: 'jmap-1',
              resourceType: 'Email',
              state: 'est1',
              syncedAt: DateTime.now(),
            ),
          );
      // Skip the periodic reconciliation network call — covered separately.
      await r.db.into(r.db.syncStates).insertOnConflictUpdate(
            SyncStatesCompanion.insert(
              accountId: 'jmap-1',
              resourceType: 'JMAP:Reconcile:mbx1',
              state: DateTime.now().toIso8601String(),
              syncedAt: DateTime.now(),
            ),
          );

      await r.emails.syncEmails('jmap-1', 'mbx1');

      final emails = await r.emails.observeEmails('jmap-1', 'mbx1').first;
      expect(emails.map((e) => e.subject).toSet(), {'First updated', 'Third'});
      // Each row records its server id; sync finds it by that.
      // The stored row keeps its id; the new one gets an opaque id.
      expect(
        {for (final e in emails) e.id: e.srvJmapId},
        {'jmap-1:e1': 'e1', await emailIdOfJmap(r.db, 'e3'): 'e3'},
      );
      expect(await emailIdOfJmap(r.db, 'e3'), startsWith('jmap-1:~'));

      final emailState = await (r.db.select(r.db.syncStates)
            ..where((t) => t.resourceType.equals('Email')))
          .getSingle();
      expect(emailState.state, 'est2');
    });

    group('a read change made while Email/get is in flight', () {
      Future<void> run({required bool flushed}) async {
        late ({
          AccountRepositoryImpl accounts,
          EmailRepositoryImpl emails,
          AppDatabase db
        }) r;
        r = _makeRepos(
          httpClient: _mockJmapEmails(
            apiResponses: [
              _emailChangesResponse(
                oldState: 'est1',
                newState: 'est2',
                updated: ['e1'],
              ),
              // Built before the user's change: still unread, new subject.
              _emailGetOnly(
                state: 'est2',
                list: [
                  _jmapEmail(id: 'e1', mailboxId: 'mbx1', subject: 'Renamed'),
                ],
              ),
            ],
            beforeResponse: (i) async {
              if (i != 1) return;
              await r.emails.setFlag('jmap-1:e1', seen: true);
              if (flushed) await r.db.delete(r.db.pendingChanges).go();
            },
          ),
        );
        await r.accounts.addAccount(_jmapAccount, 'pw');
        await r.db.into(r.db.emails).insertOnConflictUpdate(
              EmailsCompanion.insert(
                id: 'jmap-1:e1',
                accountId: 'jmap-1',
                mailboxPath: 'mbx1',
                uid: 0,
                subject: const Value('First'),
                receivedAt: DateTime(2024),
                srvJmapId: const Value('e1'),
              ),
            );
        for (final (type, state) in [
          ('Email', 'est1'),
          ('JMAP:Reconcile:mbx1', DateTime.now().toIso8601String()),
        ]) {
          await r.db.into(r.db.syncStates).insertOnConflictUpdate(
                SyncStatesCompanion.insert(
                  accountId: 'jmap-1',
                  resourceType: type,
                  state: state,
                  syncedAt: DateTime.now(),
                ),
              );
        }

        await r.emails.syncEmails('jmap-1', 'mbx1');

        final email = (await r.emails.getEmail('jmap-1:e1'))!;
        expect(email.isSeen, isTrue);
        // The rest of the server's answer still applies.
        expect(email.subject, 'Renamed');
      }

      test(
        'keeps it while the change is still queued',
        () => run(flushed: false),
      );
      test(
        'keeps it when the change was already pushed',
        () => run(flushed: true),
      );
    });

    test('incremental sync with no changes updates state only', () async {
      final r = _makeRepos(
        httpClient: _mockJmapEmails(
          apiResponses: [
            _emailChangesResponse(oldState: 'est1', newState: 'est1'),
          ],
        ),
      );
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.db.into(r.db.syncStates).insertOnConflictUpdate(
            SyncStatesCompanion.insert(
              accountId: 'jmap-1',
              resourceType: 'Email',
              state: 'est1',
              syncedAt: DateTime.now(),
            ),
          );
      // Skip the periodic reconciliation network call — covered separately.
      await r.db.into(r.db.syncStates).insertOnConflictUpdate(
            SyncStatesCompanion.insert(
              accountId: 'jmap-1',
              resourceType: 'JMAP:Reconcile:mbx1',
              state: DateTime.now().toIso8601String(),
              syncedAt: DateTime.now(),
            ),
          );

      await r.emails.syncEmails('jmap-1', 'mbx1');

      final emailState = await (r.db.select(r.db.syncStates)
            ..where((t) => t.resourceType.equals('Email')))
          .getSingle();
      expect(emailState.state, 'est1');
    });

    test('full sync paginates when total exceeds page size', () async {
      final page1 = [
        _jmapEmail(id: 'e1', mailboxId: 'mbx1', subject: 'Page1-A'),
        _jmapEmail(id: 'e2', mailboxId: 'mbx1', subject: 'Page1-B'),
      ];
      final page2 = [
        _jmapEmail(id: 'e3', mailboxId: 'mbx1', subject: 'Page2-A'),
        _jmapEmail(id: 'e4', mailboxId: 'mbx1', subject: 'Page2-B'),
      ];
      final r = _makeRepos(
        httpClient: _mockJmapEmails(
          apiResponses: _fullSyncResponses(
            state: 'est1',
            pages: [page1, page2],
            total: 4,
          ),
        ),
      );
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.emails.syncEmails('jmap-1', 'mbx1');

      final emails = await r.emails.observeEmails('jmap-1', 'mbx1').first;
      expect(emails, hasLength(4));
      expect(emails.map((e) => e.subject).toSet(), {
        'Page1-A',
        'Page1-B',
        'Page2-A',
        'Page2-B',
      });

      final emailState = await (r.db.select(r.db.syncStates)
            ..where((t) => t.resourceType.equals('JMAP:Email:mbx1')))
          .getSingle();
      expect(emailState.state, 'est1');
    });

    // #262: Thunderbird "move to Trash" via IMAP surfaces on JMAP as an
    // Email/changes 'updated' entry whose mailboxIds no longer contains the
    // original mailbox. The mail must disappear from that mailbox's view.
    test(
      'incremental sync drops mail from source mailbox when '
      'mailboxIds shifts (regression for #262)',
      () async {
        final r = _makeRepos(
          httpClient: _mockJmapEmails(
            apiResponses: [
              _emailChangesResponse(
                oldState: 'est1',
                newState: 'est2',
                updated: ['e1'],
              ),
              _emailGetOnly(
                state: 'est2',
                list: [
                  // e1 is no longer in inbox mbx1 — moved to Trash mbx-trash.
                  _jmapEmail(id: 'e1', mailboxId: 'mbx-trash', subject: 'x'),
                ],
              ),
            ],
          ),
        );
        await r.accounts.addAccount(_jmapAccount, 'pw');
        await r.db.into(r.db.emails).insertOnConflictUpdate(
              EmailsCompanion.insert(
                id: 'jmap-1:e1',
                accountId: 'jmap-1',
                mailboxPath: 'mbx1',
                uid: 0,
                subject: const Value('x'),
                receivedAt: DateTime(2024),
                srvJmapId: const Value('e1'),
              ),
            );
        await r.db.into(r.db.syncStates).insertOnConflictUpdate(
              SyncStatesCompanion.insert(
                accountId: 'jmap-1',
                resourceType: 'Email',
                state: 'est1',
                syncedAt: DateTime.now(),
              ),
            );
        await r.db.into(r.db.syncStates).insertOnConflictUpdate(
              SyncStatesCompanion.insert(
                accountId: 'jmap-1',
                resourceType: 'JMAP:Reconcile:mbx1',
                state: DateTime.now().toIso8601String(),
                syncedAt: DateTime.now(),
              ),
            );

        await r.emails.syncEmails('jmap-1', 'mbx1');

        expect(
          await r.emails.observeEmails('jmap-1', 'mbx1').first,
          isEmpty,
          reason: 'email should leave mbx1 once mailboxIds no longer '
              'contains it',
        );
        final row = await (r.db.select(r.db.emails)
              ..where((t) => t.id.equals('jmap-1:e1')))
            .getSingle();
        expect(row.mailboxPath, 'mbx-trash');
      },
    );

    test(
      'incremental sync deletes local row when mailboxIds becomes empty',
      () async {
        final r = _makeRepos(
          httpClient: _mockJmapEmails(
            apiResponses: [
              _emailChangesResponse(
                oldState: 'est1',
                newState: 'est2',
                updated: ['e1'],
              ),
              _emailGetOnly(
                state: 'est2',
                list: [
                  // mailboxIds is empty — treat as gone.
                  {
                    'id': 'e1',
                    'mailboxIds': <String, dynamic>{},
                    'from': [],
                    'to': [],
                    'cc': [],
                    'receivedAt': '2024-01-01T00:00:00Z',
                  },
                ],
              ),
            ],
          ),
        );
        await r.accounts.addAccount(_jmapAccount, 'pw');
        await r.db.into(r.db.emails).insertOnConflictUpdate(
              EmailsCompanion.insert(
                id: 'jmap-1:e1',
                accountId: 'jmap-1',
                mailboxPath: 'mbx1',
                uid: 0,
                receivedAt: DateTime(2024),
                srvJmapId: const Value('e1'),
              ),
            );
        await r.db.into(r.db.syncStates).insertOnConflictUpdate(
              SyncStatesCompanion.insert(
                accountId: 'jmap-1',
                resourceType: 'Email',
                state: 'est1',
                syncedAt: DateTime.now(),
              ),
            );
        await r.db.into(r.db.syncStates).insertOnConflictUpdate(
              SyncStatesCompanion.insert(
                accountId: 'jmap-1',
                resourceType: 'JMAP:Reconcile:mbx1',
                state: DateTime.now().toIso8601String(),
                syncedAt: DateTime.now(),
              ),
            );

        await r.emails.syncEmails('jmap-1', 'mbx1');

        expect(
          await (r.db.select(r.db.emails)
                ..where((t) => t.id.equals('jmap-1:e1')))
              .getSingleOrNull(),
          isNull,
        );
      },
    );

    test(
      'full sync prunes local rows no longer present in Email/query',
      () async {
        final r = _makeRepos(
          httpClient: _mockJmapEmails(
            apiResponses: _fullSyncResponses(
              state: 'est1',
              pages: [
                [_jmapEmail(id: 'e1', mailboxId: 'mbx1', subject: 'kept')],
              ],
            ),
          ),
        );
        await r.accounts.addAccount(_jmapAccount, 'pw');
        // Pre-populate a stale row that the server no longer has.
        await r.db.into(r.db.emails).insertOnConflictUpdate(
              EmailsCompanion.insert(
                id: 'jmap-1:e-stale',
                accountId: 'jmap-1',
                mailboxPath: 'mbx1',
                uid: 0,
                subject: const Value('stale'),
                receivedAt: DateTime(2024),
                srvJmapId: const Value('e-stale'),
              ),
            );

        await r.emails.syncEmails('jmap-1', 'mbx1');

        final subjects = (await r.emails.observeEmails('jmap-1', 'mbx1').first)
            .map((e) => e.subject)
            .toSet();
        expect(subjects, {'kept'});
      },
    );

    test(
      'incremental sync falls back to full sync on cannotCalculateChanges',
      () async {
        final r = _makeRepos(
          httpClient: _mockJmapEmails(
            apiResponses: [
              // Call 1: bounded Email/changes, refused.
              _cannotCalculateChanges(),
              // Call 2: the unbounded retry (#967) — a server whose stored
              // state is genuinely unresolvable refuses this one too, which is
              // what tells the client to give up and resync.
              _cannotCalculateChanges(),
              // Calls 3+: the full sync it falls back to.
              ..._fullSyncResponses(
                state: 'est-new',
                pages: [
                  [
                    _jmapEmail(
                      id: 'e-live',
                      mailboxId: 'mbx1',
                      subject: 'live',
                    ),
                  ],
                ],
              ),
            ],
          ),
        );
        await r.accounts.addAccount(_jmapAccount, 'pw');
        // Stale row that the server no longer has — full sync should prune it.
        await r.db.into(r.db.emails).insertOnConflictUpdate(
              EmailsCompanion.insert(
                id: 'jmap-1:e-ghost',
                accountId: 'jmap-1',
                mailboxPath: 'mbx1',
                uid: 0,
                subject: const Value('ghost'),
                receivedAt: DateTime(2024),
                srvJmapId: const Value('e-ghost'),
              ),
            );
        await r.db.into(r.db.syncStates).insertOnConflictUpdate(
              SyncStatesCompanion.insert(
                accountId: 'jmap-1',
                resourceType: 'Email',
                state: 'est-ancient',
                syncedAt: DateTime.now(),
              ),
            );

        await r.emails.syncEmails('jmap-1', 'mbx1');

        final subjects = (await r.emails.observeEmails('jmap-1', 'mbx1').first)
            .map((e) => e.subject)
            .toSet();
        expect(
          subjects,
          {'live'},
          reason: 'full-sync reconciliation should drop the ghost row',
        );

        final emailState = await (r.db.select(r.db.syncStates)
              ..where((t) => t.resourceType.equals('JMAP:Email:mbx1')))
            .getSingle();
        expect(emailState.state, 'est-new');
      },
    );

    // #967: sending `maxChanges` makes RFC 8620 §5.2's "cannot produce an
    // intermediate state" refusal reachable where it was not before. A server
    // that merely dislikes a bounded window must not cost a full resync of the
    // folder on every single cycle.
    test(
      'incremental sync retries unbounded before falling back to full sync',
      () async {
        final r = _makeRepos(
          httpClient: _mockJmapEmails(
            apiResponses: [
              // Call 1: the bounded request is refused …
              _cannotCalculateChanges(),
              // Call 2: … but the same state resolves fine unbounded.
              _emailChangesResponse(
                oldState: 'est-ancient',
                newState: 'est-new',
                updated: ['e-live'],
              ),
              // Call 3: Email/get for the one changed id.
              _emailGetOnly(
                state: 'est-new',
                list: [
                  _jmapEmail(id: 'e-live', mailboxId: 'mbx1', subject: 'live'),
                ],
              ),
            ],
          ),
        );
        await r.accounts.addAccount(_jmapAccount, 'pw');
        await r.db.into(r.db.syncStates).insertOnConflictUpdate(
              SyncStatesCompanion.insert(
                accountId: 'jmap-1',
                resourceType: 'JMAP:Email:mbx1',
                state: 'est-ancient',
                syncedAt: DateTime.now(),
              ),
            );
        // Fresh stamp so the 15-minutely reconcile pass stays out of the way.
        await r.db.into(r.db.syncStates).insertOnConflictUpdate(
              SyncStatesCompanion.insert(
                accountId: 'jmap-1',
                resourceType: 'JMAP:Reconcile:mbx1',
                state: DateTime.now().toIso8601String(),
                syncedAt: DateTime.now(),
              ),
            );

        await r.emails.syncEmails('jmap-1', 'mbx1');

        final subjects = (await r.emails.observeEmails('jmap-1', 'mbx1').first)
            .map((e) => e.subject)
            .toSet();
        expect(
          subjects,
          {'live'},
          reason: 'the unbounded retry must carry the sweep, not a full resync',
        );

        final state = await (r.db.select(r.db.syncStates)
              ..where((t) => t.resourceType.equals('JMAP:Email:mbx1')))
            .getSingle();
        expect(state.state, 'est-new');
      },
    );

    test(
      'incremental sync drops row that Email/get disclaims as notFound',
      () async {
        final r = _makeRepos(
          httpClient: _mockJmapEmails(
            apiResponses: [
              _emailChangesResponse(
                oldState: 'est1',
                newState: 'est2',
                updated: ['e-gone', 'e-live'],
              ),
              _emailGetOnly(
                state: 'est2',
                // e-gone omitted and disclaimed — server no longer has it.
                notFound: ['e-gone'],
                list: [
                  _jmapEmail(
                    id: 'e-live',
                    mailboxId: 'mbx1',
                    subject: 'live',
                  ),
                ],
              ),
            ],
          ),
        );
        await r.accounts.addAccount(_jmapAccount, 'pw');
        await r.db.into(r.db.emails).insertOnConflictUpdate(
              EmailsCompanion.insert(
                id: 'jmap-1:e-gone',
                accountId: 'jmap-1',
                mailboxPath: 'mbx1',
                uid: 0,
                receivedAt: DateTime(2024),
                srvJmapId: const Value('e-gone'),
              ),
            );
        await r.db.into(r.db.emails).insertOnConflictUpdate(
              EmailsCompanion.insert(
                id: 'jmap-1:e-live',
                accountId: 'jmap-1',
                mailboxPath: 'mbx1',
                uid: 0,
                receivedAt: DateTime(2024),
                srvJmapId: const Value('e-live'),
              ),
            );
        await r.db.into(r.db.syncStates).insertOnConflictUpdate(
              SyncStatesCompanion.insert(
                accountId: 'jmap-1',
                resourceType: 'Email',
                state: 'est1',
                syncedAt: DateTime.now(),
              ),
            );
        await r.db.into(r.db.syncStates).insertOnConflictUpdate(
              SyncStatesCompanion.insert(
                accountId: 'jmap-1',
                resourceType: 'JMAP:Reconcile:mbx1',
                state: DateTime.now().toIso8601String(),
                syncedAt: DateTime.now(),
              ),
            );

        await r.emails.syncEmails('jmap-1', 'mbx1');

        expect(
          await (r.db.select(r.db.emails)
                ..where((t) => t.id.equals('jmap-1:e-gone')))
              .getSingleOrNull(),
          isNull,
        );
        expect(
          await (r.db.select(r.db.emails)
                ..where((t) => t.id.equals('jmap-1:e-live')))
              .getSingleOrNull(),
          isNotNull,
        );
      },
    );

    test(
      'periodic reconcile prunes rows missing from Email/query and '
      'backfills unknown sizes',
      () async {
        final r = _makeRepos(
          httpClient: _mockJmapEmails(
            apiResponses: [
              // Call 1: Email/changes reports nothing.
              _emailChangesResponse(oldState: 'est1', newState: 'est1'),
              // Call 2: reconcile pass Email/query — only e-live remains.
              {
                'sessionState': 'sess1',
                'methodResponses': [
                  [
                    'Email/query',
                    {
                      'accountId': 'acct1',
                      'ids': ['e-live'],
                      'total': 1,
                    },
                    '0',
                  ],
                ],
              },
              // Call 3: reconcile pass Email/get for keywords on the surviving
              // local row (e-live). Server-side keywords are empty, matching
              // the seeded row's default isSeen=false / isFlagged=false.
              {
                'sessionState': 'sess1',
                'methodResponses': [
                  [
                    'Email/get',
                    {
                      'accountId': 'acct1',
                      'state': 'est1',
                      'list': [
                        {
                          'id': 'e-live',
                          'keywords': <String, dynamic>{},
                          'size': 4321,
                        },
                      ],
                    },
                    '0',
                  ],
                ],
              },
            ],
          ),
        );
        await r.accounts.addAccount(_jmapAccount, 'pw');
        await r.db.into(r.db.emails).insertOnConflictUpdate(
              EmailsCompanion.insert(
                id: 'jmap-1:e-live',
                accountId: 'jmap-1',
                mailboxPath: 'mbx1',
                uid: 0,
                receivedAt: DateTime(2024),
                srvJmapId: const Value('e-live'),
              ),
            );
        // Server-side gone but no destroyed/updated hit us (the exact bug in
        // #262). Reconcile should still find and prune it.
        await r.db.into(r.db.emails).insertOnConflictUpdate(
              EmailsCompanion.insert(
                id: 'jmap-1:e-ghost',
                accountId: 'jmap-1',
                mailboxPath: 'mbx1',
                uid: 0,
                receivedAt: DateTime(2024),
                srvJmapId: const Value('e-ghost'),
              ),
            );
        await r.db.into(r.db.syncStates).insertOnConflictUpdate(
              SyncStatesCompanion.insert(
                accountId: 'jmap-1',
                resourceType: 'Email',
                state: 'est1',
                syncedAt: DateTime.now(),
              ),
            );
        // No recorded server id: unknown, not missing, so it is kept.
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'jmap-1:e-unknown',
                accountId: 'jmap-1',
                mailboxPath: 'mbx1',
                uid: 0,
                receivedAt: DateTime(2024),
              ),
            );
        // No JMAP:Reconcile:mbx1 row → reconcile pass runs.

        await r.emails.syncEmails('jmap-1', 'mbx1');

        expect(
          await (r.db.select(r.db.emails)
                ..where((t) => t.id.equals('jmap-1:e-ghost')))
              .getSingleOrNull(),
          isNull,
        );
        expect(
          await (r.db.select(r.db.emails)
                ..where((t) => t.id.equals('jmap-1:e-live')))
              .getSingleOrNull(),
          isNotNull,
        );
        expect(await r.emails.getEmail('jmap-1:e-unknown'), isNotNull);
        // The row cached without a size (before schema v64) gets one.
        final live = await r.emails.getEmail('jmap-1:e-live');
        expect(live!.size, 4321);
        final recon = await (r.db.select(r.db.syncStates)
              ..where((t) => t.resourceType.equals('JMAP:Reconcile:mbx1')))
            .getSingle();
        expect(recon.state, isNotEmpty);
      },
    );

    test(
      'periodic reconcile is throttled to at most once per interval',
      () async {
        // Only 1 mocked response — a second network call for reconcile would
        // wrap around and mismatch. The throttle must prevent that.
        final r = _makeRepos(
          httpClient: _mockJmapEmails(
            apiResponses: [
              _emailChangesResponse(oldState: 'est1', newState: 'est1'),
            ],
          ),
        );
        await r.accounts.addAccount(_jmapAccount, 'pw');
        await r.db.into(r.db.syncStates).insertOnConflictUpdate(
              SyncStatesCompanion.insert(
                accountId: 'jmap-1',
                resourceType: 'Email',
                state: 'est1',
                syncedAt: DateTime.now(),
              ),
            );
        final freshTimestamp = DateTime.now()
            .subtract(const Duration(minutes: 5))
            .toIso8601String();
        await r.db.into(r.db.syncStates).insertOnConflictUpdate(
              SyncStatesCompanion.insert(
                accountId: 'jmap-1',
                resourceType: 'JMAP:Reconcile:mbx1',
                state: freshTimestamp,
                syncedAt: DateTime.now(),
              ),
            );

        await r.emails.syncEmails('jmap-1', 'mbx1');

        final recon = await (r.db.select(r.db.syncStates)
              ..where((t) => t.resourceType.equals('JMAP:Reconcile:mbx1')))
            .getSingle();
        expect(
          recon.state,
          freshTimestamp,
          reason: 'reconcile ran again when it should have been throttled',
        );
      },
    );
  });

  group('JMAP verifySyncReliability batches Email/get', () {
    test(
      'chunks flag verification so a large mailbox never sends one huge '
      'Email/get (see #513)',
      () async {
        // 600 server ids > _jmapPageSize (500) forces at least two batches.
        const total = 600;
        final serverIds = [for (var i = 0; i < total; i++) 'e$i'];
        // One local row disagrees with the server, and it lives in the second
        // batch (index >= 500) so we prove mismatches aggregate across pages.
        const mismatchIndex = 550;

        final getBatchSizes = <int>[];
        final client = MockClient((req) async {
          if (req.url.path.contains('well-known')) {
            return http.Response(
              jsonEncode({
                'apiUrl': 'https://jmap.example.com/api/',
                'accounts': {'acct1': {}},
                'primaryAccounts': {
                  'urn:ietf:params:jmap:core': 'acct1',
                  'urn:ietf:params:jmap:mail': 'acct1',
                },
                'capabilities': {},
                'username': 'alice@example.com',
                'state': 'sess1',
              }),
              200,
            );
          }
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          final call = (body['methodCalls'] as List).first as List;
          final method = call[0] as String;
          final args = call[1] as Map<String, dynamic>;
          if (method == 'Email/query') {
            final position = (args['position'] as int?) ?? 0;
            final limit = args['limit'] as int;
            final page = serverIds.skip(position).take(limit).toList();
            return http.Response(
              jsonEncode({
                'sessionState': 'sess1',
                'methodResponses': [
                  [
                    'Email/query',
                    {'accountId': 'acct1', 'ids': page, 'total': total},
                    '0',
                  ],
                ],
              }),
              200,
            );
          }
          // Email/get for keywords — record the batch size and echo each id
          // back with its (unseen, unflagged) server keywords.
          final ids = List<String>.from(args['ids'] as List);
          getBatchSizes.add(ids.length);
          return http.Response(
            jsonEncode({
              'sessionState': 'sess1',
              'methodResponses': [
                [
                  'Email/get',
                  {
                    'accountId': 'acct1',
                    'list': [
                      for (final id in ids)
                        {'id': id, 'keywords': <String, dynamic>{}},
                    ],
                  },
                  '0',
                ],
              ],
            }),
            200,
          );
        });

        final r = _makeRepos(httpClient: client);
        await r.accounts.addAccount(_jmapAccount, 'pw');
        for (var i = 0; i < total; i++) {
          await r.db.into(r.db.emails).insert(
                EmailsCompanion.insert(
                  id: 'jmap-1:e$i',
                  accountId: 'jmap-1',
                  mailboxPath: 'mbx1',
                  uid: i,
                  receivedAt: DateTime(2024),
                  // Server reports every mail as unseen; only this row claims
                  // to be seen locally, so exactly one mismatch is expected.
                  isSeen: Value(i == mismatchIndex),
                  srvJmapId: Value('e$i'),
                ),
              );
        }

        final result = await r.emails.verifySyncReliability('jmap-1', 'mbx1');

        // Every Email/get stayed within the page size — no single oversized
        // request that a server could reject with requestTooLarge.
        expect(getBatchSizes.length, greaterThan(1));
        expect(getBatchSizes.every((n) => n <= 500), isTrue);
        expect(getBatchSizes.reduce((a, b) => a + b), total);

        // The mismatch in the second batch was still detected.
        expect(result.flagMismatches, hasLength(1));
        expect(result.flagMismatches.single.id, 'jmap-1:e$mismatchIndex');
        expect(result.flagMismatches.single.localSeen, isTrue);
        expect(result.flagMismatches.single.serverSeen, isFalse);
      },
    );
  });

  group('JMAP setFlag / moveEmail / deleteEmail enqueue pending_changes', () {
    Future<void> seedJmapEmail(
      AppDatabase db,
      AccountRepositoryImpl accounts,
    ) async {
      await accounts.addAccount(_jmapAccount, 'pw');
      await db.into(db.emails).insert(
            EmailsCompanion.insert(
              id: 'jmap-1:e1',
              accountId: 'jmap-1',
              mailboxPath: 'mbx1',
              uid: 0,
              receivedAt: DateTime(2024),
              srvJmapId: const Value('e1'),
            ),
          );
    }

    test(
      'setFlag seen enqueues flag_seen change and updates local DB',
      () async {
        final r = _makeRepos();
        await seedJmapEmail(r.db, r.accounts);

        await r.emails.setFlag('jmap-1:e1', seen: true);

        final changes = await r.db.select(r.db.pendingChanges).get();
        expect(changes, hasLength(1));
        expect(changes.first.changeType, 'flag_seen');
        expect(changes.first.payload, contains('true'));

        final email = await r.emails.getEmail('jmap-1:e1');
        expect(email?.isSeen, isTrue);
      },
    );

    test('setFlag flagged enqueues flag_flagged change', () async {
      final r = _makeRepos();
      await seedJmapEmail(r.db, r.accounts);

      await r.emails.setFlag('jmap-1:e1', flagged: true);

      final changes = await r.db.select(r.db.pendingChanges).get();
      expect(changes.first.changeType, 'flag_flagged');
    });

    test(
      'moveEmail enqueues move change and updates local mailbox path',
      () async {
        final r = _makeRepos();
        await seedJmapEmail(r.db, r.accounts);

        await r.emails.moveEmail('jmap-1:e1', 'mbx2');

        final changes = await r.db.select(r.db.pendingChanges).get();
        expect(changes.first.changeType, 'move');
        expect(changes.first.payload, contains('mbx2'));

        final email = await r.emails.getEmail('jmap-1:e1');
        expect(email, isNotNull);
        expect(email?.mailboxPath, 'mbx2');
      },
    );

    test(
      'deleteEmail enqueues delete change and removes email from local DB',
      () async {
        final r = _makeRepos();
        await seedJmapEmail(r.db, r.accounts);

        await r.emails.deleteEmail('jmap-1:e1');

        final changes = await r.db.select(r.db.pendingChanges).get();
        expect(changes.first.changeType, 'delete');
        expect(await r.emails.getEmail('jmap-1:e1'), isNull);
      },
    );
  });

  group('JMAP flushPendingChanges', () {
    http.Client mockFlush(int apiStatus) {
      return MockClient((req) async {
        if (req.url.path.contains('well-known')) {
          return http.Response(
            jsonEncode({
              'apiUrl': 'https://jmap.example.com/api/',
              'accounts': {
                'acct1': {'name': 'alice@example.com', 'isPersonal': true},
              },
              'primaryAccounts': {
                'urn:ietf:params:jmap:core': 'acct1',
                'urn:ietf:params:jmap:mail': 'acct1',
              },
              'capabilities': {},
              'username': 'alice@example.com',
              'state': 'sess1',
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({
            'sessionState': 's1',
            'methodResponses': [
              [
                'Email/set',
                {'accountId': 'acct1', 'updated': {}, 'destroyed': []},
                '0',
              ],
            ],
          }),
          apiStatus,
        );
      });
    }

    /// Session as [mockFlush]; every API call answers `Email/set` with
    /// [setResult], or throws [apiError] when given.
    http.Client mockSetResult(
      Map<String, dynamic> setResult, {
      Object? apiError,
      List<String>? calls,
    }) {
      return MockClient((req) async {
        if (req.url.path.contains('well-known')) {
          return http.Response(
            jsonEncode({
              'apiUrl': 'https://jmap.example.com/api/',
              'accounts': {'acct1': {}},
              'primaryAccounts': {
                'urn:ietf:params:jmap:core': 'acct1',
                'urn:ietf:params:jmap:mail': 'acct1',
              },
              'capabilities': {},
              'username': 'alice@example.com',
              'state': 'sess1',
            }),
            200,
          );
        }
        calls?.add(req.body);
        if (apiError != null) throw apiError;
        return http.Response(
          jsonEncode({
            'sessionState': 's1',
            'methodResponses': [
              [
                'Email/set',
                {'accountId': 'acct1', ...setResult},
                '0',
              ],
            ],
          }),
          200,
        );
      });
    }

    Future<void> seedChange(
      AppDatabase db,
      AccountRepositoryImpl accounts, {
      String changeType = 'flag_seen',
      String payload = '{"seen":true}',
    }) async {
      await accounts.addAccount(_jmapAccount, 'pw');
      await db.into(db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'jmap-1',
              resourceType: 'Email',
              resourceId: 'jmap-1:e1',
              changeType: changeType,
              payload:
                  jsonEncode({...jsonDecode(payload) as Map, 'jmapId': 'e1'}),
              createdAt: DateTime.now(),
            ),
          );
    }

    test('no-op when no pending changes', () async {
      final r = _makeRepos(httpClient: mockFlush(200));
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.emails.flushPendingChanges('jmap-1', 'pw');
      expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);
    });

    test(
        'a change with no JMAP id stamped whose row is gone is not sent and '
        'stays queued with its error', () async {
      final calls = <String>[];
      final r = _makeRepos(httpClient: mockSetResult({}, calls: calls));
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'jmap-1',
              resourceType: 'Email',
              resourceId: 'jmap-1:~gone',
              changeType: 'flag_seen',
              payload: '{"seen":true}',
              createdAt: DateTime.now(),
            ),
          );

      await r.emails.flushPendingChanges('jmap-1', 'pw');

      expect(calls, isEmpty);
      final change = await r.db.select(r.db.pendingChanges).getSingle();
      expect(change.lastError, contains('No server id'));
    });

    test('a JMAP row without a server id parks its change', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'jmap-1:~x',
              accountId: 'jmap-1',
              mailboxPath: 'mbx1',
              uid: 0,
              receivedAt: DateTime(2024),
            ),
          );

      await r.emails.setFlag('jmap-1:~x', seen: true);

      // Folded, and sent once the server copy is matched (SYNC-REDESIGN.md
      // §6); its server value stays the server's.
      final change = await r.db.select(r.db.pendingChanges).getSingle();
      expect(change.state, 'parked');
      expect((await r.emails.getEmail('jmap-1:~x'))!.isSeen, isTrue);
      expect(await r.emails.flushPendingChanges('jmap-1', 'pw'), 0);
    });

    test('sends flag_seen and removes change on success', () async {
      final r = _makeRepos(httpClient: mockFlush(200));
      await seedChange(r.db, r.accounts);

      await r.emails.flushPendingChanges('jmap-1', 'pw');

      expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);
    });

    test('sends flag_flagged and removes change on success', () async {
      final r = _makeRepos(httpClient: mockFlush(200));
      await seedChange(
        r.db,
        r.accounts,
        changeType: 'flag_flagged',
        payload: '{"flagged":true}',
      );

      await r.emails.flushPendingChanges('jmap-1', 'pw');

      expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);
    });

    test('sends move and removes change on success', () async {
      final r = _makeRepos(httpClient: mockFlush(200));
      await seedChange(
        r.db,
        r.accounts,
        changeType: 'move',
        payload: '{"src":"mbx1","dest":"mbx2"}',
      );

      await r.emails.flushPendingChanges('jmap-1', 'pw');

      expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);
    });

    // A queued move carries the folder the row sat in when it was enqueued.
    // Patching `mailboxIds/dest: true` + `mailboxIds/src: null` leaves the mail
    // in two folders when that `src` has gone stale, so the move must set
    // `mailboxIds` outright instead (#910).
    test('move replaces mailboxIds instead of unsetting the queued src',
        () async {
      Map<String, dynamic>? capturedUpdate;
      final client = MockClient((req) async {
        if (req.url.path.contains('well-known')) {
          return http.Response(
            jsonEncode({
              'apiUrl': 'https://jmap.example.com/api/',
              'accounts': {'acct1': {}},
              'primaryAccounts': {
                'urn:ietf:params:jmap:core': 'acct1',
                'urn:ietf:params:jmap:mail': 'acct1',
              },
              'capabilities': {},
              'username': 'alice@example.com',
              'state': 'sess1',
            }),
            200,
          );
        }
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        final call = (body['methodCalls'] as List).first as List;
        final args = call[1] as Map<String, dynamic>;
        final update = args['update'] as Map<String, dynamic>;
        capturedUpdate = update['e1'] as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'sessionState': 's1',
            'methodResponses': [
              [
                'Email/set',
                {'accountId': 'acct1', 'updated': {}},
                '0',
              ],
            ],
          }),
          200,
        );
      });

      final r = _makeRepos(httpClient: client);
      await seedChange(
        r.db,
        r.accounts,
        changeType: 'move',
        payload: '{"src":"mbx1","dest":"mbx2"}',
      );

      await r.emails.flushPendingChanges('jmap-1', 'pw');

      expect(capturedUpdate, {
        'mailboxIds': {'mbx2': true},
      });
    });

    test('sends delete and removes change on success', () async {
      final r = _makeRepos(httpClient: mockFlush(200));
      await seedChange(r.db, r.accounts, changeType: 'delete', payload: '{}');

      await r.emails.flushPendingChanges('jmap-1', 'pw');

      expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);
    });

    test('records attempt count and error on API failure', () async {
      final r = _makeRepos(httpClient: mockFlush(500));
      await seedChange(r.db, r.accounts);

      await r.emails.flushPendingChanges('jmap-1', 'pw');

      final changes = await r.db.select(r.db.pendingChanges).get();
      expect(changes, hasLength(1));
      expect(changes.first.attempts, 1);
      expect(changes.first.lastError, isNotNull);
    });

    test('Email/set omits ifInState and leaves the checkpoint untouched (#746)',
        () async {
      late Map<String, dynamic> capturedBody;
      final client = MockClient((req) async {
        if (req.url.path.contains('well-known')) {
          return http.Response(
            jsonEncode({
              'apiUrl': 'https://jmap.example.com/api/',
              'accounts': {'acct1': {}},
              'primaryAccounts': {
                'urn:ietf:params:jmap:core': 'acct1',
                'urn:ietf:params:jmap:mail': 'acct1',
              },
              'capabilities': {},
              'username': 'alice@example.com',
              'state': 'sess1',
            }),
            200,
          );
        }
        capturedBody = jsonDecode(req.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'sessionState': 's1',
            'methodResponses': [
              [
                'Email/set',
                {'accountId': 'acct1', 'newState': 'est2', 'updated': {}},
                '0',
              ],
            ],
          }),
          200,
        );
      });

      final r = _makeRepos(httpClient: client);
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.db.into(r.db.syncStates).insertOnConflictUpdate(
            SyncStatesCompanion.insert(
              accountId: 'jmap-1',
              resourceType: 'Email',
              state: 'est1',
              syncedAt: DateTime.now(),
            ),
          );
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'jmap-1',
              resourceType: 'Email',
              resourceId: 'jmap-1:e1',
              changeType: 'flag_seen',
              payload: '{"seen":true,"jmapId":"e1"}',
              createdAt: DateTime.now(),
            ),
          );

      await r.emails.flushPendingChanges('jmap-1', 'pw');

      final firstCall =
          (capturedBody['methodCalls'] as List<dynamic>).first as List<dynamic>;
      final args = firstCall[1] as Map<String, dynamic>;
      // No ifInState precondition — that is what made a routine move fail with
      // stateMismatch when the account state had moved on (issue #746).
      expect(args.containsKey('ifInState'), isFalse);

      // The set's newState ('est2') is NOT adopted as our checkpoint (that was
      // only safe with ifInState); it stays at 'est1' and the next
      // Email/changes sync reconciles this mutation with concurrent changes.
      final states = await r.db.select(r.db.syncStates).get();
      expect(states.single.state, 'est1');
    });

    test(
      'a move goes out without ifInState even with a cached checkpoint (#746)',
      () async {
        // The regression, on the exact change type from the issue: a queued
        // move used to send the cached Email state as ifInState and fail with
        // stateMismatch when an unrelated change had advanced it. It must now
        // carry no precondition and apply cleanly. (Capturing the body makes
        // this fail on the pre-refactor code, which sent ifInState='est1'.)
        late Map<String, dynamic> capturedBody;
        final client = MockClient((req) async {
          if (req.url.path.contains('well-known')) {
            return http.Response(
              jsonEncode({
                'apiUrl': 'https://jmap.example.com/api/',
                'accounts': {'acct1': {}},
                'primaryAccounts': {
                  'urn:ietf:params:jmap:core': 'acct1',
                  'urn:ietf:params:jmap:mail': 'acct1',
                },
                'capabilities': {},
                'username': 'alice@example.com',
                'state': 'sess1',
              }),
              200,
            );
          }
          capturedBody = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode({
              'sessionState': 's1',
              'methodResponses': [
                [
                  'Email/set',
                  {'accountId': 'acct1', 'updated': {}},
                  '0',
                ],
              ],
            }),
            200,
          );
        });

        final r = _makeRepos(httpClient: client);
        await r.accounts.addAccount(_jmapAccount, 'pw');
        await r.db.into(r.db.syncStates).insertOnConflictUpdate(
              SyncStatesCompanion.insert(
                accountId: 'jmap-1',
                resourceType: 'Email',
                state: 'est1',
                syncedAt: DateTime.now(),
              ),
            );
        await r.db.into(r.db.pendingChanges).insert(
              PendingChangesCompanion.insert(
                accountId: 'jmap-1',
                resourceType: 'Email',
                resourceId: 'jmap-1:e1',
                changeType: 'move',
                payload: '{"src":"mbx1","dest":"mbxJunk","jmapId":"e1"}',
                createdAt: DateTime.now(),
              ),
            );

        await r.emails.flushPendingChanges('jmap-1', 'pw');

        // The move's Email/set carried no ifInState precondition...
        final setArgs = ((capturedBody['methodCalls'] as List<dynamic>).first
            as List<dynamic>)[1] as Map<String, dynamic>;
        expect(setArgs.containsKey('ifInState'), isFalse);
        // ...applied and removed from the queue (never parked with an error)...
        expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);
        // ...and the checkpoint is left untouched for the next sync.
        expect(
          (await r.db.select(r.db.syncStates).get()).single.state,
          'est1',
        );
      },
    );

    test(
      'marks change failed immediately on notUpdated (permanent error)',
      () async {
        final client = MockClient((req) async {
          if (req.url.path.contains('well-known')) {
            return http.Response(
              jsonEncode({
                'apiUrl': 'https://jmap.example.com/api/',
                'accounts': {'acct1': {}},
                'primaryAccounts': {
                  'urn:ietf:params:jmap:core': 'acct1',
                  'urn:ietf:params:jmap:mail': 'acct1',
                },
                'capabilities': {},
                'username': 'alice@example.com',
                'state': 'sess1',
              }),
              200,
            );
          }
          // Server responds with notUpdated — permanent per-item error
          return http.Response(
            jsonEncode({
              'sessionState': 's1',
              'methodResponses': [
                [
                  'Email/set',
                  {
                    'accountId': 'acct1',
                    'notUpdated': {
                      'e1': {'type': 'notFound'},
                    },
                  },
                  '0',
                ],
              ],
            }),
            200,
          );
        });

        final r = _makeRepos(httpClient: client);
        await r.accounts.addAccount(_jmapAccount, 'pw');
        await r.db.into(r.db.pendingChanges).insert(
              PendingChangesCompanion.insert(
                accountId: 'jmap-1',
                resourceType: 'Email',
                resourceId: 'jmap-1:e1',
                changeType: 'flag_seen',
                payload: '{"seen":true,"jmapId":"e1"}',
                createdAt: DateTime.now(),
              ),
            );

        await r.emails.flushPendingChanges('jmap-1', 'pw');

        // Permanent error — no retries, but kept as a failed change.
        final change = (await r.db.select(r.db.pendingChanges).get()).single;
        expect(change.state, 'failed');
        expect(change.attempts, 1);
        expect(change.lastError, contains('notFound'));
        final failed = await r.emails.observeFailedMutations('jmap-1').first;
        expect(failed.single.failed, isTrue);
      },
    );

    test('notFound for a delete counts as applied: the mail is gone', () async {
      final r = _makeRepos(
        httpClient: mockSetResult({
          'notDestroyed': {
            'e1': {'type': 'notFound'},
          },
        }),
      );
      await seedChange(r.db, r.accounts, changeType: 'delete', payload: '{}');

      final applied = await r.emails.flushPendingChanges('jmap-1', 'pw');

      expect(applied, 1);
      expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);
    });

    test('a forbidden delete is kept as failed', () async {
      final r = _makeRepos(
        httpClient: mockSetResult({
          'notDestroyed': {
            'e1': {'type': 'forbidden'},
          },
        }),
      );
      await seedChange(r.db, r.accounts, changeType: 'delete', payload: '{}');

      expect(await r.emails.flushPendingChanges('jmap-1', 'pw'), 0);

      final change = (await r.db.select(r.db.pendingChanges).get()).single;
      expect(change.state, 'failed');
      expect(change.lastError, contains('forbidden'));
    });

    test('a network error charges no attempt and stops the flush', () async {
      final calls = <String>[];
      final r = _makeRepos(
        httpClient: mockSetResult(
          const {},
          apiError: http.ClientException('Connection closed'),
          calls: calls,
        ),
      );
      await seedChange(r.db, r.accounts);
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'jmap-1',
              resourceType: 'Email',
              resourceId: 'jmap-1:e2',
              changeType: 'flag_seen',
              payload: '{"seen":true,"jmapId":"e2"}',
              createdAt: DateTime.now(),
            ),
          );

      expect(await r.emails.flushPendingChanges('jmap-1', 'pw'), 0);

      // Only the first change was tried. It keeps its claim (the request
      // may have landed) but is charged nothing beyond it; the second one
      // was never touched.
      expect(calls, hasLength(1));
      final changes = await (r.db.select(r.db.pendingChanges)
            ..orderBy([(t) => OrderingTerm.asc(t.id)]))
          .get();
      expect(changes.map((c) => c.attempts), [1, 0]);
      expect(changes.first.lastError, contains('Connection closed'));
      expect(changes.map((c) => c.state), ['pending', 'pending']);

      // Another network error does not move it towards giving up.
      await r.emails.flushPendingChanges('jmap-1', 'pw');
      expect(
        (await r.db.select(r.db.pendingChanges).get()).first.attempts,
        1,
      );
    });

    for (final (type, back) in [('forbidden', true), ('notFound', false)]) {
      test('a move rejected as $type ${back ? 'goes back' : 'stays'}',
          () async {
        final r = _makeRepos(
          httpClient: mockSetResult({
            'notUpdated': {
              'e1': {'type': type},
            },
          }),
        );
        await r.accounts.addAccount(_jmapAccount, 'pw');
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'jmap-1:e1',
                accountId: 'jmap-1',
                mailboxPath: 'mbx-inbox',
                uid: 0,
                receivedAt: DateTime(2024),
                srvJmapId: const Value('e1'),
              ),
            );
        await r.emails.moveEmail('jmap-1:e1', 'mbx-archive');

        await r.emails.flushPendingChanges('jmap-1', 'pw');

        expect(
          (await r.db.select(r.db.pendingChanges).getSingle()).state,
          'failed',
        );
        // `notFound`: the mail is gone; its row goes with the change's
        // fold (the failed change stays listed).
        expect(
          (await r.emails.getEmail('jmap-1:e1'))?.mailboxPath,
          back ? 'mbx-inbox' : isNull,
        );
      });
    }

    test('after a JMAP timeout, Undo queues a reverse move (#1048)', () async {
      final r = _makeRepos(
        httpClient: mockSetResult(
          const {},
          apiError: TimeoutException('no answer'),
        ),
      );
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'jmap-1:e1',
              accountId: 'jmap-1',
              mailboxPath: 'mbx-inbox',
              uid: 0,
              receivedAt: DateTime(2024),
              srvJmapId: const Value('e1'),
            ),
          );
      await r.emails.moveEmail('jmap-1:e1', 'mbx-archive');

      await r.emails.flushPendingChanges('jmap-1', 'pw');

      // The MOVE may have landed: it must not be cancelled …
      expect(await r.emails.cancelPendingChange('jmap-1:e1', 'move'), isFalse);
      // … so Undo's move back is queued after it.
      await r.emails.moveEmail('jmap-1:e1', 'mbx-inbox');
      final moves = await (r.db.select(r.db.pendingChanges)
            ..orderBy([(t) => OrderingTerm.asc(t.id)]))
          .get();
      expect(
        moves.map((c) => (jsonDecode(c.payload) as Map)['dest']),
        ['mbx-archive', 'mbx-inbox'],
      );
    });

    test('a change is stuck after max attempts (5)', () async {
      final r = _makeRepos(httpClient: mockFlush(500));
      await r.accounts.addAccount(_jmapAccount, 'pw');
      // Seed a change already at attempts=4 (one below the eviction threshold)
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'jmap-1',
              resourceType: 'Email',
              resourceId: 'jmap-1:e1',
              changeType: 'flag_seen',
              payload: '{"seen":true,"jmapId":"e1"}',
              createdAt: DateTime.now(),
              attempts: const Value(4),
            ),
          );

      await r.emails.flushPendingChanges('jmap-1', 'pw');

      // 4+1 = 5 = _maxChangeAttempts → stuck: kept and retried later.
      final change = (await r.db.select(r.db.pendingChanges).get()).single;
      expect(change.state, 'stuck');
      expect(change.attempts, 5);
    });

    test(
      'snooze creates Snoozed folder via Mailbox/set when dest is Snoozed',
      () async {
        final List<Map<String, dynamic>> capturedBodies = [];
        final client = MockClient((req) async {
          if (req.url.path.contains('well-known')) {
            return http.Response(
              jsonEncode({
                'apiUrl': 'https://jmap.example.com/api/',
                'accounts': {
                  'acct1': {'name': 'alice@example.com', 'isPersonal': true},
                },
                'primaryAccounts': {
                  'urn:ietf:params:jmap:core': 'acct1',
                  'urn:ietf:params:jmap:mail': 'acct1',
                },
                'capabilities': {},
                'username': 'alice@example.com',
                'state': 'sess1',
              }),
              200,
            );
          }
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          capturedBodies.add(body);
          final calls = body['methodCalls'] as List;
          final methodName = (calls.first as List)[0] as String;
          if (methodName == 'Mailbox/get') {
            // The server has no Snoozed mailbox yet.
            return http.Response(
              jsonEncode({
                'sessionState': 's1',
                'methodResponses': [
                  [
                    'Mailbox/get',
                    {'accountId': 'acct1', 'list': <dynamic>[]},
                    '0',
                  ],
                ],
              }),
              200,
            );
          }
          if (methodName == 'Mailbox/set') {
            final args = (calls.first as List)[1] as Map<String, dynamic>;
            final key = (args['create'] as Map<String, dynamic>).keys.single;
            return http.Response(
              jsonEncode({
                'sessionState': 's1',
                'methodResponses': [
                  [
                    'Mailbox/set',
                    {
                      'accountId': 'acct1',
                      'created': {
                        key: {'id': 'mbx-snoozed'},
                      },
                    },
                    '0',
                  ],
                ],
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode({
              'sessionState': 's1',
              'methodResponses': [
                [
                  'Email/set',
                  {'accountId': 'acct1', 'updated': {}},
                  '0',
                ],
              ],
            }),
            200,
          );
        });

        final r = _makeRepos(httpClient: client);
        await seedChange(
          r.db,
          r.accounts,
          changeType: 'snooze',
          payload: jsonEncode({
            'uid': 0,
            'src': 'mbx-inbox',
            'dest': 'Snoozed',
            'until': '2026-05-10T15:00:00.000',
          }),
        );
        // The local Snoozed folder the snooze waits for, with its queued
        // create (as `snoozeEmail` and the v75 migration queue it).
        await MailboxStateWriter(r.db).ensureLocal(
          accountId: 'jmap-1',
          path: 'Snoozed',
          name: 'Snoozed',
          role: 'snoozed',
        );

        await r.emails.flushPendingChanges('jmap-1', 'pw');

        // Both applied: the snooze is gone from the queue, the folder
        // create waits (acked) for a folder listing to confirm it.
        expect(
          (await r.db.select(r.db.pendingChanges).get())
              .map((c) => (c.changeType, c.state)),
          [('create_mailbox', 'acked')],
        );

        // Look the folder up, create it (Mailbox/set), then Email/set into it.
        String method(int i) =>
            ((capturedBodies[i]['methodCalls'] as List).first as List)[0]
                as String;
        expect(capturedBodies, hasLength(3));
        expect(method(0), 'Mailbox/get');
        expect(method(1), 'Mailbox/set');
        expect(method(2), 'Email/set');

        // The Email/set uses the newly created mailbox ID.
        final secondCallArgs = ((capturedBodies[2]['methodCalls'] as List).first
            as List)[1] as Map<String, dynamic>;
        final update = (secondCallArgs['update'] as Map<String, dynamic>)['e1']
            as Map<String, dynamic>;
        expect(update['mailboxIds/mbx-snoozed'], true);
      },
    );

    test(
      'snooze uses existing mailbox ID when dest is already a JMAP ID',
      () async {
        final r = _makeRepos(httpClient: mockFlush(200));
        await seedChange(
          r.db,
          r.accounts,
          changeType: 'snooze',
          payload: jsonEncode({
            'uid': 0,
            'src': 'mbx-inbox',
            'dest': 'mbx-snoozed',
            'until': '2026-05-10T15:00:00.000',
          }),
        );

        await r.emails.flushPendingChanges('jmap-1', 'pw');

        // Change applied without needing Mailbox/set (dest was already a valid ID).
        expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);
      },
    );
  });

  group('JMAP syncEmails body caching', () {
    Map<String, dynamic> jmapEmailWithBody({
      required String id,
      required String mailboxId,
      String? textContent,
      String? htmlContent,
    }) =>
        {
          ..._jmapEmail(id: id, mailboxId: mailboxId),
          'textBody': [
            if (textContent != null) {'partId': 'text1', 'type': 'text/plain'},
          ],
          'htmlBody': [
            if (htmlContent != null) {'partId': 'html1', 'type': 'text/html'},
          ],
          'bodyValues': {
            if (textContent != null)
              'text1': {
                'value': textContent,
                'isEncodingProblem': false,
                'isTruncated': false,
              },
            if (htmlContent != null)
              'html1': {
                'value': htmlContent,
                'isEncodingProblem': false,
                'isTruncated': false,
              },
          },
          'attachments': [],
        };

    test('full sync caches bodies when bodyValues are present', () async {
      final r = _makeRepos(
        httpClient: _mockJmapEmails(
          apiResponses: _fullSyncResponses(
            state: 'est1',
            pages: [
              [
                jmapEmailWithBody(
                  id: 'e1',
                  mailboxId: 'mbx1',
                  textContent: 'Hello text',
                  htmlContent: '<p>Hello</p>',
                ),
              ],
            ],
          ),
        ),
      );
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.emails.syncEmails('jmap-1', 'mbx1');

      final bodies = await r.db.select(r.db.emailBodies).get();
      expect(bodies, hasLength(1));
      expect(bodies.first.textBody, 'Hello text');
      expect(bodies.first.htmlBody, '<p>Hello</p>');
    });

    test('full sync does not write body row when bodyValues absent', () async {
      final r = _makeRepos(
        httpClient: _mockJmapEmails(
          apiResponses: _fullSyncResponses(
            state: 'est1',
            pages: [
              [_jmapEmail(id: 'e1', mailboxId: 'mbx1')],
            ],
          ),
        ),
      );
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.emails.syncEmails('jmap-1', 'mbx1');

      final bodies = await r.db.select(r.db.emailBodies).get();
      expect(bodies, isEmpty);
    });
  });

  group('JMAP sendEmail', () {
    http.Client mockSend({
      int sessionStatus = 200,
      int apiStatus = 200,
      Map<String, dynamic>? emailSetResult,
      Map<String, dynamic>? submissionResult,
      List<Map<String, dynamic>>? identities,
      List<String>? capturedBodies,
    }) {
      return MockClient((req) async {
        capturedBodies?.add(req.body);
        if (req.url.path.contains('well-known')) {
          return http.Response(
            jsonEncode({
              'apiUrl': 'https://jmap.example.com/api/',
              'accounts': {'acct1': {}},
              'primaryAccounts': {
                'urn:ietf:params:jmap:core': 'acct1',
                'urn:ietf:params:jmap:mail': 'acct1',
              },
              'capabilities': {
                'urn:ietf:params:jmap:core': {},
                'urn:ietf:params:jmap:mail': {},
                'urn:ietf:params:jmap:submission': {},
              },
              'username': 'alice@example.com',
              'state': 'sess1',
            }),
            sessionStatus,
          );
        }
        // First API call is Identity/get; respond with the configured
        // identities (a single alice@example.com identity by default).
        if (req.body.contains('Identity/get')) {
          return http.Response(
            jsonEncode({
              'sessionState': 's1',
              'methodResponses': [
                [
                  'Identity/get',
                  {
                    'accountId': 'acct1',
                    'state': 'id1',
                    'list': identities ??
                        [
                          {'id': 'identity1', 'email': 'alice@example.com'},
                        ],
                  },
                  'i',
                ],
              ],
            }),
            apiStatus,
          );
        }
        if (req.body.contains('Email/set')) {
          return http.Response(
            jsonEncode({
              'sessionState': 's1',
              'methodResponses': [
                [
                  'Email/set',
                  emailSetResult ??
                      {
                        'accountId': 'acct1',
                        'newState': 'est2',
                        'created': {
                          'em1': {'id': 'newEmailId1'},
                        },
                      },
                  '0',
                ],
              ],
            }),
            apiStatus,
          );
        }
        return http.Response(
          jsonEncode({
            'sessionState': 's1',
            'methodResponses': [
              [
                'EmailSubmission/set',
                submissionResult ??
                    {
                      'accountId': 'acct1',
                      'created': {
                        'sub1': {'id': 'subId1'},
                      },
                    },
                '1',
              ],
            ],
          }),
          apiStatus,
        );
      });
    }

    const draft = EmailDraft(
      from: EmailAddress(name: 'Alice', email: 'alice@example.com'),
      to: [EmailAddress(name: 'Bob', email: 'bob@example.com')],
      cc: [],
      subject: 'Hello',
      body: 'World',
    );

    test('sends email via EmailSubmission/set for JMAP accounts', () async {
      final r = _makeRepos(httpClient: mockSend());
      await r.accounts.addAccount(_jmapAccount, 'pw');

      await r.emails.sendEmail('jmap-1', draft);
      // No exception = success; IMAP connections are not opened
    });

    test('throws when Email/set reports notCreated', () async {
      final r = _makeRepos(
        httpClient: mockSend(
          emailSetResult: {
            'accountId': 'acct1',
            'notCreated': {
              'em1': {'type': 'invalidProperties'},
            },
          },
        ),
      );
      await r.accounts.addAccount(_jmapAccount, 'pw');

      await expectLater(
        r.emails.sendEmail('jmap-1', draft),
        throwsA(isA<JmapException>()),
      );
    });

    test('throws when EmailSubmission/set reports notCreated', () async {
      final r = _makeRepos(
        httpClient: mockSend(
          submissionResult: {
            'accountId': 'acct1',
            'notCreated': {
              'sub1': {'type': 'invalidRecipients'},
            },
          },
        ),
      );
      await r.accounts.addAccount(_jmapAccount, 'pw');

      await expectLater(
        r.emails.sendEmail('jmap-1', draft),
        throwsA(isA<JmapException>()),
      );
    });

    test(
      'destroys the created Sent copy when EmailSubmission/set fails',
      () async {
        // When the server refuses the submission, the email created in the
        // Sent mailbox beforehand must be destroyed so a message that was
        // never actually sent does not linger in the Sent folder.
        final emailSetBodies = <Map<String, dynamic>>[];
        final client = MockClient((req) async {
          if (req.url.path.contains('well-known')) {
            return http.Response(
              jsonEncode({
                'apiUrl': 'https://jmap.example.com/api/',
                'accounts': {'acct1': {}},
                'primaryAccounts': {
                  'urn:ietf:params:jmap:core': 'acct1',
                  'urn:ietf:params:jmap:mail': 'acct1',
                },
                'capabilities': {
                  'urn:ietf:params:jmap:core': {},
                  'urn:ietf:params:jmap:mail': {},
                  'urn:ietf:params:jmap:submission': {},
                },
                'username': 'alice@example.com',
                'state': 'sess1',
              }),
              200,
            );
          }
          if (req.body.contains('Identity/get')) {
            return http.Response(
              jsonEncode({
                'sessionState': 's1',
                'methodResponses': [
                  [
                    'Identity/get',
                    {
                      'accountId': 'acct1',
                      'state': 'id1',
                      'list': [
                        {'id': 'identity1', 'email': 'alice@example.com'},
                      ],
                    },
                    'i',
                  ],
                ],
              }),
              200,
            );
          }
          if (req.body.contains('Email/set')) {
            emailSetBodies.add(jsonDecode(req.body) as Map<String, dynamic>);
            return http.Response(
              jsonEncode({
                'sessionState': 's1',
                'methodResponses': [
                  [
                    'Email/set',
                    {
                      'accountId': 'acct1',
                      'newState': 'est2',
                      'created': {
                        'em1': {'id': 'newEmailId1'},
                      },
                    },
                    '0',
                  ],
                ],
              }),
              200,
            );
          }
          // EmailSubmission/set fails.
          return http.Response(
            jsonEncode({
              'sessionState': 's1',
              'methodResponses': [
                [
                  'EmailSubmission/set',
                  {
                    'accountId': 'acct1',
                    'notCreated': {
                      'sub1': {'type': 'forbiddenFrom'},
                    },
                  },
                  '1',
                ],
              ],
            }),
            200,
          );
        });

        final r = _makeRepos(httpClient: client);
        await r.accounts.addAccount(_jmapAccount, 'pw');

        await expectLater(
          r.emails.sendEmail('jmap-1', draft),
          throwsA(isA<JmapException>()),
        );

        // The first Email/set creates the Sent copy; a later Email/set must
        // destroy exactly the email that was created.
        Map<String, dynamic> emailSetArgs(Map<String, dynamic> body) {
          final calls = body['methodCalls'] as List<dynamic>;
          return (calls.first as List<dynamic>)[1] as Map<String, dynamic>;
        }

        final destroyCall = emailSetBodies.firstWhere(
          (body) => emailSetArgs(body).containsKey('destroy'),
          orElse: () => throw StateError(
            'expected an Email/set destroy call after a failed submission',
          ),
        );
        expect(emailSetArgs(destroyCall)['destroy'], contains('newEmailId1'));
      },
    );

    test(
      'forbiddenFrom error includes envelope and identity addresses',
      () async {
        // The sender matches an identity (so identity selection succeeds), but
        // the server still rejects the submission — e.g. a policy that forbids
        // this address. The error must still name the envelope/identity address.
        final r = _makeRepos(
          httpClient: mockSend(
            identities: [
              {'id': 'identity1', 'email': 'other@example.com'},
            ],
            submissionResult: {
              'accountId': 'acct1',
              'notCreated': {
                'sub1': {
                  'type': 'forbiddenFrom',
                  'description':
                      'Envelope mailFrom does not match identity email '
                          'address.',
                },
              },
            },
          ),
        );
        await r.accounts.addAccount(_jmapAccount, 'pw');

        const mismatchedDraft = EmailDraft(
          from: EmailAddress(name: 'Alice', email: 'other@example.com'),
          to: [EmailAddress(name: 'Bob', email: 'bob@example.com')],
          cc: [],
          subject: 'Hello',
          body: 'World',
        );

        await expectLater(
          r.emails.sendEmail('jmap-1', mismatchedDraft),
          throwsA(
            isA<JmapException>().having(
              (e) => e.toString(),
              'message',
              allOf(
                contains('forbiddenFrom'),
                contains('other@example.com'),
              ),
            ),
          ),
        );
      },
    );

    // Extracts the EmailSubmission/set create args from a captured request
    // body, or null if the body carried no such call.
    Map<String, dynamic>? submissionCreate(String body) {
      // The session (.well-known) probe is a GET with an empty body; skip
      // anything that isn't a JSON method-call envelope.
      if (!body.trimLeft().startsWith('{')) return null;
      final decoded = jsonDecode(body) as Map<String, dynamic>;
      final calls = decoded['methodCalls'] as List<dynamic>?;
      if (calls == null) return null;
      for (final call in calls.cast<List<dynamic>>()) {
        if (call[0] == 'EmailSubmission/set') {
          final args = call[1] as Map<String, dynamic>;
          return args['create'] as Map<String, dynamic>?;
        }
      }
      return null;
    }

    test(
      'submits with the identity matching From, not the first one',
      () async {
        final bodies = <String>[];
        final r = _makeRepos(
          httpClient: mockSend(
            capturedBodies: bodies,
            // Aliased mailbox: the matching identity is not listed first (#564).
            identities: [
              {'id': 'idOther', 'email': 'other@example.com'},
              {'id': 'idMatch', 'email': 'alice@example.com'},
            ],
          ),
        );
        await r.accounts.addAccount(_jmapAccount, 'pw');

        await r.emails.sendEmail('jmap-1', draft);

        final create =
            bodies.map(submissionCreate).firstWhere((c) => c != null);
        final sub = create!['sub1'] as Map<String, dynamic>;
        expect(sub['identityId'], 'idMatch');
      },
    );

    test('matches the identity case-insensitively', () async {
      final bodies = <String>[];
      final r = _makeRepos(
        httpClient: mockSend(
          capturedBodies: bodies,
          identities: [
            {'id': 'idMatch', 'email': 'alice@example.com'},
          ],
        ),
      );
      await r.accounts.addAccount(_jmapAccount, 'pw');

      const mixedCaseDraft = EmailDraft(
        from: EmailAddress(name: 'Alice', email: 'Alice@Example.com'),
        to: [EmailAddress(name: 'Bob', email: 'bob@example.com')],
        cc: [],
        subject: 'Hello',
        body: 'World',
      );

      await r.emails.sendEmail('jmap-1', mixedCaseDraft);

      final create = bodies.map(submissionCreate).firstWhere((c) => c != null);
      final sub = create!['sub1'] as Map<String, dynamic>;
      expect(sub['identityId'], 'idMatch');
    });

    test(
      'throws naming the available identities when none matches From',
      () async {
        final bodies = <String>[];
        final r = _makeRepos(
          httpClient: mockSend(
            capturedBodies: bodies,
            identities: [
              {'id': 'idOther', 'email': 'other@example.com'},
              {'id': 'idThird', 'email': 'third@example.com'},
            ],
          ),
        );
        await r.accounts.addAccount(_jmapAccount, 'pw');

        await expectLater(
          r.emails.sendEmail('jmap-1', draft),
          throwsA(
            isA<JmapException>().having(
              (e) => e.toString(),
              'message',
              allOf(
                contains('alice@example.com'),
                contains('other@example.com'),
                contains('third@example.com'),
              ),
            ),
          ),
        );

        // No Email/set or EmailSubmission/set is issued: the mismatch is caught
        // before anything lands in Sent, so there is nothing to roll back.
        expect(
          bodies.any((b) => b.contains('Email/set')),
          isFalse,
        );
      },
    );

    test('uses Sent mailbox ID when role=sent mailbox exists in DB', () async {
      late Map<String, dynamic> capturedBody;
      final client = MockClient((req) async {
        if (req.url.path.contains('well-known')) {
          return http.Response(
            jsonEncode({
              'apiUrl': 'https://jmap.example.com/api/',
              'accounts': {'acct1': {}},
              'primaryAccounts': {
                'urn:ietf:params:jmap:core': 'acct1',
                'urn:ietf:params:jmap:mail': 'acct1',
              },
              'capabilities': {
                'urn:ietf:params:jmap:core': {},
                'urn:ietf:params:jmap:mail': {},
                'urn:ietf:params:jmap:submission': {},
              },
              'username': 'alice@example.com',
              'state': 'sess1',
            }),
            200,
          );
        }
        if (req.body.contains('Email/set')) {
          capturedBody = jsonDecode(req.body) as Map<String, dynamic>;
        }
        // First API call is Identity/get; respond with a single identity.
        if (req.body.contains('Identity/get')) {
          return http.Response(
            jsonEncode({
              'sessionState': 's1',
              'methodResponses': [
                [
                  'Identity/get',
                  {
                    'accountId': 'acct1',
                    'state': 'id1',
                    'list': [
                      {'id': 'identity1', 'email': 'alice@example.com'},
                    ],
                  },
                  'i',
                ],
              ],
            }),
            200,
          );
        }
        if (req.body.contains('Email/set')) {
          return http.Response(
            jsonEncode({
              'sessionState': 's1',
              'methodResponses': [
                [
                  'Email/set',
                  {
                    'accountId': 'acct1',
                    'newState': 'est2',
                    'created': {
                      'em1': {'id': 'newId'},
                    },
                  },
                  '0',
                ],
              ],
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({
            'sessionState': 's1',
            'methodResponses': [
              [
                'EmailSubmission/set',
                {
                  'accountId': 'acct1',
                  'created': {
                    'sub1': {'id': 'subId'},
                  },
                },
                '1',
              ],
            ],
          }),
          200,
        );
      });

      final r = _makeRepos(httpClient: client);
      await r.accounts.addAccount(_jmapAccount, 'pw');
      // Seed a Sent mailbox with role='sent'
      await r.db.into(r.db.mailboxes).insert(
            MailboxesCompanion.insert(
              id: 'jmap-1:sentMbx',
              accountId: 'jmap-1',
              path: 'sentMbxJmapId',
              name: 'Sent',
              role: const Value('sent'),
            ),
          );

      await r.emails.sendEmail('jmap-1', draft);

      final calls = capturedBody['methodCalls'] as List<dynamic>;
      final emailSetArgs =
          (calls.first as List<dynamic>)[1] as Map<String, dynamic>;
      final createMap = emailSetArgs['create'] as Map<String, dynamic>;
      final em1Create = createMap['em1'] as Map<String, dynamic>;
      expect(em1Create['mailboxIds'], {'sentMbxJmapId': true});
    });
  });

  group('JMAP watchJmapPush', () {
    // A custom BaseClient that serves session JSON for well-known requests
    // and an SSE stream for all other GET requests.
    http.Client makeSseClient({
      String? eventSourceUrl,
      Stream<List<int>>? sseStream,
    }) {
      return _SseTestClient(
        eventSourceUrl: eventSourceUrl,
        sseStream: sseStream ?? const Stream.empty(),
      );
    }

    test('returns empty stream when server has no eventSourceUrl', () async {
      final r = _makeRepos(httpClient: makeSseClient());
      await r.accounts.addAccount(_jmapAccount, 'pw');

      final events = await r.emails.watchJmapPush('jmap-1', 'pw').toList();
      expect(events, isEmpty);
    });

    test('yields on StateChange event', () async {
      final sseController = StreamController<List<int>>();
      final r = _makeRepos(
        httpClient: makeSseClient(
          eventSourceUrl: 'https://jmap.example.com/events/',
          sseStream: sseController.stream,
        ),
      );
      await r.accounts.addAccount(_jmapAccount, 'pw');

      final emitted = <void>[];
      final sub = r.emails.watchJmapPush('jmap-1', 'pw').listen(emitted.add);

      // Push a StateChange event
      const event = 'data: {"@type":"StateChange","changed":{}}\n\n';
      sseController.add(utf8.encode(event));

      await Future.delayed(const Duration(milliseconds: 50));
      expect(emitted, hasLength(1));

      await sub.cancel();
      await sseController.close();
    });

    test('ignores non-StateChange SSE data lines', () async {
      final sseController = StreamController<List<int>>();
      final r = _makeRepos(
        httpClient: makeSseClient(
          eventSourceUrl: 'https://jmap.example.com/events/',
          sseStream: sseController.stream,
        ),
      );
      await r.accounts.addAccount(_jmapAccount, 'pw');

      final emitted = <void>[];
      final sub = r.emails.watchJmapPush('jmap-1', 'pw').listen(emitted.add);

      const keepalive = ': keepalive\n\n';
      const other = 'data: {"@type":"Something"}\n\n';
      sseController.add(utf8.encode(keepalive + other));

      await Future.delayed(const Duration(milliseconds: 50));
      expect(emitted, isEmpty);

      await sub.cancel();
      await sseController.close();
    });

    test(
      'logs push_status=unsupported when server has no eventSourceUrl',
      () async {
        final recorder = _PushStatusRecorder();
        final r = _makeRepos(
          httpClient: makeSseClient(),
          appLogger: AppLogger(recorder),
        );
        await r.accounts.addAccount(_jmapAccount, 'pw');

        await r.emails.watchJmapPush('jmap-1', 'pw').toList();

        final pushRows =
            recorder.entries.where((e) => e.event == 'sync.jmap.push').toList();
        expect(pushRows, hasLength(1));
        expect(
          pushRows.single.dataJson,
          contains('"push_status":"unsupported"'),
        );
        expect(pushRows.single.accountId, 'jmap-1');
      },
    );

    test('logs push_status=connected once the SSE stream opens', () async {
      final sseController = StreamController<List<int>>();
      final recorder = _PushStatusRecorder();
      final r = _makeRepos(
        httpClient: makeSseClient(
          eventSourceUrl: 'https://jmap.example.com/events/',
          sseStream: sseController.stream,
        ),
        appLogger: AppLogger(recorder),
      );
      await r.accounts.addAccount(_jmapAccount, 'pw');

      final sub = r.emails.watchJmapPush('jmap-1', 'pw').listen((_) {});
      await Future.delayed(const Duration(milliseconds: 50));

      final connectedRows = recorder.entries
          .where(
            (e) =>
                e.event == 'sync.jmap.push' &&
                (e.dataJson ?? '').contains('"push_status":"connected"'),
          )
          .toList();
      expect(connectedRows, hasLength(1));

      await sub.cancel();
      await sseController.close();
    });

    test('logs push_status=closed when SSE stream ends', () async {
      final sseController = StreamController<List<int>>();
      final recorder = _PushStatusRecorder();
      final r = _makeRepos(
        httpClient: makeSseClient(
          eventSourceUrl: 'https://jmap.example.com/events/',
          sseStream: sseController.stream,
        ),
        appLogger: AppLogger(recorder),
      );
      await r.accounts.addAccount(_jmapAccount, 'pw');

      final sub = r.emails.watchJmapPush('jmap-1', 'pw').listen((_) {});
      await Future.delayed(const Duration(milliseconds: 50));

      await sseController.close();
      await Future.delayed(const Duration(milliseconds: 50));

      final closedRows = recorder.entries
          .where(
            (e) =>
                e.event == 'sync.jmap.push' &&
                (e.dataJson ?? '').contains('"push_status":"closed"'),
          )
          .toList();
      expect(closedRows, hasLength(1));

      await sub.cancel();
    });

    test('expands the RFC 8620 eventSourceUrl template (issue #490)', () async {
      // Stalwart advertises a URI template — the placeholders must be filled
      // in before the request or the server rejects it with HTTP 400.
      final client = _SseTestClient(
        eventSourceUrl: 'https://jmap.example.com/eventsource/'
            '?types={types}&closeafter={closeafter}&ping={ping}',
        sseStream: const Stream.empty(),
      );
      final r = _makeRepos(httpClient: client);
      await r.accounts.addAccount(_jmapAccount, 'pw');

      final sub = r.emails.watchJmapPush('jmap-1', 'pw').listen((_) {});
      await Future.delayed(const Duration(milliseconds: 50));

      final uri = client.capturedSseUri;
      expect(uri, isNotNull);
      expect(uri.toString(), isNot(contains('{')));
      expect(uri!.queryParameters['types'], '*');
      expect(uri.queryParameters['closeafter'], 'no');
      expect(uri.queryParameters['ping'], '30');

      await sub.cancel();
    });

    test('logs the resolved sseUrl on the connected row', () async {
      final sseController = StreamController<List<int>>();
      final recorder = _PushStatusRecorder();
      final r = _makeRepos(
        httpClient: _SseTestClient(
          eventSourceUrl: 'https://jmap.example.com/eventsource/'
              '?types={types}&closeafter={closeafter}&ping={ping}',
          sseStream: sseController.stream,
        ),
        appLogger: AppLogger(recorder),
      );
      await r.accounts.addAccount(_jmapAccount, 'pw');

      final sub = r.emails.watchJmapPush('jmap-1', 'pw').listen((_) {});
      await Future.delayed(const Duration(milliseconds: 50));

      final connected = recorder.entries.singleWhere(
        (e) =>
            e.event == 'sync.jmap.push' &&
            (e.dataJson ?? '').contains('"push_status":"connected"'),
      );
      expect(connected.dataJson, contains('"sseUrl":'));
      expect(connected.dataJson, contains('types=*'));

      await sub.cancel();
      await sseController.close();
    });

    test(
      'logs push_status=sse_status_400 with the response body when the '
      'endpoint rejects the request',
      () async {
        final recorder = _PushStatusRecorder();
        final r = _makeRepos(
          httpClient: _SseTestClient(
            eventSourceUrl: 'https://jmap.example.com/eventsource/',
            sseStream: const Stream.empty(),
            sseStatus: 400,
            sseBody: 'Missing required "types" parameter',
          ),
          appLogger: AppLogger(recorder),
        );
        await r.accounts.addAccount(_jmapAccount, 'pw');

        await r.emails.watchJmapPush('jmap-1', 'pw').toList();

        final row = recorder.entries.singleWhere(
          (e) => e.event == 'sync.jmap.push',
        );
        expect(row.dataJson, contains('"push_status":"sse_status_400"'));
        expect(row.dataJson, contains('"httpStatus":400'));
        expect(row.dataJson, contains('Missing required'));
        expect(row.dataJson, contains('"sseUrl":'));
      },
    );
  });

  // ── CONDSTORE tests ──────────────────────────────────────────────────────────

  // ── Blob expiry (TTL) tests ───────────────────────────────────────────────────

  group('a move sets the spam labels it says (\$NotJunk / \$Junk)', () {
    Future<void> folders(_Repos r, String accountId) async {
      for (final (path, role) in const [
        ('INBOX', 'inbox'),
        ('Archive', 'archive'),
        ('Junk', 'junk'),
        ('Trash', 'trash'),
        ('Work', null),
      ]) {
        await r.db.into(r.db.mailboxes).insert(
              MailboxesCompanion.insert(
                id: '$accountId:$path',
                accountId: accountId,
                path: path,
                name: path,
                role: Value(role),
              ),
            );
      }
    }

    for (final (src, dest, key) in const [
      ('INBOX', 'Archive', 'notJunk'),
      ('Work', 'Archive', 'notJunk'),
      // Out of Junk: "Not junk" must drop the spam label the filter set.
      ('Junk', 'INBOX', 'notJunk'),
      ('Junk', 'Archive', 'notJunk'),
      ('Junk', 'Work', 'notJunk'),
      ('Junk', 'Trash', null),
      // Into Junk: the user says spam, the label must say so too.
      ('INBOX', 'Junk', 'junk'),
      ('Archive', 'Junk', 'junk'),
      ('Trash', 'Junk', 'junk'),
      // Stalwart ignores mail in Trash; deleting says nothing about spam.
      ('Trash', 'Archive', null),
      ('Trash', 'INBOX', null),
      ('INBOX', 'Trash', null),
      ('INBOX', 'Work', null),
    ]) {
      test('a move $src -> $dest is tagged ${key ?? 'neither'}', () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');
        await folders(r, 'acc-1');
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:5',
                accountId: 'acc-1',
                mailboxPath: src,
                uid: 5,
                receivedAt: DateTime(2024),
              ),
            );

        await r.emails.moveEmail('acc-1:5', dest);

        final change = (await r.db.select(r.db.pendingChanges).get()).single;
        final payload = jsonDecode(change.payload) as Map<String, dynamic>;
        for (final k in const ['notJunk', 'junk']) {
          expect(payload[k], k == key ? isTrue : isNull, reason: k);
        }
      });
    }

    test('JMAP: the keywords go in the same Email/set as the move', () async {
      final requests = <Map<String, dynamic>>[];
      final r = _makeRepos(
        httpClient: _mockJmapEmails(
          requests: requests,
          apiResponses: [_emailSetOk()],
        ),
      );
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'jmap-1',
              resourceType: 'Email',
              resourceId: 'jmap-1:e1',
              changeType: 'move',
              payload: jsonEncode({
                'src': 'mbx-inbox',
                'dest': 'mbx-archive',
                'notJunk': true,
                'jmapId': 'e1',
              }),
              createdAt: DateTime.now(),
            ),
          );

      await r.emails.flushPendingChanges('jmap-1', 'pw');

      expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);
      expect(_emailSetUpdate(requests.last, 'e1'), {
        'mailboxIds': {'mbx-archive': true},
        r'keywords/$notjunk': true,
        r'keywords/$junk': null,
        'keywords/junk': null,
      });
    });

    test('JMAP: "Not junk" drops \$junk in the Email/set of the move',
        () async {
      final requests = <Map<String, dynamic>>[];
      final r = _makeRepos(
        httpClient: _mockJmapEmails(
          requests: requests,
          apiResponses: [_emailSetOk()],
        ),
      );
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'jmap-1',
              resourceType: 'Email',
              resourceId: 'jmap-1:e1',
              changeType: 'move',
              payload: jsonEncode({
                'src': 'mbx-junk',
                'dest': 'mbx-inbox',
                'notJunk': true,
                'jmapId': 'e1',
              }),
              createdAt: DateTime.now(),
            ),
          );

      await r.emails.flushPendingChanges('jmap-1', 'pw');

      expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);
      expect(_emailSetUpdate(requests.last, 'e1'), {
        'mailboxIds': {'mbx-inbox': true},
        r'keywords/$notjunk': true,
        r'keywords/$junk': null,
        'keywords/junk': null,
      });
    });

    test('JMAP: a move into Junk labels the mail spam', () async {
      final requests = <Map<String, dynamic>>[];
      final r = _makeRepos(
        httpClient: _mockJmapEmails(
          requests: requests,
          apiResponses: [_emailSetOk()],
        ),
      );
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'jmap-1',
              resourceType: 'Email',
              resourceId: 'jmap-1:e1',
              changeType: 'move',
              payload: jsonEncode({
                'src': 'mbx-inbox',
                'dest': 'mbx-junk',
                'junk': true,
                'jmapId': 'e1',
              }),
              createdAt: DateTime.now(),
            ),
          );

      await r.emails.flushPendingChanges('jmap-1', 'pw');

      expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);
      expect(_emailSetUpdate(requests.last, 'e1'), {
        'mailboxIds': {'mbx-junk': true},
        r'keywords/$junk': true,
        r'keywords/$notjunk': null,
        'keywords/nonjunk': null,
      });
    });

    test('IMAP: a move into Junk stores \$Junk before the MOVE', () async {
      final spy = SnoozeSpyImapClient();
      final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'Email',
              resourceId: 'acc-1:INBOX:5',
              changeType: 'move',
              payload: jsonEncode({
                'uid': 5,
                'mailboxPath': 'INBOX',
                'dest': 'Junk',
                'junk': true,
              }),
              createdAt: DateTime.now(),
            ),
          );

      await r.emails.flushPendingChanges('acc-1', 'pw');

      expect(spy.calls, [
        r'store add 5 $Junk',
        r'store remove 5 $NotJunk NonJunk',
        'move INBOX:5->Junk',
      ]);
      expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);
    });

    test('IMAP: the keywords are stored before the MOVE', () async {
      final spy = SnoozeSpyImapClient();
      final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'Email',
              resourceId: 'acc-1:INBOX:5',
              changeType: 'move',
              payload: jsonEncode({
                'uid': 5,
                'mailboxPath': 'INBOX',
                'dest': 'Archive',
                'notJunk': true,
              }),
              createdAt: DateTime.now(),
            ),
          );

      await r.emails.flushPendingChanges('acc-1', 'pw');

      expect(spy.calls, [
        r'store add 5 $NotJunk',
        r'store remove 5 $Junk Junk',
        'move INBOX:5->Archive',
      ]);
      expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);
    });

    test('IMAP: "Not junk" drops \$Junk before moving to the Inbox', () async {
      final spy = SnoozeSpyImapClient();
      final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'Email',
              resourceId: 'acc-1:Junk:5',
              changeType: 'move',
              payload: jsonEncode({
                'uid': 5,
                'mailboxPath': 'Junk',
                'dest': 'INBOX',
                'notJunk': true,
              }),
              createdAt: DateTime.now(),
            ),
          );

      await r.emails.flushPendingChanges('acc-1', 'pw');

      expect(spy.calls, [
        r'store add 5 $NotJunk',
        r'store remove 5 $Junk Junk',
        'move Junk:5->INBOX',
      ]);
      expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);
    });

    test('IMAP: a batch of archive moves stores the keyword on all at once',
        () async {
      final spy = _uidPlusSpy(copyUidSourceToTarget: const {5: 50, 6: 60});
      final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
      await r.accounts.addAccount(_account, 'pw');
      for (final uid in const [5, 6]) {
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:INBOX:$uid',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: uid,
                receivedAt: DateTime(2024),
                messageId: Value('<m$uid@example.com>'),
              ),
            );
        await r.db.into(r.db.pendingChanges).insert(
              PendingChangesCompanion.insert(
                accountId: 'acc-1',
                resourceType: 'Email',
                resourceId: 'acc-1:INBOX:$uid',
                changeType: 'move',
                payload: jsonEncode({
                  'uid': uid,
                  'mailboxPath': 'INBOX',
                  'dest': 'Archive',
                  'messageId': '<m$uid@example.com>',
                  'notJunk': true,
                }),
                createdAt: DateTime.now(),
              ),
            );
      }

      expect(await r.emails.flushPendingChanges('acc-1', 'pw'), 2);

      expect(spy.calls, [
        r'store add 5,6 $NotJunk',
        r'store remove 5,6 $Junk Junk',
        'move INBOX:5,6->Archive',
      ]);
    });

    test('IMAP: tagged and plain archive moves go in separate batches',
        () async {
      final spy = _uidPlusSpy(
        copyUidSourceToTarget: const {5: 50, 6: 60, 7: 70, 8: 80},
      );
      final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
      await r.accounts.addAccount(_account, 'pw');
      for (final (uid, notJunk) in const [
        (5, true),
        (6, true),
        (7, false),
        (8, false),
      ]) {
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:INBOX:$uid',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: uid,
                receivedAt: DateTime(2024),
                messageId: Value('<m$uid@example.com>'),
              ),
            );
        await r.db.into(r.db.pendingChanges).insert(
              PendingChangesCompanion.insert(
                accountId: 'acc-1',
                resourceType: 'Email',
                resourceId: 'acc-1:INBOX:$uid',
                changeType: 'move',
                payload: jsonEncode({
                  'uid': uid,
                  'mailboxPath': 'INBOX',
                  'dest': 'Archive',
                  'messageId': '<m$uid@example.com>',
                  if (notJunk) 'notJunk': true,
                }),
                createdAt: DateTime.now(),
              ),
            );
      }

      expect(await r.emails.flushPendingChanges('acc-1', 'pw'), 4);

      expect(spy.calls, [
        r'store add 5,6 $NotJunk',
        r'store remove 5,6 $Junk Junk',
        'move INBOX:5,6->Archive',
        'move INBOX:7,8->Archive',
      ]);
    });

    test('IMAP: a STORE timeout fails the archive move instead of skipping',
        () async {
      final spy = _TimeoutStoreImapClient();
      final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'Email',
              resourceId: 'acc-1:INBOX:5',
              changeType: 'move',
              payload: jsonEncode({
                'uid': 5,
                'mailboxPath': 'INBOX',
                'dest': 'Archive',
                'notJunk': true,
              }),
              createdAt: DateTime.now(),
            ),
          );

      await r.emails.flushPendingChanges('acc-1', 'pw');

      expect(spy.movedToMailbox, isNull);
      expect(await r.db.select(r.db.pendingChanges).get(), hasLength(1));
    });

    test('IMAP: a refused \$NotJunk still drops \$Junk', () async {
      final spy = _NoNotJunkImapClient();
      final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'Email',
              resourceId: 'acc-1:Junk:5',
              changeType: 'move',
              payload: jsonEncode({
                'uid': 5,
                'mailboxPath': 'Junk',
                'dest': 'INBOX',
                'notJunk': true,
              }),
              createdAt: DateTime.now(),
            ),
          );

      await r.emails.flushPendingChanges('acc-1', 'pw');

      expect(spy.calls, [r'store remove 5 $Junk Junk', 'move Junk:5->INBOX']);
      expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);
    });

    test('IMAP: spam and ham moves never share a batch', () async {
      final spy = _uidPlusSpy(copyUidSourceToTarget: const {5: 50, 6: 60});
      final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
      await r.accounts.addAccount(_account, 'pw');
      for (final (uid, key) in const [(5, 'junk'), (6, 'notJunk')]) {
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:INBOX:$uid',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: uid,
                receivedAt: DateTime(2024),
                messageId: Value('<m$uid@example.com>'),
              ),
            );
        await r.db.into(r.db.pendingChanges).insert(
              PendingChangesCompanion.insert(
                accountId: 'acc-1',
                resourceType: 'Email',
                resourceId: 'acc-1:INBOX:$uid',
                changeType: 'move',
                payload: jsonEncode({
                  'uid': uid,
                  'mailboxPath': 'INBOX',
                  'dest': 'Work',
                  'messageId': '<m$uid@example.com>',
                  key: true,
                }),
                createdAt: DateTime.now(),
              ),
            );
      }

      expect(await r.emails.flushPendingChanges('acc-1', 'pw'), 2);

      expect(spy.calls, [
        r'store add 5 $Junk',
        r'store remove 5 $NotJunk NonJunk',
        'move INBOX:5->Work',
        r'store add 6 $NotJunk',
        r'store remove 6 $Junk Junk',
        'move INBOX:6->Work',
      ]);
    });

    test('IMAP: a refused \$Junk does not stop the move into Junk', () async {
      final spy = _NoKeywordsImapClient();
      final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'Email',
              resourceId: 'acc-1:INBOX:5',
              changeType: 'move',
              payload: jsonEncode({
                'uid': 5,
                'mailboxPath': 'INBOX',
                'dest': 'Junk',
                'junk': true,
              }),
              createdAt: DateTime.now(),
            ),
          );

      await r.emails.flushPendingChanges('acc-1', 'pw');

      expect(spy.movedToMailbox, 'Junk');
      expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);
    });

    test('IMAP: a refused keyword does not stop the archive move', () async {
      final spy = _NoKeywordsImapClient();
      final r = _makeRepos(imapConnect: (_, __, ___) async => spy);
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'Email',
              resourceId: 'acc-1:INBOX:5',
              changeType: 'move',
              payload: jsonEncode({
                'uid': 5,
                'mailboxPath': 'INBOX',
                'dest': 'Archive',
                'notJunk': true,
              }),
              createdAt: DateTime.now(),
            ),
          );

      await r.emails.flushPendingChanges('acc-1', 'pw');

      expect(spy.movedToMailbox, 'Archive');
      expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);
    });
  });

  group('blob expiry', () {
    test('returns cached body when cachedAt is recent', () async {
      // Uses _makeRepos (IMAP throws if called) — passing without error proves
      // no IMAP connection was made.
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              receivedAt: DateTime(2024),
            ),
          );
      await r.db.into(r.db.emailBodies).insertOnConflictUpdate(
            EmailBodiesCompanion.insert(
              emailId: 'acc-1:1',
              textBody: const Value('cached text'),
              headersJson: const Value('[]'),
              mimeTreeJson: const Value('{"type":"text/plain"}'),
              cachedAt: Value(DateTime.now()),
            ),
          );

      final body = await r.emails.getEmailBody('acc-1:1');

      expect(body.textBody, 'cached text');
    });

    test(
      'self-heals a cached row that has null mimeTreeJson by refetching',
      () async {
        // A row written before the structure-fetch existed: textBody is
        // present and cachedAt is fresh, but mimeTreeJson is null. The
        // cache should be treated as stale and trigger a network call.
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:1',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 1,
                receivedAt: DateTime(2024),
              ),
            );
        await r.db.into(r.db.emailBodies).insertOnConflictUpdate(
              EmailBodiesCompanion.insert(
                emailId: 'acc-1:1',
                textBody: const Value('legacy text'),
                cachedAt: Value(DateTime.now()),
              ),
            );

        // _makeRepos wires an IMAP connect that throws UnsupportedError, so
        // the cache-bypass attempt surfaces as that error rather than
        // returning the stale row.
        expect(
          () => r.emails.getEmailBody('acc-1:1'),
          throwsA(isA<UnsupportedError>()),
        );
      },
    );

    test('forceRefresh: true bypasses an otherwise-fresh cached row', () async {
      // A fully-populated, fresh cache row would normally be returned. With
      // forceRefresh: true the repo must skip it and attempt a network
      // fetch, which _makeRepos surfaces as UnsupportedError.
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              receivedAt: DateTime(2024),
            ),
          );
      await r.db.into(r.db.emailBodies).insertOnConflictUpdate(
            EmailBodiesCompanion.insert(
              emailId: 'acc-1:1',
              textBody: const Value('cached text'),
              headersJson: const Value('[]'),
              mimeTreeJson: const Value('{"type":"text/plain"}'),
              cachedAt: Value(DateTime.now()),
            ),
          );

      expect(
        () => r.emails.getEmailBody('acc-1:1', forceRefresh: true),
        throwsA(isA<UnsupportedError>()),
      );
    });
  });

  // ── Failed mutations tests ────────────────────────────────────────────────────

  group('failed mutations', () {
    test('observeFailedMutations emits only rows with lastError set', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'email',
              resourceId: 'acc-1:10',
              changeType: 'flag_seen',
              payload: '{"seen":true}',
              createdAt: DateTime.now(),
              lastError: const Value('network error'),
            ),
          );
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'email',
              resourceId: 'acc-1:11',
              changeType: 'move',
              payload: '{"dest":"Archive"}',
              createdAt: DateTime.now(),
              // lastError not set → pending, not failed
            ),
          );

      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'email',
              resourceId: 'acc-1:12',
              changeType: 'delete',
              payload: '{}',
              createdAt: DateTime.now(),
              attempts: const Value(5),
              lastError: const Value('NO'),
              state: const Value('failed'),
            ),
          );

      final mutations = await r.emails.observeFailedMutations('acc-1').first;

      expect(mutations, hasLength(2));
      expect(mutations.first.resourceId, 'acc-1:10');
      expect(mutations.first.changeType, 'flag_seen');
      expect(mutations.first.lastError, 'network error');
      // Still retrying, versus given up on.
      expect(mutations.first.failed, isFalse);
      expect(mutations.last.resourceId, 'acc-1:12');
      expect(mutations.last.failed, isTrue);
      final all = await r.emails.observePendingChanges('acc-1').first;
      expect(
        {for (final c in all) c.resourceId: c.failed},
        {'acc-1:10': false, 'acc-1:11': false, 'acc-1:12': true},
      );
    });

    test('discardMutation removes the row', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');
      final rowId = await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'email',
              resourceId: 'acc-1:10',
              changeType: 'delete',
              payload: '{}',
              createdAt: DateTime.now(),
              attempts: const Value(3),
              lastError: const Value('timeout'),
            ),
          );

      await r.emails.discardMutation(rowId);

      final rows = await r.db.select(r.db.pendingChanges).get();
      expect(rows, isEmpty);
    });

    test('retryMutation requeues the change behind newer ones', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');
      const payload = '{"uid":10,"mailboxPath":"INBOX","dest":"Trash",'
          '"uidValidity":7}';
      final rowId = await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'Email',
              resourceId: 'acc-1:INBOX:10',
              changeType: 'move',
              payload: payload,
              createdAt: DateTime(2024),
              attempts: const Value(5),
              lastError: const Value('connection refused'),
              state: const Value('failed'),
            ),
          );
      // Queued after the failed move.
      final newerId = await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'Email',
              resourceId: 'acc-1:INBOX:10',
              changeType: 'flag_seen',
              payload: '{"uid":10,"mailboxPath":"INBOX","seen":true}',
              createdAt: DateTime(2024, 2),
            ),
          );
      final queued = r.emails.onChangesQueued.first;

      await r.emails.retryMutation(rowId);

      final rows = await (r.db.select(r.db.pendingChanges)
            ..orderBy([(t) => OrderingTerm.asc(t.id)]))
          .get();
      expect(rows.map((c) => c.id), [newerId, greaterThan(newerId)]);
      final retried = rows.last;
      expect(retried.changeType, 'move');
      expect(retried.resourceId, 'acc-1:INBOX:10');
      expect(retried.resourceType, 'Email');
      // The payload, with its UIDVALIDITY stamp, is kept as it was.
      expect(retried.payload, payload);
      expect(retried.attempts, 0);
      expect(retried.lastError, isNull);
      expect(retried.state, 'pending');
      expect(retried.createdAt.isAfter(DateTime(2024, 2)), isTrue);
      expect(await queued, 'acc-1');
    });

    test('retryMutation of an unknown id does nothing', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');

      await r.emails.retryMutation(42);

      expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);
    });

    test('a failed flag change no longer protects the local flag', () async {
      final client = _CondstoreImapClient(
        messages: {
          42: _PreviewTestMessage(
            subject: 'Lunch tomorrow?',
            from: 'alice@example.com',
            text: 'Noon?',
            messageId: '<m42@example.com>',
          ),
        },
      );
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async => client,
      );
      await r.accounts.addAccount(_account, 'pw');
      await r.emails.syncEmails('acc-1', 'INBOX');
      // Marked read locally; the change is queued, the server still says
      // unread.
      await r.emails.setFlag(await emailIdAt(r.db, 'INBOX', 42), seen: true);
      client.modSeq = 2;
      await r.emails.syncEmails('acc-1', 'INBOX');
      expect(
        (await r.emails.getEmail(await emailIdAt(r.db, 'INBOX', 42)))!.isSeen,
        isTrue,
      );

      // The change failed: it no longer folds (as when the flush fails it),
      // so the server's value shows, and the failure stays listed.
      await r.db.update(r.db.pendingChanges).write(
            const PendingChangesCompanion(
              attempts: Value(5),
              lastError: Value('NO'),
              state: Value('failed'),
            ),
          );
      await EmailStateWriter(r.db).refold(await emailIdAt(r.db, 'INBOX', 42));
      client.modSeq = 3;
      await r.emails.syncEmails('acc-1', 'INBOX');

      expect(
        (await r.emails.getEmail(await emailIdAt(r.db, 'INBOX', 42)))!.isSeen,
        isFalse,
      );
      final failed = await r.emails.observeFailedMutations('acc-1').first;
      expect(failed.single.failed, isTrue);
    });

    test('queueing the action again replaces the failed change', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:INBOX:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              receivedAt: DateTime(2024),
              srvMailboxPath: const Value('INBOX'),
              srvUid: const Value(1),
            ),
          );
      Future<void> seedFailed(String changeType, String payload) =>
          r.db.into(r.db.pendingChanges).insert(
                PendingChangesCompanion.insert(
                  accountId: 'acc-1',
                  resourceType: 'Email',
                  resourceId: 'acc-1:INBOX:1',
                  changeType: changeType,
                  payload: payload,
                  createdAt: DateTime.now(),
                  attempts: const Value(5),
                  lastError: const Value('NO'),
                  state: const Value('failed'),
                ),
              );
      await seedFailed(
        'flag_seen',
        '{"uid":1,"mailboxPath":"INBOX","seen":true}',
      );
      await seedFailed(
        'flag_flagged',
        '{"uid":1,"mailboxPath":"INBOX","flagged":true}',
      );
      await seedFailed(
        'snooze',
        '{"uid":1,"src":"INBOX","dest":"Snoozed","until":"2030-01-01"}',
      );
      Future<List<String>> rows() async => [
            for (final c in await (r.db.select(r.db.pendingChanges)
                  ..orderBy([(t) => OrderingTerm.asc(t.id)]))
                .get())
              '${c.changeType}:${c.state}',
          ];

      await r.emails.setFlag('acc-1:INBOX:1', seen: true);
      // Only the failed read change is replaced.
      expect(await rows(), [
        'flag_flagged:failed',
        'snooze:failed',
        'flag_seen:pending',
      ]);
      // Undo cancels the new, pending change only.
      expect(
        await r.emails.cancelPendingChange('acc-1:INBOX:1', 'flag_seen'),
        isTrue,
      );
      expect(
        await r.emails.cancelPendingChange('acc-1:INBOX:1', 'flag_flagged'),
        isFalse,
      );

      // Any location change replaces a failed location change.
      await r.emails.moveEmail('acc-1:INBOX:1', 'Archive');
      expect(await rows(), ['flag_flagged:failed', 'move:pending']);
    });

    test('retryMutation of a change still queued only kicks the flush',
        () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');
      final rowId = await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'Email',
              resourceId: 'acc-1:INBOX:1',
              changeType: 'flag_seen',
              payload: '{"uid":1,"mailboxPath":"INBOX","seen":true}',
              createdAt: DateTime.now(),
              attempts: const Value(2),
              lastError: const Value('timeout'),
            ),
          );
      final newerId = await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'Email',
              resourceId: 'acc-1:INBOX:1',
              changeType: 'flag_seen',
              payload: '{"uid":1,"mailboxPath":"INBOX","seen":false}',
              createdAt: DateTime.now(),
            ),
          );
      final queued = r.emails.onChangesQueued.first;

      await r.emails.retryMutation(rowId);

      // `[seen:true, seen:false]` keeps its order: the user's last intent
      // (unread) still wins.
      final rows = await (r.db.select(r.db.pendingChanges)
            ..orderBy([(t) => OrderingTerm.asc(t.id)]))
          .get();
      expect(rows.map((c) => c.id), [rowId, newerId]);
      expect(rows.first.attempts, 2);
      expect(await queued, 'acc-1');
    });
  });

  group('a failed move goes back to where the mail is', () {
    const id = 'acc-1:INBOX:5';

    Future<_Repos> rig(imap.ImapClient client) async {
      final r = _makeRepos(imapConnect: (_, __, ___) async => client);
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: id,
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 5,
              receivedAt: DateTime(2024),
              threadId: const Value('t1'),
              srvMailboxPath: const Value('INBOX'),
              srvUid: const Value(5),
              srvUidValidity: const Value(1),
            ),
          );
      await r.db.into(r.db.syncStates).insert(
            SyncStatesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'IMAP:INBOX',
              state: jsonEncode({'uidValidity': 1, 'lastUid': 5}),
              syncedAt: DateTime(2024),
            ),
          );
      return r;
    }

    Future<void> giveUp(_Repos r) async {
      await r.db.update(r.db.pendingChanges).write(
            const PendingChangesCompanion(attempts: Value(4)),
          );
      await r.emails.flushPendingChanges('acc-1', 'pw');
    }

    Future<PendingChangeRow> change(_Repos r, String type) async =>
        (await r.db.select(r.db.pendingChanges).get())
            .singleWhere((c) => c.changeType == type);

    test('after the retry limit, with later flag changes pointed back',
        () async {
      final spy = SnoozeSpyImapClient(
        onUidMove: () async => throw imap.ImapException(
          imap.ImapClient(),
          'NO [CANNOT] server said no',
        ),
      );
      final r = await rig(spy);
      await r.emails.moveEmail(id, 'Archive');
      expect((await r.emails.getEmail(id))!.mailboxPath, 'Archive');
      // Queued after the move, addressed to the mail in Archive.
      await r.emails.setFlag(id, flagged: true);
      expect(
        (jsonDecode((await change(r, 'flag_flagged')).payload)
            as Map)['mailboxPath'],
        'Archive',
      );
      await (r.db.update(r.db.pendingChanges)
            ..where((t) => t.changeType.equals('move')))
          .write(const PendingChangesCompanion(attempts: Value(4)));

      await r.emails.flushPendingChanges('acc-1', 'pw');

      expect((await change(r, 'move')).state, 'failed');
      expect((await r.emails.getEmail(id))!.mailboxPath, 'INBOX');
      final threads = await r.db.select(r.db.threads).get();
      expect(threads.map((t) => t.mailboxPath), ['INBOX']);
      // The later flag change waited in this flush and now addresses UID 5
      // in INBOX under the move's own stamp, not whatever has UID 5 in
      // Archive.
      expect(spy.calls, isEmpty);
      final flag = await change(r, 'flag_flagged');
      expect(flag.attempts, 0);
      final payload = jsonDecode(flag.payload) as Map;
      expect(payload['mailboxPath'], 'INBOX');
      expect(payload['uid'], 5);
      expect(payload['uidValidity'], 1);

      await r.emails.flushPendingChanges('acc-1', 'pw');

      expect(spy.selects.last, 'INBOX');
      expect(spy.calls, [r'store add 5 \Flagged']);
      expect(
        (await unsettledChanges(r.db)).map((c) => c.changeType),
        ['move'],
      );
    });

    test('a missing destination (TRYCREATE) fails at once and reverts',
        () async {
      final r = await rig(
        _MoveFailsImapClient('NO [TRYCREATE] Mailbox does not exist'),
      );
      await r.emails.moveEmail(id, 'Gone');

      expect(await r.emails.flushPendingChanges('acc-1', 'pw'), 0);

      final move = await change(r, 'move');
      expect(move.state, 'failed');
      expect(move.attempts, 1);
      expect((await r.emails.getEmail(id))!.mailboxPath, 'INBOX');
    });

    Future<List<PendingChangeRow>> queue(_Repos r) =>
        (r.db.select(r.db.pendingChanges)
              ..orderBy([(t) => OrderingTerm.asc(t.id)]))
            .get();

    test('later moves fail with the first; the mail returns to its source',
        () async {
      // Archive → INBOX → Archive: the mail is back at the first move's
      // destination, but on the server it never left INBOX.
      final r = await rig(_MoveFailsImapClient.refusing());
      await r.emails.moveEmail(id, 'Archive');
      await r.emails.moveEmail(id, 'INBOX');
      await r.emails.moveEmail(id, 'Archive');
      expect((await r.emails.getEmail(id))!.mailboxPath, 'Archive');
      final first = (await queue(r)).first;
      await (r.db.update(r.db.pendingChanges)
            ..where((t) => t.id.equals(first.id)))
          .write(const PendingChangesCompanion(attempts: Value(4)));

      await r.emails.flushPendingChanges('acc-1', 'pw');

      final rows = await queue(r);
      expect(rows.map((c) => c.state), ['failed', 'failed', 'failed']);
      expect(
        rows.skip(1).map((c) => c.lastError),
        everyElement('depends on failed change #${first.id}'),
      );
      // The later moves were not tried, nor charged.
      expect(rows.skip(1).map((c) => c.attempts), [0, 0]);
      expect((await r.emails.getEmail(id))!.mailboxPath, 'INBOX');
    });

    test('a delete queued after a failing move never hits the destination UID',
        () async {
      // Move INBOX → Trash, then delete for good from Trash: the delete
      // names UID 5 in Trash, which is someone else's mail while the move
      // has not happened.
      var refused = false;
      final spy = SnoozeSpyImapClient(
        onUidMove: () async => throw refused
            ? imap.ImapException(
                imap.ImapClient(),
                'NO [CANNOT] server said no',
              )
            : Exception('server said no'),
      );
      final r = await rig(spy);
      await r.db.into(r.db.mailboxes).insert(
            MailboxesCompanion.insert(
              id: 'acc-1:Trash',
              accountId: 'acc-1',
              path: 'Trash',
              name: 'Trash',
              role: const Value('trash'),
            ),
          );
      await r.emails.moveEmail(id, 'Trash');
      await r.emails.deleteEmail(id);
      expect((await queue(r)).map((c) => c.changeType), ['move', 'delete']);

      // The move fails (attempt 1 of 5): the delete waits, uncharged.
      await r.emails.flushPendingChanges('acc-1', 'pw');
      expect(spy.calls, isEmpty);
      expect(spy.selects, ['INBOX']);
      var rows = await queue(r);
      expect(rows.map((c) => c.attempts), [1, 0]);
      expect(rows.map((c) => c.state), ['pending', 'pending']);

      // The move reaches the retry limit: stuck, and the delete still waits.
      await (r.db.update(r.db.pendingChanges)
            ..where((t) => t.id.equals(rows.first.id)))
          .write(const PendingChangesCompanion(attempts: Value(4)));
      await r.emails.flushPendingChanges('acc-1', 'pw');
      expect(spy.calls, isEmpty);
      rows = await queue(r);
      expect(rows.map((c) => c.state), ['stuck', 'pending']);
      await r.emails.flushPendingChanges('acc-1', 'pw');
      expect(spy.calls, isEmpty, reason: 'not due yet; the delete waits');

      // Retried now, the server refuses it: the delete fails with it.
      refused = true;
      await r.emails.retryMutation(rows.first.id);
      await r.emails.flushPendingChanges('acc-1', 'pw');
      expect(spy.calls, isEmpty);
      rows = await queue(r);
      expect(rows.map((c) => c.state), ['failed', 'failed']);
      expect(rows.last.lastError, 'depends on failed change #${rows.first.id}');
    });

    test('a move after a failed one goes back to the first source', () async {
      // INBOX → Archive fails (no Archive), so Archive → Trash cannot
      // happen either: the mail is in INBOX, not in Trash.
      final r = await rig(
        _MoveFailsImapClient('NO [TRYCREATE] Mailbox does not exist'),
      );
      await r.emails.moveEmail(id, 'Archive');
      await r.emails.moveEmail(id, 'Trash');

      await r.emails.flushPendingChanges('acc-1', 'pw');

      final rows = await queue(r);
      expect(rows.map((c) => c.state), ['failed', 'failed']);
      expect(rows.last.attempts, 0);
      expect((await r.emails.getEmail(id))!.mailboxPath, 'INBOX');
    });

    test('wake-up keeps the failed change and the mail where it is', () async {
      final r = await rig(_MoveFailsImapClient.refusing());
      final past = DateTime(2024);
      Future<void> snoozed(String rowId) async {
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: rowId,
                accountId: 'acc-1',
                mailboxPath: 'Snoozed',
                uid: 9,
                receivedAt: DateTime(2024),
                snoozedUntil: Value(past),
                snoozedFromMailboxPath: const Value('INBOX'),
              ),
            );
      }

      Future<void> failed(String rowId, String changeType) =>
          r.db.into(r.db.pendingChanges).insert(
                PendingChangesCompanion.insert(
                  accountId: 'acc-1',
                  resourceType: 'Email',
                  resourceId: rowId,
                  changeType: changeType,
                  payload: jsonEncode({
                    'uid': 9,
                    'mailboxPath': 'Snoozed',
                    if (changeType == 'move') 'dest': 'Archive',
                  }),
                  createdAt: DateTime.now(),
                  attempts: const Value(5),
                  lastError: const Value('NO'),
                  state: const Value('failed'),
                ),
              );
      // A failed move out of Snoozed: the wake-up leaves this mail alone.
      await snoozed('acc-1:Snoozed:9');
      await failed('acc-1:Snoozed:9', 'move');
      // A failed delete: the wake-up unsnoozes, but must not settle the
      // user's failure.
      await snoozed('acc-1:Snoozed:10');
      await failed('acc-1:Snoozed:10', 'delete');

      expect(await r.emails.wakeUpEmails('acc-1'), 1);

      expect(
        (await r.emails.getEmail('acc-1:Snoozed:9'))!.mailboxPath,
        'Snoozed',
      );
      expect(
        (await r.emails.getEmail('acc-1:Snoozed:10'))!.mailboxPath,
        'INBOX',
      );
      expect(
        (await queue(r))
            .map((c) => '${c.resourceId} ${c.changeType} ${c.state}'),
        [
          'acc-1:Snoozed:9 move failed',
          'acc-1:Snoozed:10 delete failed',
          'acc-1:Snoozed:10 unsnooze pending',
        ],
      );
    });

    test('a failed move of a snoozed mail brings the snooze back', () async {
      const snoozedId = 'acc-1:Snoozed:5';
      final until = DateTime(2030, 1, 2, 9);
      final r = await rig(
        SnoozeSpyImapClient(
          onUidMove: () async => throw imap.ImapException(
            imap.ImapClient(),
            'NO [CANNOT] server said no',
          ),
        ),
      );
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: snoozedId,
              accountId: 'acc-1',
              mailboxPath: 'Snoozed',
              uid: 5,
              receivedAt: DateTime(2024),
              snoozedUntil: Value(until),
              // The server has the snooze (the `keywords` overlay).
              srvSnoozedUntil: Value(until),
              snoozedFromMailboxPath: const Value('INBOX'),
              srvMailboxPath: const Value('Snoozed'),
              srvUid: const Value(5),
            ),
          );
      // Filing a snoozed mail by hand ends its snooze.
      await r.emails.moveEmail(snoozedId, 'Archive');
      expect((await r.emails.getEmail(snoozedId))!.snoozedUntil, isNull);

      await giveUp(r);

      final back = (await r.emails.getEmail(snoozedId))!;
      expect(back.mailboxPath, 'Snoozed');
      expect(back.snoozedUntil, until);
      expect(back.snoozedFromMailboxPath, 'INBOX');
    });

    test('Retry shows the move again and queues it last', () async {
      final r = await rig(_MoveFailsImapClient.refusing());
      await r.emails.moveEmail(id, 'Archive');
      await giveUp(r);
      final failed = await change(r, 'move');
      expect(failed.state, 'failed');
      expect((await r.emails.getEmail(id))!.mailboxPath, 'INBOX');

      await r.emails.retryMutation(failed.id);

      final retried = await change(r, 'move');
      expect(retried.id, greaterThan(failed.id));
      expect(retried.state, 'pending');
      expect(retried.attempts, 0);
      expect((await r.emails.getEmail(id))!.mailboxPath, 'Archive');
    });

    test('Retry of a failed flag change shows the flag again', () async {
      final r = await rig(_MoveFailsImapClient.refusing());
      final rowId = await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'Email',
              resourceId: id,
              changeType: 'flag_flagged',
              payload: '{"uid":5,"mailboxPath":"INBOX","flagged":true}',
              createdAt: DateTime.now(),
              attempts: const Value(5),
              lastError: const Value('NO'),
              state: const Value('failed'),
            ),
          );

      await r.emails.retryMutation(rowId);

      expect((await r.emails.getEmail(id))!.isFlagged, isTrue);
      expect((await change(r, 'flag_flagged')).state, 'pending');
    });
  });

  group('concurrent moves', () {
    test(
      'two simultaneous moves enqueue two changes and leave email in last destination',
      () async {
        final r = _makeRepos();
        await r.accounts.addAccount(_account, 'pw');
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:5',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 5,
                receivedAt: DateTime(2024),
              ),
            );

        // Fire both moves without awaiting to exercise concurrent enqueue logic.
        final f1 = r.emails.moveEmail('acc-1:5', 'Archive');
        final f2 = r.emails.moveEmail('acc-1:5', 'Trash');
        await Future.wait([f1, f2]);

        final changes = await r.db.select(r.db.pendingChanges).get();
        expect(changes, hasLength(2));
        expect(changes.map((c) => c.changeType), everyElement('move'));

        final destinations =
            changes.map((c) => (jsonDecode(c.payload) as Map)['dest']).toSet();
        expect(destinations, containsAll(['Archive', 'Trash']));

        final email = await r.emails.getEmail('acc-1:5');
        expect(
          email!.mailboxPath,
          anyOf('Archive', 'Trash'),
          reason:
              'email must be optimistically moved to one of the two destinations',
        );
      },
    );
  });

  group('IMAP SMTP auth failure', () {
    test('sendEmail propagates SMTP authentication error', () async {
      final r = _makeRepos(
        smtpConnect: (Account _, String __, String ___) => Future.error(
          Exception('535 5.7.8 Authentication credentials invalid'),
        ),
      );
      await r.accounts.addAccount(_account, 'pw');

      const draft = EmailDraft(
        from: EmailAddress(name: 'Alice', email: 'alice@example.com'),
        to: [EmailAddress(name: 'Bob', email: 'bob@example.com')],
        cc: [],
        subject: 'Test',
        body: 'Body',
      );

      await expectLater(
        r.emails.sendEmail('acc-1', draft),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('535'),
          ),
        ),
      );
    });
  });

  group('IMAP send hang protection', () {
    const draft = EmailDraft(
      from: EmailAddress(name: 'Alice', email: 'alice@example.com'),
      to: [EmailAddress(name: 'Alice', email: 'alice@example.com')],
      cc: [],
      subject: 'Test',
      body: 'Body',
    );

    test('sendEmail aborts with TimeoutException when SMTP send hangs',
        () async {
      final hangingSmtp = _HangingSmtpClient();
      final r = _makeRepos(
        sendOperationTimeout: const Duration(milliseconds: 50),
        smtpConnect: (Account _, String __, String ___) async => hangingSmtp,
        imapConnect: (Account _, String __, String ___) async =>
            _AppendCapturingImapClient(),
      );
      await r.accounts.addAccount(_account, 'pw');

      await expectLater(
        r.emails.sendEmail('acc-1', draft),
        throwsA(isA<TimeoutException>()),
      );
      expect(
        hangingSmtp.quitCalled,
        isTrue,
        reason: 'quit must run in finally',
      );
    });

    test('sendEmail passes responseTimeout through to IMAP appendMessage',
        () async {
      final spy = _AppendCapturingImapClient();
      final r = _makeRepos(
        sendOperationTimeout: const Duration(seconds: 7),
        smtpConnect: (Account _, String __, String ___) async =>
            _NoOpSmtpClient(),
        imapConnect: (Account _, String __, String ___) async => spy,
      );
      await r.accounts.addAccount(_account, 'pw');

      await r.emails.sendEmail('acc-1', draft);

      expect(spy.lastAppendTimeout, const Duration(seconds: 7));
    });

    test('sendEmail aborts with TimeoutException when SMTP connect hangs',
        () async {
      final r = _makeRepos(
        sendOperationTimeout: const Duration(milliseconds: 50),
        smtpConnect: (Account _, String __, String ___) =>
            Completer<imap.SmtpClient>().future,
        imapConnect: (Account _, String __, String ___) async =>
            _AppendCapturingImapClient(),
      );
      await r.accounts.addAccount(_account, 'pw');

      await expectLater(
        r.emails.sendEmail('acc-1', draft),
        throwsA(isA<TimeoutException>()),
      );
    });

    test('a connect may take longer than one send operation', () async {
      // Three 20s connect attempts on a dead path outlast the 50s send
      // bound; the connect's own "could not reach" must win over a
      // "SMTP connect/auth timed out".
      final r = _makeRepos(
        sendOperationTimeout: const Duration(milliseconds: 50),
        connectOperationTimeout: const Duration(seconds: 5),
        smtpConnect: (Account _, String __, String ___) async {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          throw const SocketException(
            'Could not connect to smtp.example.com:465: no answer within 20s',
          );
        },
        imapConnect: (Account _, String __, String ___) async =>
            _AppendCapturingImapClient(),
      );
      await r.accounts.addAccount(_account, 'pw');

      await expectLater(
        r.emails.sendEmail('acc-1', draft),
        throwsA(isA<SocketException>()),
      );
    });

    test('the connect budget is three 20s attempts plus the delays', () {
      expect(connectRetryBudget, const Duration(seconds: 62));
    });

    test(
      'sendEmail treats a hung IMAP Sent-copy connect as best-effort (#755)',
      () async {
        // The SMTP send has already committed the message, so a hung IMAP
        // connect for the Sent copy must NOT fail the send — otherwise the
        // outbox would re-send an already-delivered message. It is swallowed
        // and logged instead.
        final recorder = _PushStatusRecorder();
        final r = _makeRepos(
          sendOperationTimeout: const Duration(milliseconds: 50),
          smtpConnect: (Account _, String __, String ___) async =>
              _NoOpSmtpClient(),
          imapConnect: (Account _, String __, String ___) =>
              Completer<imap.ImapClient>().future,
          appLogger: AppLogger(recorder),
        );
        await r.accounts.addAccount(_account, 'pw');

        // Completes normally rather than throwing.
        await r.emails.sendEmail('acc-1', draft);
        expect(
          recorder.entries.map((e) => e.event),
          contains('outbox.send.sent_copy_failed'),
        );
      },
    );

    test(
      'sendEmail still logs out after a hung IMAP createMailbox (#755)',
      () async {
        final hangingMailbox = _HangingCreateMailboxImapClient();
        final recorder = _PushStatusRecorder();
        final r = _makeRepos(
          sendOperationTimeout: const Duration(milliseconds: 50),
          smtpConnect: (Account _, String __, String ___) async =>
              _NoOpSmtpClient(),
          imapConnect: (Account _, String __, String ___) async =>
              hangingMailbox,
          appLogger: AppLogger(recorder),
        );
        await r.accounts.addAccount(_account, 'pw');

        // Best-effort Sent copy: the hang is swallowed, the send succeeds, and
        // logout still runs in the finally so the connection isn't leaked.
        await r.emails.sendEmail('acc-1', draft);
        expect(
          hangingMailbox.logoutCalled,
          isTrue,
          reason: 'logout must run in finally even when the Sent copy fails',
        );
        expect(
          recorder.entries.map((e) => e.event),
          contains('outbox.send.sent_copy_failed'),
        );
      },
    );

    test(
      'SMTP connect timeout carries phase name + host:port so the sent-queue '
      'row surfaces the root cause (#323)',
      () async {
        final r = _makeRepos(
          sendOperationTimeout: const Duration(milliseconds: 50),
          smtpConnect: (Account _, String __, String ___) =>
              Completer<imap.SmtpClient>().future,
          imapConnect: (Account _, String __, String ___) async =>
              _AppendCapturingImapClient(),
        );
        await r.accounts.addAccount(_account, 'pw');

        await expectLater(
          r.emails.sendEmail('acc-1', draft),
          throwsA(
            isA<TimeoutException>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('SMTP connect/auth timed out'),
                contains('smtp.example.com'),
              ),
            ),
          ),
        );
      },
    );

    test(
      'a failed IMAP Sent copy is logged with the IMAP host:port (#755)',
      () async {
        // The information that used to ride on the thrown error now lands in
        // the best-effort warning log instead (the send itself succeeds).
        final recorder = _PushStatusRecorder();
        final r = _makeRepos(
          sendOperationTimeout: const Duration(milliseconds: 50),
          smtpConnect: (Account _, String __, String ___) async =>
              _NoOpSmtpClient(),
          imapConnect: (Account _, String __, String ___) =>
              Completer<imap.ImapClient>().future,
          appLogger: AppLogger(recorder),
        );
        await r.accounts.addAccount(_account, 'pw');

        await r.emails.sendEmail('acc-1', draft);
        final warning = recorder.entries.firstWhere(
          (e) => e.event == 'outbox.send.sent_copy_failed',
        );
        expect(warning.message, contains('imap.example.com'));
      },
    );
  });

  group('Sent copy lands in the Sent folder (#918)', () {
    const draft = EmailDraft(
      from: EmailAddress(name: 'Alice', email: 'alice@example.com'),
      to: [EmailAddress(name: 'Bob', email: 'bob@example.com')],
      cc: [],
      subject: 'Test',
      body: 'Body',
      messageId: '<sent-1@example.com>',
    );

    Future<void> seedMailbox(
      AppDatabase db,
      String path, {
      required String role,
    }) =>
        db.into(db.mailboxes).insert(
              MailboxesCompanion.insert(
                id: 'acc-1:$path',
                accountId: 'acc-1',
                path: path,
                name: path,
                role: Value(role),
              ),
            );

    test(
      'APPENDs to the mailbox the server flags as Sent, without creating one',
      () async {
        // Hardcoding 'Sent' used to CREATE a second top-level folder here and
        // file the copy into it, leaving the Sent folder the app displays
        // (role = 'sent') empty.
        final spy = _AppendCapturingImapClient(appendUid: 11);
        final r = _makeRepos(
          smtpConnect: (Account _, String __, String ___) async =>
              _NoOpSmtpClient(),
          imapConnect: (Account _, String __, String ___) async => spy,
        );
        await r.accounts.addAccount(_account, 'pw');
        await seedMailbox(r.db, 'INBOX.Sent', role: 'sent');

        await r.emails.sendEmail('acc-1', draft);

        expect(spy.appendedToPath, 'INBOX.Sent');
        expect(spy.createdMailboxes, isEmpty);
      },
    );

    test(
      'falls back to creating "Sent" when the account has no sent-role folder',
      () async {
        final spy = _AppendCapturingImapClient(appendUid: 11);
        final r = _makeRepos(
          smtpConnect: (Account _, String __, String ___) async =>
              _NoOpSmtpClient(),
          imapConnect: (Account _, String __, String ___) async => spy,
        );
        await r.accounts.addAccount(_account, 'pw');

        await r.emails.sendEmail('acc-1', draft);

        expect(spy.appendedToPath, 'Sent');
        expect(spy.createdMailboxes, ['Sent']);
      },
    );

    test('the message shows up in Sent immediately, with no sync', () async {
      final r = _makeRepos(
        smtpConnect: (Account _, String __, String ___) async =>
            _NoOpSmtpClient(),
        imapConnect: (Account _, String __, String ___) async =>
            _AppendCapturingImapClient(appendUid: 11),
      );
      await r.accounts.addAccount(_account, 'pw');
      await seedMailbox(r.db, 'INBOX.Sent', role: 'sent');

      await r.emails.sendEmail('acc-1', draft);

      final sent = await r.emails.observeEmails('acc-1', 'INBOX.Sent').first;
      expect(sent, hasLength(1));
      expect(sent.single.subject, 'Test');
      expect(sent.single.to.single.email, 'bob@example.com');
      expect(sent.single.isSeen, isTrue, reason: 'you wrote it');
      // APPENDUID told us the UID, so the row records the location a later
      // sync of this folder finds it by — that sync updates it instead of
      // duplicating it.
      expect(sent.single.id, startsWith('acc-1:~'));
      expect(
        (sent.single.srvMailboxPath, sent.single.srvUid),
        ('INBOX.Sent', 11),
      );
      expect(sent.single.uid, 11);
      expect(sent.single.isLocal, isFalse);

      // The body we composed is cached against that row, so the thread view
      // has something to show before the first fetch of this folder.
      final body = await (r.db.select(r.db.emailBodies)
            ..where((t) => t.emailId.equals(sent.single.id)))
          .getSingle();
      expect(body.textBody, 'Body');
    });

    test('Bcc goes into RCPT TO only; the Sent copy keeps the header (#1126)',
        () async {
      final smtp = _CapturingSmtpClient();
      final spy = _AppendCapturingImapClient(appendUid: 12);
      final r = _makeRepos(
        smtpConnect: (Account _, String __, String ___) async => smtp,
        imapConnect: (Account _, String __, String ___) async => spy,
      );
      await r.accounts.addAccount(_account, 'pw');
      await seedMailbox(r.db, 'INBOX.Sent', role: 'sent');
      // Enough Bcc recipients for the header to be folded over several
      // lines, which enough_mail's own Bcc stripping only half removes.
      final bcc = [
        for (var i = 0; i < 8; i++)
          EmailAddress(name: 'Hidden $i', email: 'hidden$i@example.com'),
      ];

      await r.emails.sendEmail(
        'acc-1',
        EmailDraft(
          from: draft.from,
          to: draft.to,
          cc: const [],
          bcc: bcc,
          subject: 'Test',
          body: 'Body',
        ),
      );

      expect(smtp.recipients, [
        'bob@example.com',
        for (final a in bcc) a.email,
      ]);
      expect(smtp.sentMime, isNot(contains(RegExp('^Bcc:', multiLine: true))));
      expect(smtp.sentMime, isNot(contains('hidden')));
      expect(spy.appendedMime, contains(RegExp('^Bcc:', multiLine: true)));
      for (final a in bcc) {
        expect(spy.appendedMime, contains(a.email));
      }

      final sent = await r.emails.observeEmails('acc-1', 'INBOX.Sent').first;
      expect(
        sent.single.bcc.map((a) => a.email),
        [for (final a in bcc) a.email],
      );
    });

    test('an address in both To and Bcc gets one RCPT TO (#1126)', () async {
      final smtp = _CapturingSmtpClient();
      final r = _makeRepos(
        smtpConnect: (Account _, String __, String ___) async => smtp,
        imapConnect: (Account _, String __, String ___) async =>
            _AppendCapturingImapClient(appendUid: 13),
      );
      await r.accounts.addAccount(_account, 'pw');

      await r.emails.sendEmail(
        'acc-1',
        EmailDraft(
          from: draft.from,
          to: draft.to,
          cc: const [EmailAddress(email: 'carol@example.com')],
          bcc: const [
            EmailAddress(email: 'BOB@Example.com'),
            EmailAddress(email: 'Carol@example.com'),
            EmailAddress(email: 'dave@example.com'),
          ],
          subject: 'Test',
          body: 'Body',
        ),
      );

      expect(smtp.recipients, [
        'bob@example.com',
        'carol@example.com',
        'dave@example.com',
      ]);
    });

    test('without UIDPLUS it still shows up, as a virtual row', () async {
      final r = _makeRepos(
        smtpConnect: (Account _, String __, String ___) async =>
            _NoOpSmtpClient(),
        imapConnect: (Account _, String __, String ___) async =>
            _AppendCapturingImapClient(),
      );
      await r.accounts.addAccount(_account, 'pw');
      await seedMailbox(r.db, 'INBOX.Sent', role: 'sent');

      await r.emails.sendEmail('acc-1', draft);

      final sent = await r.emails.observeEmails('acc-1', 'INBOX.Sent').first;
      expect(sent, hasLength(1));
      expect(sent.single.subject, 'Test');
      expect(
        sent.single.isLocal,
        isTrue,
        reason: 'filled in place by the real message on the next sync',
      );

      // A virtual row has no server copy to fetch, so its body is always
      // served from the cache we just wrote.
      final body = await r.emails.getEmailBody(sent.single.id);
      expect(body.textBody, 'Body');
    });

    test('a second send of the message reuses its virtual Sent copy', () async {
      final r = _makeRepos(
        smtpConnect: (Account _, String __, String ___) async =>
            _NoOpSmtpClient(),
        imapConnect: (Account _, String __, String ___) async =>
            _AppendCapturingImapClient(),
      );
      await r.accounts.addAccount(_account, 'pw');
      await seedMailbox(r.db, 'INBOX.Sent', role: 'sent');
      final again = EmailDraft(
        from: draft.from,
        to: draft.to,
        cc: const [],
        subject: 'Test',
        body: 'Body',
        messageId: '<resend-1@example.com>',
      );

      await r.emails.sendEmail('acc-1', again);
      final first = await r.emails.observeEmails('acc-1', 'INBOX.Sent').first;
      await r.emails.sendEmail('acc-1', again);

      final sent = await r.emails.observeEmails('acc-1', 'INBOX.Sent').first;
      expect(sent.map((e) => e.id), [first.single.id]);
      expect(sent.single.isVirtualSentCopy, isTrue);
    });

    test(
      'the virtual Sent copy matches the Sent arrival in place, and the '
      'inbox note the inbox arrival',
      () async {
        // A mail to yourself leaves both virtual rows behind. Pairing them up
        // the wrong way round would move the inbox arrival into Sent.
        final r = _makeRepos(
          smtpConnect: (Account _, String __, String ___) async =>
              _NoOpSmtpClient(),
          imapConnect: (Account _, String __, String ___) async =>
              _AppendCapturingImapClient(),
        );
        await r.accounts.addAccount(_account, 'pw');
        await seedMailbox(r.db, 'INBOX', role: 'inbox');
        await seedMailbox(r.db, 'INBOX.Sent', role: 'sent');

        const selfDraft = EmailDraft(
          from: EmailAddress(email: 'alice@example.com'),
          to: [EmailAddress(email: 'alice@example.com')],
          cc: [],
          subject: 'note',
          body: 'remember milk',
          messageId: '<self-1@example.com>',
        );
        await r.emails.enqueueSend('acc-1', selfDraft);
        await r.emails.sendNow('acc-1');

        final note =
            (await r.emails.observeEmails('acc-1', 'INBOX').first).single;
        expect(note.isLocal, isTrue);
        final sentCopy =
            (await r.emails.observeEmails('acc-1', 'INBOX.Sent').first).single;
        expect(sentCopy.isLocal, isTrue);

        // The real message is delivered to the inbox.
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:INBOX:42',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 42,
                receivedAt: DateTime(2024, 6),
                subject: const Value('note'),
                messageId: const Value('self-1@example.com'),
                threadId: const Value('self-1@example.com'),
                srvMailboxPath: const Value('INBOX'),
                srvUid: const Value(42),
              ),
            );
        await r.emails.matchArrivalForTest(
          'acc-1',
          'INBOX',
          'acc-1:INBOX:42',
          'self-1@example.com',
        );

        // The real message filled the inbox note in place (it keeps its id
        // and is a server row now) — and it stayed in the inbox rather than
        // being dragged into Sent. Matching the Sent copy here would have
        // queued a move to INBOX.Sent.
        final inbox = await r.emails.observeEmails('acc-1', 'INBOX').first;
        expect(inbox, hasLength(1));
        expect(inbox.single.id, note.id);
        expect(inbox.single.isLocal, isFalse);
        expect(await _changeTypes(r.db), isNot(contains('move')));

        // The Sent copy is untouched; it waits for the Sent arrival.
        final sent = await r.emails.observeEmails('acc-1', 'INBOX.Sent').first;
        expect(sent, hasLength(1));
        expect(sent.single.isLocal, isTrue);

        // Which now fills it in place.
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:INBOX.Sent:7',
                accountId: 'acc-1',
                mailboxPath: 'INBOX.Sent',
                uid: 7,
                receivedAt: DateTime(2024, 6),
                subject: const Value('note'),
                messageId: const Value('self-1@example.com'),
                threadId: const Value('self-1@example.com'),
                srvMailboxPath: const Value('INBOX.Sent'),
                srvUid: const Value(7),
              ),
            );
        await r.emails.matchArrivalForTest(
          'acc-1',
          'INBOX.Sent',
          'acc-1:INBOX.Sent:7',
          'self-1@example.com',
        );

        final sentAfter =
            await r.emails.observeEmails('acc-1', 'INBOX.Sent').first;
        expect(sentAfter, hasLength(1));
        expect(sentAfter.single.id, sentCopy.id);
        expect(sentAfter.single.isLocal, isFalse);
        expect(await _changeTypes(r.db), isNot(contains('move')));
      },
    );
  });

  group('IMAP folder deleted on server', () {
    test(
      'syncEmails prunes local mailbox when SELECT raises NONEXISTENT',
      () async {
        final r = _makeRepos(
          imapConnect: (Account _, String __, String ___) async =>
              _NonExistentSelectImapClient(),
        );
        await r.accounts.addAccount(_account, 'pw');

        // Seed a local mailbox + email + checkpoint + pending change.
        await r.db.into(r.db.mailboxes).insert(
              MailboxesCompanion.insert(
                id: 'acc-1:Old',
                accountId: 'acc-1',
                path: 'Old',
                name: 'Old',
              ),
            );
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:Old:1',
                accountId: 'acc-1',
                mailboxPath: 'Old',
                uid: 1,
                receivedAt: DateTime(2024),
                srvMailboxPath: const Value('Old'),
                srvUid: const Value(1),
              ),
            );
        await r.db.into(r.db.syncStates).insertOnConflictUpdate(
              SyncStatesCompanion.insert(
                accountId: 'acc-1',
                resourceType: 'IMAP:Old',
                state: '{"uidValidity":1,"lastUid":1}',
                syncedAt: DateTime(2024),
              ),
            );
        await r.db.into(r.db.pendingChanges).insert(
              PendingChangesCompanion.insert(
                accountId: 'acc-1',
                resourceType: 'email',
                resourceId: 'acc-1:Old:1',
                changeType: 'flag_seen',
                payload: jsonEncode({
                  'uid': 1,
                  'mailboxPath': 'Old',
                  'seen': true,
                }),
                createdAt: DateTime.now(),
              ),
            );

        // Must return zero, not throw.
        final result = await r.emails.syncEmails('acc-1', 'Old');
        expect(result.fetched, 0);

        final mailboxes = await r.db.select(r.db.mailboxes).get();
        expect(mailboxes, isEmpty);
        final emails = await r.db.select(r.db.emails).get();
        expect(emails, isEmpty);
        final states = await r.db.select(r.db.syncStates).get();
        expect(states.where((s) => s.resourceType == 'IMAP:Old'), isEmpty);
        // The queued change can no longer apply: failed, not deleted.
        final pending = await r.db.select(r.db.pendingChanges).getSingle();
        expect(pending.state, 'failed');
        expect(pending.lastError, 'folder removed on the server');
      },
    );

    test('a change whose source folder is gone counts as applied', () async {
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async =>
            _NonExistentSelectImapClient(),
      );
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'Email',
              resourceId: 'acc-1:Old:1',
              changeType: 'move',
              payload: jsonEncode({
                'uid': 1,
                'mailboxPath': 'Old',
                'dest': 'Archive',
              }),
              createdAt: DateTime.now(),
            ),
          );

      expect(await r.emails.flushPendingChanges('acc-1', 'pw'), 1);
      expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);
    });

    // The moved row sits in Archive with the gone folder's UID (#1268): it
    // is removed, and the App Log says why the mail vanished.
    test('a move whose source folder is gone removes the row and logs it',
        () async {
      final recorder = _PushStatusRecorder();
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async =>
            _NonExistentSelectImapClient(),
        appLogger: AppLogger(recorder),
      );
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:Old:1',
              accountId: 'acc-1',
              mailboxPath: 'Archive',
              uid: 1,
              receivedAt: DateTime(2024),
              subject: const Value('Quarterly report'),
              messageId: const Value('m1@example.com'),
              srvMailboxPath: const Value('Old'),
              srvUid: const Value(1),
            ),
          );
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'Email',
              resourceId: 'acc-1:Old:1',
              changeType: 'move',
              payload: jsonEncode({
                'uid': 1,
                'mailboxPath': 'Old',
                'dest': 'Archive',
                'messageId': 'm1@example.com',
              }),
              createdAt: DateTime.now(),
            ),
          );

      expect(await r.emails.flushPendingChanges('acc-1', 'pw'), 1);
      expect(await r.db.select(r.db.emails).get(), isEmpty);
      final removed = recorder.entries
          .singleWhere((e) => e.event == 'pending_change.local_row_removed');
      expect(removed.level, AppLogLevel.warn);
      expect(removed.emailId, isNull);
      expect(removed.mailboxPath, 'Archive');
      expect(removed.message, contains('Quarterly report'));
      expect(removed.message, contains('source folder no longer exists'));
      final skipped = recorder.entries
          .singleWhere((e) => e.event == 'pending_change.skipped_gone');
      expect(skipped.emailId, isNull);
    });

    // The row now holds another mail (its Message-ID differs from the one
    // the move was queued for): it is kept, and nothing says it was removed.
    test('a move whose source folder is gone keeps a row of another mail',
        () async {
      final recorder = _PushStatusRecorder();
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async =>
            _NonExistentSelectImapClient(),
        appLogger: AppLogger(recorder),
      );
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:Old:1',
              accountId: 'acc-1',
              mailboxPath: 'Archive',
              uid: 1,
              receivedAt: DateTime(2024),
              messageId: const Value('other@example.com'),
              srvMailboxPath: const Value('Old'),
              srvUid: const Value(1),
            ),
          );
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'Email',
              resourceId: 'acc-1:Old:1',
              changeType: 'move',
              payload: jsonEncode({
                'uid': 1,
                'mailboxPath': 'Old',
                'dest': 'Archive',
                'messageId': 'm1@example.com',
              }),
              createdAt: DateTime.now(),
            ),
          );

      expect(await r.emails.flushPendingChanges('acc-1', 'pw'), 1);
      expect(await r.db.select(r.db.emails).get(), hasLength(1));
      expect(
        recorder.entries.where(
          (e) => e.event == 'pending_change.local_row_removed',
        ),
        isEmpty,
      );
      final skipped = recorder.entries
          .singleWhere((e) => e.event == 'pending_change.skipped_gone');
      expect(skipped.emailId, 'acc-1:Old:1');
    });
  });

  group('IMAP body connection pooling (#679)', () {
    Future<void> seedEmail(AppDatabase db, int uid) =>
        db.into(db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:INBOX:$uid',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: uid,
                srvUid: Value(uid),
                receivedAt: DateTime(2024),
              ),
            );

    test('sequential body fetches share one connection', () async {
      var connects = 0;
      final client = _PoolBodyImapClient();
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async {
          connects++;
          return client;
        },
      );
      addTearDown(r.emails.dispose);
      await r.accounts.addAccount(_account, 'pw');
      for (var uid = 1; uid <= 3; uid++) {
        await seedEmail(r.db, uid);
      }

      for (var uid = 1; uid <= 3; uid++) {
        await r.emails.getEmailBody('acc-1:INBOX:$uid');
      }

      expect(connects, 1, reason: 'one login for the whole run, not three');
      expect(client.fetches, 3);
      expect(client.loggedOut, isFalse, reason: 'pooled client stays open');
    });

    test('a fetch arriving while the pooled client is busy gets its own',
        () async {
      final clients = <_PoolBodyImapClient>[];
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async {
          final client = _PoolBodyImapClient();
          clients.add(client);
          return client;
        },
      );
      addTearDown(r.emails.dispose);
      await r.accounts.addAccount(_account, 'pw');
      await seedEmail(r.db, 1);
      await seedEmail(r.db, 2);

      // Both in flight at once: the second must not wait for the first.
      await Future.wait([
        r.emails.getEmailBody('acc-1:INBOX:1'),
        r.emails.getEmailBody('acc-1:INBOX:2'),
      ]);

      expect(clients, hasLength(2));
      expect(
        clients.last.loggedOut,
        isTrue,
        reason: 'the non-pooled connection is closed after its fetch',
      );
    });

    test('a dropped pooled connection is retried on a fresh one', () async {
      final clients = <_PoolBodyImapClient>[];
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async {
          final client = _PoolBodyImapClient();
          clients.add(client);
          return client;
        },
      );
      addTearDown(r.emails.dispose);
      await r.accounts.addAccount(_account, 'pw');
      await seedEmail(r.db, 1);
      await seedEmail(r.db, 2);

      // First fetch pools a connection; then the server drops it.
      await r.emails.getEmailBody('acc-1:INBOX:1');
      clients.single.failFetches = true;

      final body = await r.emails.getEmailBody('acc-1:INBOX:2');

      expect(body.textBody, contains('Backfilled preview body.'));
      expect(clients, hasLength(2), reason: 'reconnected after the drop');
    });

    test('a failure on a fresh connection is not retried', () async {
      var connects = 0;
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async {
          connects++;
          return _PoolBodyImapClient(failFetches: true);
        },
      );
      addTearDown(r.emails.dispose);
      await r.accounts.addAccount(_account, 'pw');
      await seedEmail(r.db, 1);

      await expectLater(
        r.emails.getEmailBody('acc-1:INBOX:1'),
        throwsA(isA<imap.ImapException>()),
      );
      expect(connects, 1, reason: 'nothing to blame on a stale connection');
    });

    test('dispose closes the pooled connection', () async {
      var connects = 0;
      final clients = <_PoolBodyImapClient>[];
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async {
          connects++;
          final client = _PoolBodyImapClient();
          clients.add(client);
          return client;
        },
      );
      await r.accounts.addAccount(_account, 'pw');
      await seedEmail(r.db, 1);
      await seedEmail(r.db, 2);

      await r.emails.getEmailBody('acc-1:INBOX:1');
      await r.emails.dispose();
      expect(clients.single.loggedOut, isTrue);

      await r.emails.getEmailBody('acc-1:INBOX:2');
      expect(connects, 2);
      addTearDown(r.emails.dispose);
    });
  });

  group('IMAP move-stable server id (RFC 8474 EMAILID / X-GM-MSGID, #589)', () {
    test('_fetchAndUpsertImap stores the server id returned for each UID',
        () async {
      final r = _makeRepos(
        imapConnect: (_, __, ___) async => _ObjectIdSyncImapClient(
          serverInfo: _objectIdServerInfo(),
          uidsByMailbox: {
            'INBOX': [1],
          },
        ),
        fetchObjectIds: (_, seq, __) async => {
          for (final uid in seq.toList())
            if (uid == 1) uid: 'E-stable-1',
        },
      );
      await r.accounts.addAccount(_account, 'pw');

      await r.emails.syncEmails('acc-1', 'INBOX');

      final row = await (r.db.select(r.db.emails)
            ..where((t) => t.srvUid.equals(1)))
          .getSingle();
      expect(row.serverEmailId, 'E-stable-1');
    });

    test(
        'a foreign move carries the row over with its id, cached body and '
        'undo refs; the destination row is merged into it', () async {
      final r = _makeRepos(
        imapConnect: (_, __, ___) async => _MovedAwayImapClient(),
      );
      await r.accounts.addAccount(_account, 'pw');

      // Source row (INBOX) with a cached body, and the destination row
      // (Archive) that carries the same move-stable server id.
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:INBOX:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              receivedAt: DateTime(2024),
              serverEmailId: const Value('E1'),
              srvMailboxPath: const Value('INBOX'),
              srvUid: const Value(1),
            ),
          );
      await r.db.into(r.db.emailBodies).insert(
            EmailBodiesCompanion.insert(
              emailId: 'acc-1:INBOX:1',
              textBody: const Value('cached body'),
            ),
          );
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:Archive:100',
              accountId: 'acc-1',
              mailboxPath: 'Archive',
              uid: 100,
              receivedAt: DateTime(2024),
              serverEmailId: const Value('E1'),
              srvMailboxPath: const Value('Archive'),
              srvUid: const Value(100),
            ),
          );
      await r.db.into(r.db.undoActions).insert(
            UndoActionsCompanion.insert(
              id: 'undo-1',
              accountId: 'acc-1',
              createdAt: DateTime(2024),
              dataJson: jsonEncode({
                'emailIds': ['acc-1:INBOX:1'],
              }),
            ),
          );
      await r.db.into(r.db.appLogs).insert(
            AppLogsCompanion.insert(
              createdAt: DateTime(2024),
              level: 'info',
              event: 'email.open',
              message: 'opened',
              emailId: const Value('acc-1:INBOX:1'),
            ),
          );

      // Checkpoint so the sync goes incremental and reconciliation runs.
      await r.db.into(r.db.syncStates).insertOnConflictUpdate(
            SyncStatesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'IMAP:INBOX',
              state: '{"uidValidity":1,"lastUid":1,"highestModSeq":null}',
              syncedAt: DateTime(2024),
            ),
          );

      await r.emails.syncEmails('acc-1', 'INBOX');

      // The source row carries over to the mail's new location, with its
      // id; the destination row sync stored there is merged into it.
      final rows = await r.db.select(r.db.emails).get();
      expect(rows.map((e) => e.id), ['acc-1:INBOX:1']);
      final moved = rows.single;
      expect(
        (moved.mailboxPath, moved.uid, moved.srvMailboxPath, moved.srvUid),
        ('Archive', 100, 'Archive', 100),
      );
      final body = await (r.db.select(r.db.emailBodies)
            ..where((t) => t.emailId.equals('acc-1:INBOX:1')))
          .getSingleOrNull();
      expect(body?.textBody, 'cached body');
      final undo = await (r.db.select(r.db.undoActions)
            ..where((t) => t.id.equals('undo-1')))
          .getSingle();
      expect(undo.dataJson, contains('acc-1:INBOX:1'));
      expect(undo.dataJson, isNot(contains('acc-1:Archive:100')));
      // The per-message log keeps its email.
      final logs = await r.db.select(r.db.appLogs).get();
      expect(
        logs.where((l) => l.event == 'email.open').map((l) => l.emailId),
        ['acc-1:INBOX:1'],
      );
    });

    test('a genuine deletion (no matching server id elsewhere) is removed',
        () async {
      final r = _makeRepos(
        imapConnect: (_, __, ___) async => _MovedAwayImapClient(),
      );
      await r.accounts.addAccount(_account, 'pw');

      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:INBOX:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              receivedAt: DateTime(2024),
              serverEmailId: const Value('E1'),
              srvMailboxPath: const Value('INBOX'),
              srvUid: const Value(1),
            ),
          );
      await r.db.into(r.db.syncStates).insertOnConflictUpdate(
            SyncStatesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'IMAP:INBOX',
              state: '{"uidValidity":1,"lastUid":1,"highestModSeq":null}',
              syncedAt: DateTime(2024),
            ),
          );

      await r.emails.syncEmails('acc-1', 'INBOX');

      final rows = await r.db.select(r.db.emails).get();
      expect(rows, isEmpty);
    });
  });

  group('IMAP UID validity change', () {
    test('full re-sync wipes stale emails when uidValidity changes', () async {
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async =>
            _FakeImapClientUidValidity(456),
      );
      await r.accounts.addAccount(_account, 'pw');

      // Pre-seed two emails from the old server epoch (uidValidity=123).
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              receivedAt: DateTime(2024),
            ),
          );
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:2',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 2,
              receivedAt: DateTime(2024),
            ),
          );

      // Seed an IMAP checkpoint with the old uidValidity so the code detects
      // a mismatch and triggers a full re-sync.
      await r.db.into(r.db.syncStates).insertOnConflictUpdate(
            SyncStatesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'IMAP:INBOX',
              state: '{"uidValidity":123,"lastUid":2,"highestModSeq":null}',
              syncedAt: DateTime(2024),
            ),
          );

      await r.emails.syncEmails('acc-1', 'INBOX');

      // Old emails must be wiped; the fake server returns zero messages.
      final remaining = await r.db.select(r.db.emails).get();
      expect(remaining, isEmpty);

      // Checkpoint must be updated to the new uidValidity.
      final stateRow = await (r.db.select(r.db.syncStates)
            ..where(
              (t) =>
                  t.accountId.equals('acc-1') &
                  t.resourceType.equals('IMAP:INBOX'),
            ))
          .getSingleOrNull();
      expect(stateRow, isNotNull);
      final state = jsonDecode(stateRow!.state) as Map<String, dynamic>;
      expect(state['uidValidity'], 456);
    });
  });

  group('IMAP getEmailBody with attachment-disposition top-level part', () {
    test(
      'does not crash when ContentInfo.fetchId is empty (issue #182)',
      () async {
        // Regression test for #182: a single-part message whose top-level part
        // is itself marked Content-Disposition: attachment yields a ContentInfo
        // with an empty fetchId. MimeMessage.getPart('') throws, which used to
        // bubble up as an InvalidArgumentException from getEmailBody.
        final r = _makeRepos(
          imapConnect: (Account _, String __, String ___) async =>
              _AttachmentBodyImapClient(),
        );
        await r.accounts.addAccount(_account, 'pw');
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:1',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: 1,
                srvUid: const Value(1),
                receivedAt: DateTime(2024),
              ),
            );

        final body = await r.emails.getEmailBody('acc-1:1');

        final row = await (r.db.select(r.db.emailBodies)
              ..where((t) => t.emailId.equals('acc-1:1')))
            .getSingle();
        final attachments = (jsonDecode(row.attachmentsJson) as List<dynamic>)
            .cast<Map<String, dynamic>>();
        expect(attachments, hasLength(1));
        expect(attachments.first['filename'], 'document.pdf');
        expect(attachments.first['fetchPartId'], '');
        expect(body.emailId, 'acc-1:1');
      },
    );
  });

  group('JMAP fetchRawRfc822', () {
    // Regression tests for #264: the JMAP branch used `.first` on the
    // Email/get list, which threw an unhelpful `Bad state: No element` when
    // the server returned an empty list (email destroyed server-side or the
    // id was rewritten). The IMAP branch already guarded with a descriptive
    // StateError; the JMAP branch now matches.
    test('throws a descriptive StateError when the list is empty', () async {
      final r = _makeRepos(
        httpClient: _mockJmapEmails(
          apiResponses: [
            _emailGetOnly(state: 'es1', list: const []),
          ],
        ),
      );
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'jmap-1:e1',
              accountId: 'jmap-1',
              mailboxPath: 'mbx1',
              uid: 0,
              receivedAt: DateTime(2024),
              srvJmapId: const Value('e1'),
            ),
          );

      expect(
        () => r.emails.fetchRawRfc822('jmap-1:e1'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('e1'),
          ),
        ),
      );
    });

    test('throws when the returned email has no blobId', () async {
      final r = _makeRepos(
        httpClient: _mockJmapEmails(
          apiResponses: [
            _emailGetOnly(
              state: 'es1',
              list: [
                {'id': 'e1'},
              ],
            ),
          ],
        ),
      );
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'jmap-1:e1',
              accountId: 'jmap-1',
              mailboxPath: 'mbx1',
              uid: 0,
              receivedAt: DateTime(2024),
              srvJmapId: const Value('e1'),
            ),
          );

      expect(
        () => r.emails.fetchRawRfc822('jmap-1:e1'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('blobId'),
          ),
        ),
      );
    });
  });

  group('IMAP preview (issue #228)', () {
    test('syncEmails writes a preview snippet on the email and thread rows',
        () async {
      final messages = {
        42: _PreviewTestMessage(
          subject: 'Hello',
          from: 'sender@example.com',
          text: 'Line one.\r\nLine two — with a NBSP inside.',
          messageId: '<m42@example.com>',
        ),
      };
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async =>
            _PreviewSyncImapClient(messages: messages),
        fetchPreviewSnippets: _snippetsFor(messages),
      );
      await r.accounts.addAccount(_account, 'pw');

      await r.emails.syncEmails('acc-1', 'INBOX');

      final emailRow = await (r.db.select(r.db.emails)
            ..where((t) => t.srvUid.equals(42)))
          .getSingle();
      expect(
        emailRow.preview,
        'Line one. Line two — with a NBSP inside.',
      );

      final threadRow = await r.db.select(r.db.threads).getSingle();
      expect(threadRow.preview, emailRow.preview);
    });

    test('mail that arrives during a sync is fetched by the next one',
        () async {
      _PreviewTestMessage mail(int uid) => _PreviewTestMessage(
            subject: 'Mail $uid',
            from: 'alice@example.com',
            text: 'Hi',
            messageId: '<m$uid@example.com>',
          );
      final client = _LateArrivalImapClient(messages: {42: mail(42)});
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async => client,
      );
      await r.accounts.addAccount(_account, 'pw');
      await r.emails.syncEmails('acc-1', 'INBOX');

      // 43 arrives after this sync's search for new mail, before its
      // SEARCH ALL.
      client
        ..messages[43] = mail(43)
        ..late = 43;
      await r.emails.syncEmails('acc-1', 'INBOX');

      client.late = null;
      final next = await r.emails.syncEmails('acc-1', 'INBOX');

      // The checkpoint used to jump to 43 from SEARCH ALL, so 43 was never
      // fetched.
      expect(next.fetched, 1);
      final uids = (await r.db.select(r.db.emails).get()).map((e) => e.srvUid);
      expect(uids, contains(43));
    });

    test('a sync with nothing new fetches nothing', () async {
      // Like a real server, the fake answers `UID 43:*` with the newest
      // message (RFC 3501 reads n:* as *:n when n is past the last UID).
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async =>
            _PreviewSyncImapClient(
          messages: {
            42: _PreviewTestMessage(
              subject: 'Only mail',
              from: 'alice@example.com',
              text: 'Hi',
              messageId: '<m42@example.com>',
            ),
          },
        ),
      );
      await r.accounts.addAccount(_account, 'pw');

      final first = await r.emails.syncEmails('acc-1', 'INBOX');
      final second = await r.emails.syncEmails('acc-1', 'INBOX');

      expect(first.fetched, 1);
      // Used to fetch message 42 again and report "1 new" on every sync.
      expect(second.fetched, 0);
    });

    test('a mail read on another device is no longer bold in the list',
        () async {
      final client = _CondstoreImapClient(
        messages: {
          42: _PreviewTestMessage(
            subject: 'Lunch tomorrow?',
            from: 'alice@example.com',
            text: 'Noon?',
            messageId: '<m42@example.com>',
          ),
        },
      );
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async => client,
      );
      await r.accounts.addAccount(_account, 'pw');
      await r.emails.syncEmails('acc-1', 'INBOX');
      expect((await r.db.select(r.db.threads).getSingle()).hasUnread, isTrue);

      // Another client sets \Seen and \Flagged; HIGHESTMODSEQ moves on.
      client
        ..flags[42] = [r'\Seen', r'\Flagged']
        ..modSeq = 2;
      await r.emails.syncEmails('acc-1', 'INBOX');

      final email = await r.db.select(r.db.emails).getSingle();
      expect(email.isSeen, isTrue);
      // The list reads the thread row, which used to keep the old state.
      final thread = await r.db.select(r.db.threads).getSingle();
      expect(thread.hasUnread, isFalse);
      expect(thread.isFlagged, isTrue);
    });

    group('a read/star change made while sync reads the server flags', () {
      // The user marks the mail read while the server's FLAGS answer is on
      // its way; the change is queued and already pushed (no longer in
      // pendingChanges) by the time the answer lands. That answer predates
      // the change and must not write "unread" back.
      Future<
          ({
            _RacingFlagsImapClient client,
            ({
              AccountRepositoryImpl accounts,
              EmailRepositoryImpl emails,
              AppDatabase db
            }) r
          })> arrange() async {
        final client = _RacingFlagsImapClient(
          messages: {
            42: _PreviewTestMessage(
              subject: 'Lunch tomorrow?',
              from: 'alice@example.com',
              text: 'Noon?',
              messageId: '<m42@example.com>',
            ),
          },
        );
        final r = _makeRepos(
          imapConnect: (Account _, String __, String ___) async => client,
        );
        await r.accounts.addAccount(_account, 'pw');
        await r.emails.syncEmails('acc-1', 'INBOX');
        expect(
          (await r.emails.getEmail(await emailIdAt(r.db, 'INBOX', 42)))!.isSeen,
          isFalse,
        );
        client.beforeAnswer = (command) async {
          // Once, inside the next FLAGS fetch.
          if (command != 'FLAGS') return;
          client.beforeAnswer = null;
          await r.emails
              .setFlag(await emailIdAt(r.db, 'INBOX', 42), seen: true);
          // Flushed: the STORE reached the server after it built the answer,
          // and the change is acked (as the flush acks it).
          final ackSeq = await EmailStateWriter(r.db).nextReadSeq();
          await r.db.update(r.db.pendingChanges).write(
                PendingChangesCompanion(
                  state: const Value('acked'),
                  ackSeq: Value(ackSeq),
                ),
              );
        };
        return (client: client, r: r);
      }

      Future<void> expectStillRead(AppDatabase db) async {
        final email = await db.select(db.emails).getSingle();
        expect(email.isSeen, isTrue);
        final thread = await db.select(db.threads).getSingle();
        expect(thread.hasUnread, isFalse);
      }

      test('CONDSTORE refresh keeps it', () async {
        final (:client, :r) = await arrange();
        // Something else changed on the server; 42 is still unseen there.
        client.modSeq = 2;

        await r.emails.syncEmails('acc-1', 'INBOX');

        expect(client.beforeAnswer, isNull, reason: 'race not exercised');
        await expectStillRead(r.db);
      });

      test('periodic flag reconcile keeps it', () async {
        final (:client, :r) = await arrange();
        await (r.db.delete(r.db.syncStates)
              ..where(
                (t) => t.resourceType.equals('IMAP:FlagReconcile:INBOX'),
              ))
            .go();

        await r.emails.syncEmails('acc-1', 'INBOX');

        expect(client.beforeAnswer, isNull, reason: 'race not exercised');
        await expectStillRead(r.db);
      });

      test('the next sync still applies a later server change', () async {
        final (:client, :r) = await arrange();
        client.modSeq = 2;
        await r.emails.syncEmails('acc-1', 'INBOX');

        // Marked unread on another device afterwards.
        client
          ..flags[42] = []
          ..modSeq = 3;
        await r.emails.syncEmails('acc-1', 'INBOX');
        // The first read after the ack that contradicts the acked change
        // (the CONDSTORE refresh) keeps it, as the server may lag, and makes
        // the flag reconcile due; a read of the same sync run does not count
        // twice.
        expect(
          (await r.emails.getEmail(await emailIdAt(r.db, 'INBOX', 42)))!.isSeen,
          isTrue,
        );
        // The next sync runs the due reconcile: the server's value wins.
        await r.emails.syncEmails('acc-1', 'INBOX');

        expect(
          (await r.emails.getEmail(await emailIdAt(r.db, 'INBOX', 42)))!.isSeen,
          isFalse,
        );
        expect(await r.db.select(r.db.pendingChanges).get(), isEmpty);
      });
    });

    test(
        'syncEmails dates mail by INTERNALDATE, not the fetch time, '
        'when it has no Date header', () async {
      final messages = {
        42: _PreviewTestMessage(
          subject: 'No Date header',
          from: 'sender@example.com',
          text: 'Body',
          messageId: '<m42@example.com>',
          hasDateHeader: false,
          internalDate: '15-Oct-2026 14:22:10 +0200',
        ),
        43: _PreviewTestMessage(
          subject: 'Dated',
          from: 'sender@example.com',
          text: 'Body',
          messageId: '<m43@example.com>',
          internalDate: '16-Jun-2024 08:00:00 +0000',
        ),
      };
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async =>
            _PreviewSyncImapClient(messages: messages),
        fetchPreviewSnippets: _snippetsFor(messages),
      );
      await r.accounts.addAccount(_account, 'pw');

      await r.emails.syncEmails('acc-1', 'INBOX');

      final undated =
          await r.emails.getEmail(await emailIdAt(r.db, 'INBOX', 42));
      expect(undated!.sentAt, isNull);
      final arrived = DateTime.utc(2026, 10, 15, 12, 22, 10);
      expect(undated.receivedAt.toUtc(), arrived);
      final thread = (await r.emails.observeThreads('acc-1', 'INBOX').first)
          .singleWhere((t) => t.subject == 'No Date header');
      expect(thread.latestDate.toUtc(), arrived);

      // receivedAt is the server's arrival time; the Date header stays sentAt.
      final dated = await r.emails.getEmail(await emailIdAt(r.db, 'INBOX', 43));
      expect(dated!.sentAt!.toUtc(), DateTime.utc(2024, 6, 15, 12));
      expect(dated.receivedAt.toUtc(), DateTime.utc(2024, 6, 16, 8));
    });

    test(
        'syncEmails makes an undated message the thread latest when it '
        'arrived last', () async {
      // The reply has no Date header but the latest INTERNALDATE.
      final messages = {
        42: _PreviewTestMessage(
          subject: 'Topic',
          from: 'a@example.com',
          text: 'First',
          messageId: '<m42@example.com>',
          internalDate: '15-Jun-2024 12:00:00 +0000',
        ),
        43: _PreviewTestMessage(
          subject: 'Re: Topic',
          from: 'b@example.com',
          text: 'Second',
          messageId: '<m43@example.com>',
          inReplyTo: '<m42@example.com>',
          hasDateHeader: false,
          internalDate: '17-Jun-2024 09:00:00 +0000',
        ),
      };
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async =>
            _PreviewSyncImapClient(messages: messages),
        fetchPreviewSnippets: _snippetsFor(messages),
      );
      await r.accounts.addAccount(_account, 'pw');

      await r.emails.syncEmails('acc-1', 'INBOX');

      final threads = await r.emails.observeThreads('acc-1', 'INBOX').first;
      final thread = threads.single;
      expect(thread.messageCount, 2);
      expect(thread.latestEmailId, await emailIdAt(r.db, 'INBOX', 43));
      expect(thread.latestDate.toUtc(), DateTime.utc(2024, 6, 17, 9));
    });

    test('syncEmails stores the Reply-To and Bcc envelope addresses', () async {
      final messages = {
        42: _PreviewTestMessage(
          subject: 'With Reply-To',
          from: 'sender@example.com',
          text: 'Hi',
          messageId: '<m42@example.com>',
          replyTo: 'support@example.com',
          bcc: 'boss@example.com',
        ),
        43: _PreviewTestMessage(
          subject: 'Without Reply-To',
          from: 'sender@example.com',
          text: 'Hi',
          messageId: '<m43@example.com>',
        ),
      };
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async =>
            _PreviewSyncImapClient(messages: messages),
        fetchPreviewSnippets: _snippetsFor(messages),
      );
      await r.accounts.addAccount(_account, 'pw');

      await r.emails.syncEmails('acc-1', 'INBOX');

      final withReplyTo =
          await r.emails.getEmail(await emailIdAt(r.db, 'INBOX', 42));
      expect(
        withReplyTo!.replyTo.map((a) => a.email),
        ['support@example.com'],
      );
      expect(withReplyTo.bcc.map((a) => a.email), ['boss@example.com']);
      // RFC822.SIZE (the fake answers the raw message length).
      expect(withReplyTo.size, messages[42]!._rawMime().length);
      final withoutReplyTo =
          await r.emails.getEmail(await emailIdAt(r.db, 'INBOX', 43));
      expect(withoutReplyTo!.replyTo, isEmpty);
      expect(withoutReplyTo.bcc, isEmpty);
    });

    test('flag reconcile backfills the size of rows cached without one',
        () async {
      final messages = {
        42: _PreviewTestMessage(
          subject: 'Old mail',
          from: 'sender@example.com',
          text: 'Hi',
          messageId: '<m42@example.com>',
        ),
      };
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async =>
            _PreviewSyncImapClient(messages: messages),
        fetchPreviewSnippets: _snippetsFor(messages),
      );
      await r.accounts.addAccount(_account, 'pw');
      await r.emails.syncEmails('acc-1', 'INBOX');

      // As cached before schema v64, with the reconcile due again.
      await r.db.update(r.db.emails).write(
            const EmailsCompanion(sizeBytes: Value(null)),
          );
      await (r.db.delete(r.db.syncStates)
            ..where(
              (t) => t.resourceType.equals('IMAP:FlagReconcile:INBOX'),
            ))
          .go();
      expect(
        (await r.emails.getEmail(await emailIdAt(r.db, 'INBOX', 42)))!.size,
        isNull,
      );

      await r.emails.syncEmails('acc-1', 'INBOX');

      expect(
        (await r.emails.getEmail(await emailIdAt(r.db, 'INBOX', 42)))!.size,
        messages[42]!._rawMime().length,
      );
    });

    test('syncEmails derives preview from HTML when there is no text part',
        () async {
      final messages = {
        7: _PreviewTestMessage(
          subject: 'HTML',
          from: 'sender@example.com',
          html: '<p>Hello <b>world</b></p>',
          messageId: '<m7@example.com>',
        ),
      };
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async =>
            _PreviewSyncImapClient(messages: messages),
        fetchPreviewSnippets: _snippetsFor(messages),
      );
      await r.accounts.addAccount(_account, 'pw');

      await r.emails.syncEmails('acc-1', 'INBOX');

      final emailRow = await (r.db.select(r.db.emails)
            ..where((t) => t.srvUid.equals(7)))
          .getSingle();
      expect(emailRow.preview, 'Hello world');
    });

    test('getEmailBody backfills a null preview and refreshes the thread',
        () async {
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async =>
            _PreviewBodyImapClient(),
      );
      await r.accounts.addAccount(_account, 'pw');

      // Seed a message that predates the preview-on-sync change: the row
      // exists but its preview column is still NULL and there's no thread
      // row yet (or one with a null preview).
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:INBOX:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              receivedAt: DateTime(2024),
              threadId: const Value('t1'),
              srvMailboxPath: const Value('INBOX'),
              srvUid: const Value(1),
            ),
          );
      await r.db.into(r.db.threads).insert(
            ThreadsCompanion.insert(
              id: 't1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              latestDate: DateTime(2024),
              latestEmailId: 'acc-1:INBOX:1',
            ),
          );

      await r.emails.getEmailBody('acc-1:INBOX:1');

      final emailRow = await (r.db.select(r.db.emails)
            ..where((t) => t.id.equals('acc-1:INBOX:1')))
          .getSingle();
      expect(emailRow.preview, 'Backfilled preview body.');

      final threadRow = await (r.db.select(r.db.threads)
            ..where((t) => t.id.equals('t1')))
          .getSingle();
      expect(threadRow.preview, 'Backfilled preview body.');
    });

    test('getEmailBody leaves a non-null preview untouched', () async {
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async =>
            _PreviewBodyImapClient(),
      );
      await r.accounts.addAccount(_account, 'pw');

      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:INBOX:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              receivedAt: DateTime(2024),
              preview: const Value('Existing preview'),
              srvMailboxPath: const Value('INBOX'),
              srvUid: const Value(1),
            ),
          );

      await r.emails.getEmailBody('acc-1:INBOX:1');

      final emailRow = await (r.db.select(r.db.emails)
            ..where((t) => t.id.equals('acc-1:INBOX:1')))
          .getSingle();
      expect(emailRow.preview, 'Existing preview');
    });

    test('getEmailBody backfills a null List-Unsubscribe header (#698)',
        () async {
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async =>
            _UnsubscribeBodyImapClient(),
      );
      await r.accounts.addAccount(_account, 'pw');

      // A row synced before we captured the header (or where sync missed it):
      // list_unsubscribe_header is NULL even though the mail carries the header.
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:INBOX:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              receivedAt: DateTime(2024),
              srvMailboxPath: const Value('INBOX'),
              srvUid: const Value(1),
            ),
          );

      await r.emails.getEmailBody('acc-1:INBOX:1');

      final emailRow = await (r.db.select(r.db.emails)
            ..where((t) => t.id.equals('acc-1:INBOX:1')))
          .getSingle();
      expect(
        emailRow.listUnsubscribeHeader,
        '<https://example.com/u>, <mailto:unsub@example.com>',
      );
    });

    test('getEmailBody leaves an existing List-Unsubscribe header untouched',
        () async {
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async =>
            _UnsubscribeBodyImapClient(),
      );
      await r.accounts.addAccount(_account, 'pw');

      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:INBOX:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              receivedAt: DateTime(2024),
              listUnsubscribeHeader:
                  const Value('<mailto:existing@example.com>'),
              srvMailboxPath: const Value('INBOX'),
              srvUid: const Value(1),
            ),
          );

      await r.emails.getEmailBody('acc-1:INBOX:1');

      final emailRow = await (r.db.select(r.db.emails)
            ..where((t) => t.id.equals('acc-1:INBOX:1')))
          .getSingle();
      expect(emailRow.listUnsubscribeHeader, '<mailto:existing@example.com>');
    });

    test('getEmailBody backfills an empty Reply-To and Bcc', () async {
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async =>
            _ReplyToBodyImapClient(),
      );
      await r.accounts.addAccount(_account, 'pw');

      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:INBOX:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              receivedAt: DateTime(2024),
              srvMailboxPath: const Value('INBOX'),
              srvUid: const Value(1),
            ),
          );

      await r.emails.getEmailBody('acc-1:INBOX:1');

      final email = await r.emails.getEmail('acc-1:INBOX:1');
      expect(email!.replyTo.map((a) => a.email), ['support@example.com']);
      expect(email.replyTo.single.name, 'Support');
      expect(email.bcc.map((a) => a.email), ['boss@example.com']);
      expect(email.bcc.single.name, 'Boss');
    });

    test('getEmailBody leaves an existing Reply-To and Bcc untouched',
        () async {
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async =>
            _ReplyToBodyImapClient(),
      );
      await r.accounts.addAccount(_account, 'pw');

      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:INBOX:1',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 1,
              receivedAt: DateTime(2024),
              replyToJson: const Value(
                '[{"name":null,"email":"existing@example.com"}]',
              ),
              bccJson: const Value(
                '[{"name":null,"email":"kept@example.com"}]',
              ),
              srvMailboxPath: const Value('INBOX'),
              srvUid: const Value(1),
            ),
          );

      await r.emails.getEmailBody('acc-1:INBOX:1');

      final email = await r.emails.getEmail('acc-1:INBOX:1');
      expect(email!.replyTo.map((a) => a.email), ['existing@example.com']);
      expect(email.bcc.map((a) => a.email), ['kept@example.com']);
    });

    test('a cached body backfills an empty Bcc from its headers', () async {
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async =>
            throw StateError('a cache hit must not connect'),
      );
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:Sent:1',
              accountId: 'acc-1',
              mailboxPath: 'Sent',
              uid: 1,
              receivedAt: DateTime(2024),
              srvMailboxPath: const Value('Sent'),
              srvUid: const Value(1),
            ),
          );
      await r.db.into(r.db.emailBodies).insert(
            EmailBodiesCompanion.insert(
              emailId: 'acc-1:Sent:1',
              textBody: const Value('Hi'),
              headersJson: Value(
                jsonEncode([
                  {'name': 'From', 'value': 'me@example.com'},
                  {'name': 'Bcc', 'value': '=?UTF-8?Q?B=C3=B6ss?= <b@x.com>'},
                ]),
              ),
              mimeTreeJson: const Value('{}'),
              cachedAt: Value(DateTime.now()),
            ),
          );

      await r.emails.getEmailBody('acc-1:Sent:1');

      final email = await r.emails.getEmail('acc-1:Sent:1');
      expect(email!.bcc.single.email, 'b@x.com');
      expect(email.bcc.single.name, 'Böss');
      expect(email.replyTo, isEmpty);
    });

    test('restoreEmails keeps Bcc and Reply-To', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');
      final email = Email(
        id: 'acc-1:Sent:1',
        accountId: 'acc-1',
        mailboxPath: 'Sent',
        uid: 1,
        receivedAt: DateTime(2024),
        from: const [EmailAddress(email: 'me@example.com')],
        to: const [],
        cc: const [],
        replyTo: const [EmailAddress(email: 'help@example.com')],
        bcc: const [EmailAddress(name: 'Boss', email: 'boss@example.com')],
        isSeen: true,
        isFlagged: false,
        hasAttachment: false,
      );

      await r.emails.restoreEmails([email]);

      final restored = await r.emails.getEmail('acc-1:Sent:1');
      expect(restored!.bcc.single.email, 'boss@example.com');
      expect(restored.bcc.single.name, 'Boss');
      expect(restored.replyTo.single.email, 'help@example.com');
    });

    test(
        'restoreEmails restores the server id; a mail sync stored again '
        'meanwhile is not restored twice', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_jmapAccount, 'pw');
      Email snapshot(String id, String jmapId) => Email(
            id: id,
            srvJmapId: jmapId,
            accountId: 'jmap-1',
            mailboxPath: 'mbx1',
            uid: 0,
            receivedAt: DateTime(2024),
            from: const [],
            to: const [],
            cc: const [],
            isSeen: false,
            isFlagged: false,
            hasAttachment: false,
          );
      await r.emails.restoreEmails([snapshot('jmap-1:~1', 'e1')]);
      expect((await r.emails.getEmail('jmap-1:~1'))!.srvJmapId, 'e1');

      // Another row holds that server id by now: none is recorded.
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'jmap-1:copy',
              accountId: 'jmap-1',
              mailboxPath: 'mbx1',
              uid: 0,
              receivedAt: DateTime(2024),
              srvJmapId: const Value('e2'),
            ),
          );
      await r.emails.restoreEmails([snapshot('jmap-1:~2', 'e2')]);
      expect(await r.emails.getEmail('jmap-1:~2'), isNull);
      expect(await r.emails.getEmail('jmap-1:copy'), isNotNull);
    });
  });

  group('getEmailBody identity guard (#616)', () {
    // The mis-bound row from the bug report: an optimistic snooze→unsnooze left
    // the row keyed to `Snoozed:6` but with mailbox_path = INBOX and uid 6,
    // where INBOX uid 6 is now an unrelated message.
    const rowMessageId = 'a6bc5f7fd7e64e8286f6d954fa8ab274@htw-dresden.de';
    const packageMessageId = '8GAfUG56TeqX2z8-knx7qw@geopod-ismtpd-12';

    test('does not cache a body whose Message-ID contradicts the row',
        () async {
      final client = _MismatchedBodyImapClient(
        correctMessageId: rowMessageId,
        wrongMessageId: packageMessageId,
        // The real message can't be located by Message-ID search, so no
        // re-key happens and the wrong body must simply not be cached.
        correctUid: 999,
      );
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async => client,
      );
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:Snoozed:6',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 6,
              receivedAt: DateTime(2024),
              messageId: const Value(rowMessageId),
              preview: const Value('Automatic reply preview'),
              srvMailboxPath: const Value('INBOX'),
              srvUid: const Value(6),
            ),
          );

      final body = await r.emails.getEmailBody('acc-1:Snoozed:6');

      // The package body was never surfaced or cached.
      expect(body.textBody, anyOf(isNull, isEmpty));
      // The blank body carries a load-failure reason so the detail screen can
      // tell the user instead of showing a silently empty message (#837).
      expect(body.loadError, isNotNull);
      final cachedBody = await (r.db.select(r.db.emailBodies)
            ..where((t) => t.emailId.equals('acc-1:Snoozed:6')))
          .getSingleOrNull();
      expect(cachedBody, isNull);

      // The row is left in place with its original headers and preview.
      final row = await (r.db.select(r.db.emails)
            ..where((t) => t.id.equals('acc-1:Snoozed:6')))
          .getSingle();
      expect(row.preview, 'Automatic reply preview');
      expect(row.messageId, rowMessageId);
    });

    test('serves stale cache with a loadError when the UID is unresolvable',
        () async {
      final client = _MismatchedBodyImapClient(
        correctMessageId: rowMessageId,
        wrongMessageId: packageMessageId,
        // The real message can't be located, so the cached copy is served.
        correctUid: 999,
      );
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async => client,
      );
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:Snoozed:6',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 6,
              receivedAt: DateTime(2024),
              messageId: const Value(rowMessageId),
              srvMailboxPath: const Value('INBOX'),
              srvUid: const Value(6),
            ),
          );
      await r.db.into(r.db.emailBodies).insert(
            EmailBodiesCompanion.insert(
              emailId: 'acc-1:Snoozed:6',
              textBody: const Value('previously cached body'),
            ),
          );

      final body = await r.emails.getEmailBody('acc-1:Snoozed:6');

      // The (possibly stale) cached body is served, still flagged so the UI can
      // warn the user it may be out of date (#837).
      expect(body.textBody, 'previously cached body');
      expect(body.loadError, isNotNull);
    });

    test(
        'records the found UID on the row and caches the correct body for '
        'it', () async {
      final client = _MismatchedBodyImapClient(
        correctMessageId: rowMessageId,
        wrongMessageId: packageMessageId,
        // The real message lives at INBOX uid 42; Message-ID search finds it.
        correctUid: 42,
        searchResults: {
          'HEADER Message-ID "$rowMessageId"': const [42],
        },
      );
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async => client,
      );
      await r.accounts.addAccount(_account, 'pw');
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: 'acc-1:Snoozed:6',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              uid: 6,
              receivedAt: DateTime(2024),
              messageId: const Value(rowMessageId),
              preview: const Value('Automatic reply preview'),
              srvMailboxPath: const Value('INBOX'),
              srvUid: const Value(6),
            ),
          );
      await r.db.into(r.db.threads).insert(
            ThreadsCompanion.insert(
              id: 'tid-616',
              accountId: 'acc-1',
              mailboxPath: 'INBOX',
              latestDate: DateTime(2024),
              latestEmailId: 'acc-1:Snoozed:6',
              latestUid: const Value(6),
              emailIdsJson: const Value('["acc-1:Snoozed:6"]'),
            ),
          );

      final body = await r.emails.getEmailBody('acc-1:Snoozed:6');

      // The row keeps its id; the thread's same-second tiebreaker follows
      // the UID.
      final thread = await r.db.select(r.db.threads).getSingle();
      expect(thread.latestEmailId, 'acc-1:Snoozed:6');
      expect(thread.latestUid, 42);

      // The correct body is returned and cached for the row — a healed
      // mismatch is not a load failure, so no loadError is set (#837).
      expect(body.textBody, 'Rentenversicherung body');
      expect(body.loadError, isNull);
      final row = await r.db.select(r.db.emails).getSingle();
      expect(row.id, 'acc-1:Snoozed:6');
      expect(row.uid, 42);
      expect((row.srvMailboxPath, row.srvUid), ('INBOX', 42));
      expect(row.messageId, rowMessageId);

      final cachedBody = await (r.db.select(r.db.emailBodies)
            ..where((t) => t.emailId.equals('acc-1:Snoozed:6')))
          .getSingle();
      expect(cachedBody.textBody, 'Rentenversicherung body');
    });

    // Behind a queued move the row shows the destination, but the server
    // still has the mail in the source: that is where it is asked for.
    Future<_Repos> rigQueuedMove(
      _MismatchedBodyImapClient client,
      int uid,
    ) async {
      final r = _makeRepos(
        imapConnect: (Account _, String __, String ___) async => client,
      );
      await r.accounts.addAccount(_account, 'pw');
      final id = 'acc-1:INBOX:$uid';
      await r.db.into(r.db.emails).insert(
            EmailsCompanion.insert(
              id: id,
              accountId: 'acc-1',
              mailboxPath: 'Archive',
              uid: uid,
              receivedAt: DateTime(2024),
              messageId: const Value(rowMessageId),
              srvMailboxPath: const Value('INBOX'),
              srvUid: Value(uid),
            ),
          );
      await r.db.into(r.db.pendingChanges).insert(
            PendingChangesCompanion.insert(
              accountId: 'acc-1',
              resourceType: 'Email',
              resourceId: id,
              changeType: 'move',
              payload: jsonEncode({
                'uid': uid,
                'mailboxPath': 'INBOX',
                'dest': 'Archive',
                'messageId': rowMessageId,
              }),
              createdAt: DateTime.now(),
            ),
          );
      // As queueing does: the move folds into the row.
      await EmailStateWriter(r.db).refold(id);
      return r;
    }

    test('a mail with a queued move is fetched where the server has it',
        () async {
      final client = _MismatchedBodyImapClient(
        correctMessageId: rowMessageId,
        wrongMessageId: packageMessageId,
        correctUid: 42,
      );
      final r = await rigQueuedMove(client, 42);

      final body = await r.emails.getEmailBody('acc-1:INBOX:42');

      expect(body.textBody, 'Rentenversicherung body');
      expect(client.selects, everyElement('INBOX'));
      expect(client.fetchedUids, [42]);

      client.selects.clear();
      final raw = await r.emails.fetchRawRfc822('acc-1:INBOX:42');
      expect(raw, contains('Rentenversicherung body'));
      expect(client.selects, everyElement('INBOX'));
      expect(client.selects, isNotEmpty);
    });

    test('healing a queued-move row keeps it shown where the user put it',
        () async {
      final client = _MismatchedBodyImapClient(
        correctMessageId: rowMessageId,
        wrongMessageId: packageMessageId,
        correctUid: 42,
        searchResults: {
          'HEADER Message-ID "$rowMessageId"': const [42],
        },
      );
      final r = await rigQueuedMove(client, 6);

      final body = await r.emails.getEmailBody('acc-1:INBOX:6');

      expect(body.textBody, 'Rentenversicherung body');
      final row = await r.db.select(r.db.emails).getSingle();
      expect(row.id, 'acc-1:INBOX:6');
      expect(row.mailboxPath, 'Archive');
      expect((row.srvMailboxPath, row.srvUid), ('INBOX', 42));
      // The queued move now names the right UID.
      final move = await r.db.select(r.db.pendingChanges).getSingle();
      expect(move.resourceId, 'acc-1:INBOX:6');
      expect((jsonDecode(move.payload) as Map)['uid'], 42);
    });
  });

  group('diagnoseMailbox (#511)', () {
    Future<void> insertMailboxRow(
      AppDatabase db,
      String accountId,
      String path, {
      int total = 0,
      int unread = 0,
    }) =>
        db.into(db.mailboxes).insert(
              MailboxesCompanion.insert(
                id: '$accountId:$path',
                accountId: accountId,
                path: path,
                name: path,
                totalCount: Value(total),
                unreadCount: Value(unread),
              ),
            );

    Future<void> insertEmailRow(
      AppDatabase db,
      String accountId,
      String path,
      int uid,
    ) =>
        db.into(db.emails).insert(
              EmailsCompanion.insert(
                id: '$accountId:$uid',
                accountId: accountId,
                mailboxPath: path,
                uid: uid,
                receivedAt: DateTime(2024),
              ),
            );

    test('surfaces a stale zero IMAP folder count', () async {
      final client = _DiagnosticsImapClient(
        exists: 3,
        allUids: [1, 2, 3],
        unseenUids: [1],
      );
      final r = _makeRepos(imapConnect: (_, __, ___) async => client);
      await r.accounts.addAccount(_account, 'pw');
      // Cached count is 0 even though the folder holds three messages (#511).
      await insertMailboxRow(r.db, 'acc-1', 'INBOX');
      for (final uid in [1, 2, 3]) {
        await insertEmailRow(r.db, 'acc-1', 'INBOX', uid);
      }

      final d = await r.emails.diagnoseMailbox('acc-1', 'INBOX');

      expect(d.protocol, 'IMAP');
      expect(d.cachedTotal, 0);
      expect(d.localEmailRows, 3);
      expect(d.serverTotal, 3);
      expect(d.serverUnread, 1);
      expect(d.serverMessageCount, 3);
      expect(d.missingLocally, isEmpty);
      expect(d.missingOnServer, isEmpty);
      expect(d.error, isNull);
      expect(d.reachedServer, isTrue);
      expect(d.conclusions.first, contains('shows 0'));
    });

    test('detects IMAP messages missing locally and on the server', () async {
      final client = _DiagnosticsImapClient(
        exists: 2,
        allUids: [1, 2],
        unseenUids: [],
      );
      final r = _makeRepos(imapConnect: (_, __, ___) async => client);
      await r.accounts.addAccount(_account, 'pw');
      // Local cache holds uid 1 (also on the server) and a ghost uid 9.
      await insertEmailRow(r.db, 'acc-1', 'INBOX', 1);
      await insertEmailRow(r.db, 'acc-1', 'INBOX', 9);

      final d = await r.emails.diagnoseMailbox('acc-1', 'INBOX');

      expect(d.serverMessageCount, 2);
      expect(d.missingLocally, ['2']);
      expect(d.missingOnServer, ['acc-1:9']);
    });

    test(
        'counts orphaned thread rows and no longer reports "no '
        'discrepancies" (#523)', () async {
      // Cached/server/local all agree at 1 message, but the folder carries
      // extra thread rows backed by no email — the reported symptom.
      final client = _DiagnosticsImapClient(
        exists: 1,
        allUids: [1],
        unseenUids: [],
      );
      final r = _makeRepos(imapConnect: (_, __, ___) async => client);
      await r.accounts.addAccount(_account, 'pw');
      await insertMailboxRow(r.db, 'acc-1', 'Done', total: 1);
      await insertEmailRow(r.db, 'acc-1', 'Done', 1);
      for (var i = 0; i < 17; i++) {
        await r.db.into(r.db.threads).insert(
              ThreadsCompanion.insert(
                id: 'orphan-$i',
                accountId: 'acc-1',
                mailboxPath: 'Done',
                latestDate: DateTime(2024),
                latestEmailId: 'orphan-$i-latest',
              ),
            );
      }

      final d = await r.emails.diagnoseMailbox('acc-1', 'Done');

      expect(d.localEmailRows, 1);
      expect(d.localThreadRows, 17);
      expect(d.orphanThreadRows, 17);
      // The misleading "No discrepancies found" fallback must not fire.
      expect(
        d.conclusions.any((c) => c.contains('No discrepancies')),
        isFalse,
      );
      expect(d.conclusions.any((c) => c.contains('phantom')), isTrue);
    });

    test('surfaces a stale zero JMAP folder count', () async {
      final r = _makeRepos(httpClient: _mockJmapDiagnostics());
      await r.accounts.addAccount(_jmapAccount, 'pw');
      await insertMailboxRow(r.db, 'jmap-1', 'a');

      final d = await r.emails.diagnoseMailbox('jmap-1', 'a');

      expect(d.protocol, 'JMAP');
      expect(d.cachedTotal, 0);
      expect(d.serverTotal, 5);
      expect(d.serverUnread, 2);
      expect(d.serverMessageCount, 5);
      expect(d.missingLocally, hasLength(5));
      expect(d.missingOnServer, isEmpty);
      expect(d.reachedServer, isTrue);
      expect(d.conclusions.first, contains('shows 0'));
    });

    test('reports the error when the server cannot be reached', () async {
      // Default _makeRepos uses an IMAP connect that always throws.
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');
      await insertMailboxRow(r.db, 'acc-1', 'INBOX');
      await insertEmailRow(r.db, 'acc-1', 'INBOX', 1);
      await insertEmailRow(r.db, 'acc-1', 'INBOX', 2);

      final d = await r.emails.diagnoseMailbox('acc-1', 'INBOX');

      expect(d.error, isNotNull);
      expect(d.serverMessageCount, isNull);
      expect(d.reachedServer, isFalse);
      expect(d.localEmailRows, 2);
      expect(d.conclusions.first, contains('Could not reach the server'));
    });
  });

  // Bulk mail, mailing lists and scripted mail often arrive within one
  // second, so their INTERNALDATE (and often their Date header) are equal.
  // Lists must then still be newest arrival first, not in whatever order
  // SQLite returns rows with equal sort keys.
  group('same-second mail ordering', () {
    const sameSecond = '15-Oct-2026 12:22:10 +0000';

    Map<int, _PreviewTestMessage> bulk(int count, {bool oneThread = false}) => {
          for (var uid = 1; uid <= count; uid++)
            uid: _PreviewTestMessage(
              subject: oneThread ? 'Re: Bulk' : 'Bulk $uid',
              from: 'list@example.com',
              messageId: '<bulk-$uid@example.com>',
              inReplyTo: oneThread && uid > 1 ? '<bulk-1@example.com>' : null,
              text: 'Body $uid',
              internalDate: sameSecond,
            ),
        };

    test('mail and thread lists show the newest arrival first', () async {
      final r = _makeRepos(
        imapConnect: (_, __, ___) async =>
            _PreviewSyncImapClient(messages: bulk(5)),
      );
      await r.accounts.addAccount(_account, 'pw');
      await seedInboxMailbox(r.db, 'acc-1');

      await r.emails.syncEmails('acc-1', 'INBOX');

      final uidOf = {
        for (final e in await r.db.select(r.db.emails).get()) e.id: e.uid,
      };
      const newestFirst = [5, 4, 3, 2, 1];
      final emails = await r.emails.observeEmails('acc-1', 'INBOX').first;
      expect(emails.map((e) => e.uid), newestFirst);
      final threads = await r.emails.observeThreads('acc-1', 'INBOX').first;
      expect(threads.map((t) => uidOf[t.latestEmailId]), newestFirst);
      final inbox = await r.emails.observeAllInboxThreads().first;
      expect(inbox.map((t) => uidOf[t.latestEmailId]), newestFirst);
    });

    test(
        'a conversation is oldest arrival first and its row shows the newest '
        'message', () async {
      // The fetch answers newest first, so the rows are stored in reverse
      // arrival order: the order must not depend on that.
      final messages = bulk(3, oneThread: true);
      final r = _makeRepos(
        imapConnect: (_, __, ___) async =>
            _ReversedFetchImapClient(messages: messages),
        fetchPreviewSnippets: _snippetsFor(messages),
      );
      await r.accounts.addAccount(_account, 'pw');

      await r.emails.syncEmails('acc-1', 'INBOX');

      final thread =
          (await r.emails.observeThreads('acc-1', 'INBOX').first).single;
      expect(thread.messageCount, 3);
      expect(thread.latestEmailId, await emailIdAt(r.db, 'INBOX', 3));
      expect(thread.preview, contains('Body 3'));
      const oldestFirst = [1, 2, 3];
      final inThread = await r.emails
          .observeEmailsInThread('acc-1', 'INBOX', thread.threadId)
          .first;
      expect(inThread.map((e) => e.uid), oldestFirst);
      final across = await r.emails
          .observeThreadAcrossFolders('acc-1', thread.threadId)
          .first;
      expect(across.map((e) => e.uid), oldestFirst);
    });

    test('search results show the newest arrival first', () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');
      final at = DateTime.utc(2026, 10, 15, 12, 22, 10);
      for (var uid = 1; uid <= 4; uid++) {
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: 'acc-1:INBOX:$uid',
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: uid,
                subject: Value('Bulk $uid'),
                receivedAt: at,
                fromJson: const Value(
                  '[{"name":null,"email":"list@example.com"}]',
                ),
              ),
            );
      }
      const newestFirst = [
        'acc-1:INBOX:4',
        'acc-1:INBOX:3',
        'acc-1:INBOX:2',
        'acc-1:INBOX:1',
      ];

      List<String> ids(List<Email> emails) => [for (final e in emails) e.id];
      for (final results in [
        await r.emails.searchEmails('acc-1', 'INBOX', 'Bulk'),
        await r.emails.searchEmailsGlobal('acc-1', 'Bulk'),
        await r.emails.searchEmailsGlobal(null, 'Bulk'),
      ]) {
        expect(ids(results), newestFirst);
      }
      expect(
        ids(await r.emails.getEmailsByAddress('acc-1', 'list@example.com')),
        newestFirst,
      );
    });

    test('search is paged by limit instead of stopping at 50 matches',
        () async {
      final r = _makeRepos();
      await r.accounts.addAccount(_account, 'pw');
      final base = DateTime.utc(2026, 10);
      // 120 matches: even uids hit via the subject, odd uids only via the
      // cached body, so a page mixes both FTS sources. Uids divisible by 4
      // hit via both (deduplicated before the page is cut), and a few old
      // flagged mails from either source must lead every page.
      const flagged = {3, 10, 57};
      for (var uid = 0; uid < 120; uid++) {
        final id = 'acc-1:INBOX:$uid';
        await r.db.into(r.db.emails).insert(
              EmailsCompanion.insert(
                id: id,
                accountId: 'acc-1',
                mailboxPath: 'INBOX',
                uid: uid,
                subject: Value(uid.isEven ? 'Bulk $uid' : 'Mail $uid'),
                receivedAt: base.add(Duration(minutes: uid)),
                isFlagged: Value(flagged.contains(uid)),
                fromJson: const Value(
                  '[{"name":null,"email":"list@example.com"}]',
                ),
              ),
            );
        if (uid.isOdd || uid % 4 == 0) {
          await r.db.into(r.db.emailBodies).insert(
                EmailBodiesCompanion.insert(
                  emailId: id,
                  textBody: const Value('bulk body'),
                ),
              );
        }
      }
      // Flagged first (newest first among them), then the rest newest first.
      final listOrder = [
        for (final uid in [57, 10, 3]) 'acc-1:INBOX:$uid',
        for (var uid = 119; uid >= 0; uid--)
          if (!flagged.contains(uid)) 'acc-1:INBOX:$uid',
      ];
      List<String> newest(int n) => listOrder.take(n).toList();
      List<String> ids(List<Email> emails) => [for (final e in emails) e.id];

      final folderPage =
          await r.emails.searchEmails('acc-1', 'INBOX', 'bulk', limit: 50);
      expect(ids(folderPage), newest(50));
      final folderTwoPages =
          await r.emails.searchEmails('acc-1', 'INBOX', 'bulk');
      expect(ids(folderTwoPages), newest(100));
      final folderAll =
          await r.emails.searchEmails('acc-1', 'INBOX', 'bulk', limit: 150);
      expect(ids(folderAll), newest(120));

      expect(
        ids(await r.emails.searchEmailsGlobal('acc-1', 'bulk')),
        newest(100),
      );
      expect(
        ids(await r.emails.searchEmailsGlobal(null, 'bulk', limit: 150)),
        newest(120),
      );

      final filter = FilterGroup(
        operator: FilterOperator.and_,
        children: [
          FilterLeaf(
            field: FilterField.from_,
            comparison: FilterComparison.contains,
            value: 'list@',
          ),
        ],
      );
      expect(
        ids(await r.emails.searchEmailsStructured(null, filter, limit: 110)),
        newest(110),
      );

      expect(
        ids(
          await r.emails
              .getEmailsByAddress('acc-1', 'list@example.com', limit: 70),
        ),
        newest(70),
      );
      expect(
        await r.emails.getEmailsByAddress('acc-1', 'list@example.com'),
        hasLength(120),
      );

      // The merged all-folders search (FTS + address hits, the same mails
      // twice over) pages with the same stable prefix.
      for (final limit in [50, 100, 150]) {
        expect(
          ids(
            await searchEmailsGlobalMerged(
              r.emails,
              'acc-1',
              'list@example.com',
              limit: limit,
            ),
          ),
          newest(limit),
        );
      }
    });

    test('mail and thread lists are sorted by an index, not a temp sort',
        () async {
      final r = _makeRepos();
      const scope = [Variable<String>('acc-1'), Variable<String>('INBOX')];
      Future<String> plan(String sql) async {
        final rows = await r.db
            .customSelect('EXPLAIN QUERY PLAN $sql', variables: scope)
            .get();
        return [for (final row in rows) row.read<String>('detail')].join('\n');
      }

      final emailsPlan = await plan(
        'SELECT * FROM emails WHERE account_id = ? AND mailbox_path = ? '
        'ORDER BY received_at DESC, uid DESC, id DESC LIMIT 50',
      );
      expect(emailsPlan, contains('emails_list_order'));
      expect(emailsPlan, isNot(contains('TEMP B-TREE')));

      final threadsPlan = await plan(
        'SELECT * FROM threads WHERE account_id = ? AND mailbox_path = ? '
        'ORDER BY is_flagged DESC, latest_date DESC, latest_uid DESC, '
        'id DESC LIMIT 50',
      );
      expect(threadsPlan, contains('threads_list_order'));
      expect(threadsPlan, isNot(contains('TEMP B-TREE')));
    });
  });
}

// ── Fakes for folder diagnostics tests (#511) ────────────────────────────────

/// IMAP fake that reports an EXISTS count and answers `UID SEARCH ALL/UNSEEN`
/// from fixed uid lists, so [EmailRepositoryImpl.diagnoseMailbox] sees the
/// same figures a real server would return for a SELECTed mailbox.
class _DiagnosticsImapClient extends FakeImapClient {
  _DiagnosticsImapClient({
    required this.exists,
    required this.allUids,
    required this.unseenUids,
  });

  final int exists;
  final List<int> allUids;
  final List<int> unseenUids;

  @override
  Future<imap.Mailbox> selectMailboxByPath(
    String path, {
    bool enableCondStore = false,
    imap.QResyncParameters? qresync,
  }) async =>
      imap.Mailbox(
        encodedName: path,
        encodedPath: path,
        flags: [],
        pathSeparator: '/',
        messagesExists: exists,
      );

  @override
  Future<imap.SearchImapResult> uidSearchMessages({
    String searchCriteria = 'UNSEEN',
    List<imap.ReturnOption>? returnOptions,
    Duration? responseTimeout,
  }) async {
    final hits = searchCriteria == 'UNSEEN' ? unseenUids : allUids;
    return imap.SearchImapResult()
      ..matchingSequence = imap.MessageSequence.fromIds(hits, isUid: true);
  }
}

/// Mock JMAP transport returning a session, one `Mailbox/get` (total 5,
/// unread 2) and one `Email/query` (five ids) — a folder whose cached count
/// has drifted to zero while the server still holds messages.
http.Client _mockJmapDiagnostics() {
  var callIndex = 0;
  final apiResponses = <Map<String, dynamic>>[
    {
      'sessionState': 'sess1',
      'methodResponses': [
        [
          'Mailbox/get',
          {
            'accountId': 'acct1',
            'state': 'mbstate',
            'list': [
              {'id': 'a', 'totalEmails': 5, 'unreadEmails': 2},
            ],
          },
          '0',
        ],
      ],
    },
    {
      'sessionState': 'sess1',
      'methodResponses': [
        [
          'Email/query',
          {
            'accountId': 'acct1',
            'ids': ['e1', 'e2', 'e3', 'e4', 'e5'],
            'total': 5,
            'position': 0,
          },
          '0',
        ],
      ],
    },
  ];
  return MockClient((req) async {
    if (req.url.path.contains('well-known')) {
      return http.Response(
        jsonEncode({
          'apiUrl': 'https://jmap.example.com/api/',
          'accounts': {
            'acct1': {'name': 'alice@example.com', 'isPersonal': true},
          },
          'primaryAccounts': {
            'urn:ietf:params:jmap:core': 'acct1',
            'urn:ietf:params:jmap:mail': 'acct1',
          },
          'capabilities': {},
          'username': 'alice@example.com',
          'state': 'sess1',
        }),
        200,
      );
    }
    final resp = apiResponses[callIndex % apiResponses.length];
    callIndex++;
    return http.Response(jsonEncode(resp), 200);
  });
}

// ── Fakes for IMAP send hang protection tests ────────────────────────────────

class _HangingSmtpClient extends imap.SmtpClient {
  _HangingSmtpClient() : super('fake.host');

  bool quitCalled = false;

  @override
  Future<imap.SmtpResponse> sendMessage(
    imap.MimeMessage message, {
    bool use8BitEncoding = false,
    imap.MailAddress? from,
    List<imap.MailAddress>? recipients,
  }) =>
      Completer<imap.SmtpResponse>().future;

  @override
  Future<imap.SmtpResponse> quit() async {
    quitCalled = true;
    return imap.SmtpResponse(const []);
  }
}

class _NoOpSmtpClient extends imap.SmtpClient {
  _NoOpSmtpClient() : super('fake.host');

  @override
  Future<imap.SmtpResponse> sendMessage(
    imap.MimeMessage message, {
    bool use8BitEncoding = false,
    imap.MailAddress? from,
    List<imap.MailAddress>? recipients,
  }) async =>
      imap.SmtpResponse(const ['250 OK']);

  @override
  Future<imap.SmtpResponse> quit() async => imap.SmtpResponse(const []);
}

/// Records what an SMTP send transmits: the envelope recipients and the
/// message text as enough_mail would put it on the wire.
class _CapturingSmtpClient extends _NoOpSmtpClient {
  List<String>? recipients;
  String? sentMime;

  @override
  Future<imap.SmtpResponse> sendMessage(
    imap.MimeMessage message, {
    bool use8BitEncoding = false,
    imap.MailAddress? from,
    List<imap.MailAddress>? recipients,
  }) async {
    this.recipients =
        (recipients ?? message.recipients).map((a) => a.email).toList();
    // Same stripping as enough_mail's SmtpSendMailCommand.
    sentMime = message
        .renderMessage()
        .replaceAll(RegExp('^Bcc:.*\r\n', multiLine: true), '');
    return imap.SmtpResponse(const ['250 OK']);
  }
}

class _AppendCapturingImapClient extends FakeImapClient {
  _AppendCapturingImapClient({this.appendUid});

  /// UID this fake reports back in an `APPENDUID` response code (RFC 4315
  /// UIDPLUS). Null mimics a server that doesn't advertise UIDPLUS, so the
  /// caller never learns where the copy landed.
  final int? appendUid;

  Duration? lastAppendTimeout;
  String? appendedToPath;
  String? appendedMime;
  final List<String> createdMailboxes = [];

  @override
  Future<imap.Mailbox> createMailbox(String path) async {
    createdMailboxes.add(path);
    return _fakeMailbox(path);
  }

  @override
  Future<imap.GenericImapResult> appendMessage(
    imap.MimeMessage message, {
    List<String>? flags,
    imap.Mailbox? targetMailbox,
    String? targetMailboxPath,
    Duration? responseTimeout,
  }) async {
    lastAppendTimeout = responseTimeout;
    appendedToPath = targetMailboxPath;
    appendedMime = message.renderMessage();
    final result = imap.GenericImapResult();
    if (appendUid != null) result.responseCode = 'APPENDUID 1 $appendUid';
    return result;
  }
}

class _HangingCreateMailboxImapClient extends FakeImapClient {
  bool logoutCalled = false;

  @override
  Future<imap.Mailbox> createMailbox(String path) =>
      Completer<imap.Mailbox>().future;

  // Hung, but still connected: closeImapClient only sends LOGOUT on a live
  // connection.
  @override
  bool get isConnected => true;

  @override
  Future<dynamic> logout() async {
    logoutCalled = true;
  }
}

// ── Additional fake IMAP client for "folder deleted" tests ───────────────────

class _NonExistentSelectImapClient extends FakeImapClient {
  @override
  Future<imap.Mailbox> selectMailboxByPath(
    String path, {
    bool enableCondStore = false,
    imap.QResyncParameters? qresync,
  }) async {
    // Mimic enough_mail's `Mailbox does not exist` / `[NONEXISTENT]` failure.
    throw imap.ImapException(this, 'NO [NONEXISTENT] Mailbox does not exist');
  }
}

// ── Additional fake IMAP client for UID-validity tests ───────────────────────

class _FakeImapClientUidValidity extends FakeImapClient {
  _FakeImapClientUidValidity(this._uidValidity);
  final int _uidValidity;

  @override
  Future<imap.Mailbox> selectMailboxByPath(
    String path, {
    bool enableCondStore = false,
    imap.QResyncParameters? qresync,
  }) async =>
      imap.Mailbox(
        encodedName: path,
        encodedPath: path,
        flags: [],
        pathSeparator: '/',
        uidValidity: _uidValidity,
      );

  @override
  Future<imap.SearchImapResult> uidSearchMessages({
    String searchCriteria = 'ALL',
    List<imap.ReturnOption>? returnOptions,
    Duration? responseTimeout,
  }) async =>
      imap.SearchImapResult();
}

// ── Fake IMAP client returning a message whose top-level part is itself an
//    attachment (Content-Disposition: attachment, no multipart). This triggers
//    the empty-fetchId path that crashed in issue #182. ───────────────────────

class _AttachmentBodyImapClient extends FakeImapClient {
  static const String _kRawMime = 'MIME-Version: 1.0\r\n'
      'Content-Type: application/pdf; name="document.pdf"\r\n'
      'Content-Disposition: attachment; filename="document.pdf"\r\n'
      'Content-Transfer-Encoding: base64\r\n'
      '\r\n'
      'JVBERi0xLjAKJeLjz9MK\r\n';

  @override
  Future<imap.Mailbox> selectMailboxByPath(
    String path, {
    bool enableCondStore = false,
    imap.QResyncParameters? qresync,
  }) async =>
      imap.Mailbox(
        encodedName: path,
        encodedPath: path,
        flags: [],
        pathSeparator: '/',
      );

  @override
  Future<imap.FetchImapResult> uidFetchMessage(
    int messageUid,
    String fetchContentDefinition, {
    Duration? responseTimeout,
  }) async {
    final msg = imap.MimeMessage.parseFromText(_kRawMime)..uid = messageUid;
    return imap.FetchImapResult([msg], null);
  }
}

// ── SSE test helper ──────────────────────────────────────────────────────────

class _SseTestClient extends http.BaseClient {
  _SseTestClient({
    required this.eventSourceUrl,
    required this.sseStream,
    this.sseStatus = 200,
    this.sseBody = '',
  });

  final String? eventSourceUrl;
  final Stream<List<int>> sseStream;

  /// HTTP status to return for the SSE `GET` (200 = happy path).
  final int sseStatus;

  /// Body served alongside a non-200 [sseStatus] (e.g. the server's 400
  /// explanation). Ignored when [sseStatus] is 200.
  final String sseBody;

  /// The exact URI the repo requested for the SSE stream, captured so tests
  /// can assert the RFC 8620 §7.3 template was expanded before sending.
  Uri? capturedSseUri;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.contains('well-known')) {
      final session = jsonEncode({
        'apiUrl': 'https://jmap.example.com/api/',
        'accounts': {'acct1': {}},
        'primaryAccounts': {
          'urn:ietf:params:jmap:core': 'acct1',
          'urn:ietf:params:jmap:mail': 'acct1',
        },
        'capabilities': {
          'urn:ietf:params:jmap:core': {},
          'urn:ietf:params:jmap:mail': {},
        },
        'username': 'alice@example.com',
        'state': 'sess1',
        if (eventSourceUrl != null) 'eventSourceUrl': eventSourceUrl,
      });
      return http.StreamedResponse(Stream.value(utf8.encode(session)), 200);
    }
    if (request.headers['Accept'] == 'text/event-stream') {
      capturedSseUri = request.url;
      if (sseStatus != 200) {
        return http.StreamedResponse(
          Stream.value(utf8.encode(sseBody)),
          sseStatus,
        );
      }
      return http.StreamedResponse(sseStream, 200);
    }
    return http.StreamedResponse(Stream.value(utf8.encode('{}')), 200);
  }
}

// ── Fake IMAP clients for the preview-line tests (issue #228) ───────────────

/// Canned message data used to build synthetic IMAP fetch responses.
class _PreviewTestMessage {
  _PreviewTestMessage({
    required this.subject,
    required this.from,
    required this.messageId,
    this.text,
    this.html,
    this.replyTo,
    this.bcc,
    this.hasDateHeader = true,
    this.internalDate,
    this.inReplyTo,
  });

  /// The envelope's In-Reply-To, threading this message under that one.
  final String? inReplyTo;

  /// False builds a message whose envelope carries no Date.
  final bool hasDateHeader;

  /// The raw IMAP `INTERNALDATE` the fetch returns, e.g.
  /// `15-Oct-2026 12:22:10 +0000`; null when the server sent none.
  final String? internalDate;
  final String subject;
  final String from;
  final String messageId;
  final String? replyTo;
  final String? bcc;
  final String? text;
  final String? html;

  /// Body part 1 as `BODY[1]` returns it: the first part's content, with no
  /// headers of its own.
  Uint8List bodyBytes() => Uint8List.fromList(utf8.encode(text ?? html ?? ''));

  /// The BODYSTRUCTURE `enough_mail` parses onto the message during sync —
  /// where [previewFromSnippet] reads the snippet's content type from.
  imap.BodyPart _bodyStructure() {
    imap.BodyPart part(String contentType) =>
        imap.BodyPart()..contentType = imap.ContentTypeHeader(contentType);
    if (text != null && html != null) {
      return part('multipart/alternative')
        ..addPart(part('text/plain; charset=UTF-8'))
        ..addPart(part('text/html; charset=UTF-8'));
    }
    return part(
      text != null ? 'text/plain; charset=UTF-8' : 'text/html; charset=UTF-8',
    );
  }

  imap.MimeMessage build(int uid) {
    // Emit a bare-bones RFC 822 message so `decodeTextPlainPart()` and
    // `decodeTextHtmlPart()` return the strings we planted here. The IMAP
    // sync path reads `envelope`, `flags`, `size` etc. separately, so we
    // populate those on the parsed MimeMessage.
    final rawMime = _rawMime();
    final msg = imap.MimeMessage.parseFromText(rawMime)
      ..body = _bodyStructure()
      ..uid = uid
      ..size = rawMime.length
      ..flags = <String>[]
      ..internalDate = internalDate
      ..envelope = imap.Envelope(
        date: hasDateHeader ? DateTime.utc(2024, 6, 15, 12) : null,
        subject: subject,
        from: [imap.MailAddress(null, from)],
        to: const [imap.MailAddress(null, 'alice@example.com')],
        replyTo: replyTo == null ? null : [imap.MailAddress(null, replyTo!)],
        bcc: bcc == null ? null : [imap.MailAddress(null, bcc!)],
        messageId: messageId,
        inReplyTo: inReplyTo,
      );
    return msg;
  }

  String _rawMime() {
    if (text != null && html != null) {
      const boundary = '----=_Boundary_Preview';
      return [
        'MIME-Version: 1.0',
        'Content-Type: multipart/alternative; boundary="$boundary"',
        '',
        '--$boundary',
        'Content-Type: text/plain; charset=UTF-8',
        '',
        text,
        '--$boundary',
        'Content-Type: text/html; charset=UTF-8',
        '',
        html,
        '--$boundary--',
      ].join('\r\n');
    }
    if (text != null) {
      return [
        'MIME-Version: 1.0',
        'Content-Type: text/plain; charset=UTF-8',
        '',
        text,
      ].join('\r\n');
    }
    return [
      'MIME-Version: 1.0',
      'Content-Type: text/html; charset=UTF-8',
      '',
      html ?? '',
    ].join('\r\n');
  }
}

/// Minimal IMAP client that lets `_syncEmailsImap` run end-to-end: it
/// implements `selectMailboxByPath`, `uidSearchMessages` (used both for
/// discovering new UIDs and for deleted-message reconciliation) and
/// `uidFetchMessages`, returning the synthesized messages passed in.
class _PreviewSyncImapClient extends FakeImapClient {
  _PreviewSyncImapClient({required this.messages});

  final Map<int, _PreviewTestMessage> messages;

  @override
  Future<imap.Mailbox> selectMailboxByPath(
    String path, {
    bool enableCondStore = false,
    imap.QResyncParameters? qresync,
  }) async =>
      imap.Mailbox(
        encodedName: path,
        encodedPath: path,
        flags: [],
        pathSeparator: '/',
        uidValidity: 1,
      );

  @override
  Future<imap.SearchImapResult> uidSearchMessages({
    String searchCriteria = 'ALL',
    List<imap.ReturnOption>? returnOptions,
    Duration? responseTimeout,
  }) async {
    final uids = messages.keys.toList()..sort();
    return imap.SearchImapResult()
      ..matchingSequence = imap.MessageSequence.fromIds(uids, isUid: true);
  }

  @override
  Future<imap.FetchImapResult> uidFetchMessages(
    imap.MessageSequence sequence,
    String? fetchContentDefinition, {
    int? changedSinceModSequence,
    Duration? responseTimeout,
  }) async {
    // Like a real server, only answer INTERNALDATE when it was asked for.
    final wantsInternalDate =
        fetchContentDefinition?.contains('INTERNALDATE') ?? false;
    final wantsSize = fetchContentDefinition?.contains('RFC822.SIZE') ?? false;
    // The periodic flag reconcile fetches `1:*`, which toList() cannot spell.
    final uids =
        sequence.containsLast() ? messages.keys.toList() : sequence.toList();
    final built = <imap.MimeMessage>[
      for (final uid in uids)
        if (messages[uid] != null)
          messages[uid]!.build(uid)
            ..internalDate =
                wantsInternalDate ? messages[uid]!.internalDate : null
            // Nor RFC822.SIZE, so a size backfill must really ask for it.
            ..size = wantsSize ? messages[uid]!._rawMime().length : null,
    ];
    return imap.FetchImapResult(built, null);
  }
}

/// [_PreviewSyncImapClient] whose fetch answers newest first, so sync stores
/// the rows in reverse arrival order.
class _ReversedFetchImapClient extends _PreviewSyncImapClient {
  _ReversedFetchImapClient({required super.messages});

  @override
  Future<imap.FetchImapResult> uidFetchMessages(
    imap.MessageSequence sequence,
    String? fetchContentDefinition, {
    int? changedSinceModSequence,
    Duration? responseTimeout,
  }) async {
    final result = await super.uidFetchMessages(
      sequence,
      fetchContentDefinition,
      changedSinceModSequence: changedSinceModSequence,
      responseTimeout: responseTimeout,
    );
    return imap.FetchImapResult(result.messages.reversed.toList(), null);
  }
}

/// [_PreviewSyncImapClient] whose `UID n:*` search answers like a real
/// server (only UIDs ≥ n, or the newest one when there are none), and which
/// can hide [late] from that search while `SEARCH ALL` already lists it: mail
/// that arrives between the two searches of one sync.
class _LateArrivalImapClient extends _PreviewSyncImapClient {
  _LateArrivalImapClient({required super.messages});

  int? late;

  @override
  Future<imap.SearchImapResult> uidSearchMessages({
    String searchCriteria = 'ALL',
    List<imap.ReturnOption>? returnOptions,
    Duration? responseTimeout,
  }) async {
    var uids = messages.keys.toList()..sort();
    final range = RegExp(r'^UID (\d+):\*$').firstMatch(searchCriteria);
    if (range != null) {
      final from = int.parse(range.group(1)!);
      final visible = uids.where((u) => u != late).toList();
      final hits = visible.where((u) => u >= from).toList();
      uids = hits.isNotEmpty ? hits : [if (visible.isNotEmpty) visible.last];
    }
    return imap.SearchImapResult()
      ..matchingSequence = imap.MessageSequence.fromIds(uids, isUid: true);
  }
}

/// [_PreviewSyncImapClient] with CONDSTORE: SELECT reports [modSeq], and a
/// `FLAGS` fetch with CHANGEDSINCE returns the [flags] of every message, the
/// way a server answers once something changed.
class _CondstoreImapClient extends _PreviewSyncImapClient {
  _CondstoreImapClient({required super.messages});

  int modSeq = 1;
  final Map<int, List<String>> flags = {};

  @override
  Future<imap.Mailbox> selectMailboxByPath(
    String path, {
    bool enableCondStore = false,
    imap.QResyncParameters? qresync,
  }) async =>
      (await super.selectMailboxByPath(path))..highestModSequence = modSeq;

  @override
  Future<imap.FetchImapResult> uidFetchMessages(
    imap.MessageSequence sequence,
    String? fetchContentDefinition, {
    int? changedSinceModSequence,
    Duration? responseTimeout,
  }) async {
    if (changedSinceModSequence == null) {
      return super.uidFetchMessages(sequence, fetchContentDefinition);
    }
    return imap.FetchImapResult(
      [
        for (final uid in messages.keys)
          imap.MimeMessage()
            ..uid = uid
            ..flags = flags[uid] ?? [],
      ],
      null,
    );
  }
}

/// [_CondstoreImapClient] that hands every FLAGS fetch through
/// [StaleAnswerHook]: the race tests set [beforeAnswer] to make a local change
/// after the answer's state is fixed and before it is returned.
class _RacingFlagsImapClient extends _CondstoreImapClient with StaleAnswerHook {
  _RacingFlagsImapClient({required super.messages});

  @override
  Future<imap.FetchImapResult> uidFetchMessages(
    imap.MessageSequence sequence,
    String? fetchContentDefinition, {
    int? changedSinceModSequence,
    Duration? responseTimeout,
  }) async {
    final result = await super.uidFetchMessages(
      sequence,
      fetchContentDefinition,
      changedSinceModSequence: changedSinceModSequence,
      responseTimeout: responseTimeout,
    );
    return answerLate(fetchContentDefinition ?? '', result);
  }
}

/// Serves a canned RFC 822 body for `getEmailBody`'s IMAP branch so we can
/// exercise the opportunistic preview backfill path.
class _PreviewBodyImapClient extends FakeImapClient {
  static const String _kRawMime = 'MIME-Version: 1.0\r\n'
      'Content-Type: text/plain; charset=UTF-8\r\n'
      '\r\n'
      'Backfilled preview body.\r\n';

  @override
  Future<imap.Mailbox> selectMailboxByPath(
    String path, {
    bool enableCondStore = false,
    imap.QResyncParameters? qresync,
  }) async =>
      imap.Mailbox(
        encodedName: path,
        encodedPath: path,
        flags: [],
        pathSeparator: '/',
      );

  @override
  Future<imap.FetchImapResult> uidFetchMessage(
    int messageUid,
    String fetchContentDefinition, {
    Duration? responseTimeout,
  }) async {
    final msg = imap.MimeMessage.parseFromText(_kRawMime)..uid = messageUid;
    return imap.FetchImapResult([msg], null);
  }
}

/// Serves a body carrying Reply-To and Bcc headers so we can exercise the
/// opportunistic address backfill on body fetch (#919, #1097).
class _ReplyToBodyImapClient extends _UnsubscribeBodyImapClient {
  static const String _kRawMime = 'MIME-Version: 1.0\r\n'
      'Content-Type: text/plain; charset=UTF-8\r\n'
      'From: Bob <bob@example.com>\r\n'
      'Reply-To: Support <support@example.com>\r\n'
      'Bcc: Boss <boss@example.com>\r\n'
      '\r\n'
      'Body with a Reply-To header.\r\n';

  @override
  Future<imap.FetchImapResult> uidFetchMessage(
    int messageUid,
    String fetchContentDefinition, {
    Duration? responseTimeout,
  }) async {
    final msg = imap.MimeMessage.parseFromText(_kRawMime)..uid = messageUid;
    return imap.FetchImapResult([msg], null);
  }
}

/// Serves a body carrying a List-Unsubscribe header so we can exercise the
/// opportunistic header backfill on body fetch (#698).
class _UnsubscribeBodyImapClient extends FakeImapClient {
  static const String _kRawMime = 'MIME-Version: 1.0\r\n'
      'Content-Type: text/plain; charset=UTF-8\r\n'
      'List-Unsubscribe: <https://example.com/u>, <mailto:unsub@example.com>\r\n'
      '\r\n'
      'Body with an unsubscribe header.\r\n';

  @override
  Future<imap.Mailbox> selectMailboxByPath(
    String path, {
    bool enableCondStore = false,
    imap.QResyncParameters? qresync,
  }) async =>
      imap.Mailbox(
        encodedName: path,
        encodedPath: path,
        flags: [],
        pathSeparator: '/',
      );

  @override
  Future<imap.FetchImapResult> uidFetchMessage(
    int messageUid,
    String fetchContentDefinition, {
    Duration? responseTimeout,
  }) async {
    final msg = imap.MimeMessage.parseFromText(_kRawMime)..uid = messageUid;
    return imap.FetchImapResult([msg], null);
  }
}

/// Body-fetch client for the connection-pooling tests (#679). Records how many
/// fetches it served, can be told to fail (as a dropped connection would), and
/// notes its own logout.
class _PoolBodyImapClient extends _PreviewBodyImapClient {
  _PoolBodyImapClient({this.failFetches = false});

  bool failFetches;
  int fetches = 0;
  bool loggedOut = false;

  @override
  Future<imap.FetchImapResult> uidFetchMessage(
    int messageUid,
    String fetchContentDefinition, {
    Duration? responseTimeout,
  }) async {
    fetches++;
    if (failFetches) {
      throw imap.ImapException(this, 'connection closed by server');
    }
    return super.uidFetchMessage(
      messageUid,
      fetchContentDefinition,
      responseTimeout: responseTimeout,
    );
  }

  // A live connection: closeImapClient only sends LOGOUT on one.
  @override
  bool get isConnected => true;

  @override
  Future<dynamic> logout() async {
    loggedOut = true;
  }
}

// ── Fakes for the move-stable server id tests (#589) ───────────────────────

imap.ImapServerInfo _objectIdServerInfo() => imap.ImapServerInfo(
      const ConnectionInfo('fake.host', 993, isSecure: true),
    )..capabilities = [const imap.Capability('OBJECTID')];

/// Drives `_syncEmailsImap` end-to-end for a mailbox whose UIDs are supplied
/// per path, advertising the OBJECTID capability so the sync fetches server
/// ids via the injected `fetchObjectIds`.
class _ObjectIdSyncImapClient extends FakeImapClient {
  _ObjectIdSyncImapClient({
    required imap.ImapServerInfo serverInfo,
    required this.uidsByMailbox,
  }) : _serverInfo = serverInfo;

  final imap.ImapServerInfo _serverInfo;
  final Map<String, List<int>> uidsByMailbox;
  String _selected = 'INBOX';

  @override
  imap.ImapServerInfo get serverInfo => _serverInfo;

  List<int> get _uids => uidsByMailbox[_selected] ?? const [];

  @override
  Future<imap.Mailbox> selectMailboxByPath(
    String path, {
    bool enableCondStore = false,
    imap.QResyncParameters? qresync,
  }) async {
    _selected = path;
    return imap.Mailbox(
      encodedName: path,
      encodedPath: path,
      pathSeparator: '/',
      flags: [],
      uidValidity: 1,
      messagesExists: _uids.length,
    );
  }

  @override
  Future<imap.SearchImapResult> uidSearchMessages({
    String searchCriteria = 'UNSEEN',
    List<imap.ReturnOption>? returnOptions,
    Duration? responseTimeout,
  }) async =>
      imap.SearchImapResult()
        ..matchingSequence = imap.MessageSequence.fromIds(_uids, isUid: true);

  @override
  Future<imap.FetchImapResult> uidFetchMessages(
    imap.MessageSequence sequence,
    String? fetchContentDefinition, {
    int? changedSinceModSequence,
    Duration? responseTimeout,
  }) async {
    final built = <imap.MimeMessage>[
      for (final uid in sequence.toList())
        if (_uids.contains(uid))
          _PreviewTestMessage(
            subject: 'Message $uid',
            from: 'bob@example.com',
            messageId: '<m$uid@example.com>',
            text: 'body $uid',
          ).build(uid),
    ];
    return imap.FetchImapResult(built, null);
  }
}

/// A mailbox whose only message has vanished: SELECT reports EXISTS=0 and every
/// search returns no UIDs, so `_reconcileDeletedImap` treats the local row as
/// gone from the folder.
class _MovedAwayImapClient extends FakeImapClient {
  @override
  Future<imap.Mailbox> selectMailboxByPath(
    String path, {
    bool enableCondStore = false,
    imap.QResyncParameters? qresync,
  }) async =>
      imap.Mailbox(
        encodedName: path,
        encodedPath: path,
        pathSeparator: '/',
        flags: [],
        uidValidity: 1,
      );

  @override
  Future<imap.SearchImapResult> uidSearchMessages({
    String searchCriteria = 'UNSEEN',
    List<imap.ReturnOption>? returnOptions,
    Duration? responseTimeout,
  }) async =>
      imap.SearchImapResult();

  @override
  Future<imap.FetchImapResult> uidFetchMessages(
    imap.MessageSequence sequence,
    String? fetchContentDefinition, {
    int? changedSinceModSequence,
    Duration? responseTimeout,
  }) async =>
      const imap.FetchImapResult([], null);
}

/// [SnoozeSpyImapClient] whose `UID SEARCH` finds nothing, except in
/// [failIn], where it fails with [error].
class _SearchFailsImapClient extends SnoozeSpyImapClient {
  _SearchFailsImapClient(this.error, {required this.failIn})
      : super(searchResultsByMailbox: const {});

  final Object error;
  final String failIn;

  @override
  Future<imap.SearchImapResult> uidSearchMessages({
    String searchCriteria = 'UNSEEN',
    List<imap.ReturnOption>? returnOptions,
    Duration? responseTimeout,
  }) async {
    if (selectedMailbox == failIn) throw error;
    return super.uidSearchMessages(
      searchCriteria: searchCriteria,
      returnOptions: returnOptions,
      responseTimeout: responseTimeout,
    );
  }
}

/// [SnoozeSpyImapClient] advertising UIDPLUS, so MOVEs are batched and a
/// MOVE without COPYUID reads as "moved nothing".
SnoozeSpyImapClient _uidPlusSpy({
  Map<String, List<int>> searchResultsByMailbox = const {},
  Map<int, int> copyUidSourceToTarget = const {},
  Future<void> Function()? onUidMove,
}) =>
    SnoozeSpyImapClient(
      copyUidValidity: 1,
      copyUidSourceToTarget: copyUidSourceToTarget,
      searchResultsByMailbox: searchResultsByMailbox,
      onUidMove: onUidMove,
    )..serverInfo.capabilities = const [imap.Capability('UIDPLUS')];

/// [SnoozeSpyImapClient] whose SELECT fails with [error].
class _SelectFailsImapClient extends SnoozeSpyImapClient {
  _SelectFailsImapClient(this.error);

  final Object error;

  @override
  Future<imap.Mailbox> selectMailboxByPath(
    String path, {
    bool enableCondStore = false,
    imap.QResyncParameters? qresync,
  }) async =>
      throw error;
}

/// [AccountRepositoryImpl] whose [getAccount] can be held on [gate], so a
/// test can pause `setFlag` between its row read and its write (#1186).
class _GatedAccountRepository extends AccountRepositoryImpl {
  _GatedAccountRepository(super.db, super.storage);

  Completer<void>? gate;
  final entered = Completer<void>();

  @override
  Future<Account?> getAccount(String id) async {
    final g = gate;
    if (g != null && !entered.isCompleted) {
      entered.complete();
      await g.future;
    }
    return super.getAccount(id);
  }
}

/// Records STOREs like [SnoozeSpyImapClient] and reports [uidValidity] on
/// every SELECT, to model a server that reset a folder's UIDVALIDITY.
class _UidValiditySpyImapClient extends SnoozeSpyImapClient {
  _UidValiditySpyImapClient({
    required this.uidValidity,
    super.searchResultsByMailbox,
    super.onSearch,
  });

  final int uidValidity;
  bool expunged = false;

  @override
  Future<imap.Mailbox> selectMailboxByPath(
    String path, {
    bool enableCondStore = false,
    imap.QResyncParameters? qresync,
  }) async {
    await super.selectMailboxByPath(path);
    return imap.Mailbox(
      encodedName: path,
      encodedPath: path,
      pathSeparator: '/',
      flags: [],
      uidValidity: uidValidity,
    );
  }

  @override
  Future<imap.Mailbox?> uidExpunge(imap.MessageSequence sequence) async {
    expunged = true;
    return null;
  }
}

typedef _Repos = ({
  AppDatabase db,
  AccountRepositoryImpl accounts,
  EmailRepositoryImpl emails,
});

/// Refuses every STORE of a keyword, like a server without `\*` in its
/// PERMANENTFLAGS.
class _NoKeywordsImapClient extends SnoozeSpyImapClient {
  @override
  Future<imap.StoreImapResult> fakeStore(
    imap.MessageSequence sequence,
    List<String> flags,
    imap.StoreAction action,
  ) async {
    if (flags.any((f) => !f.startsWith(r'\'))) {
      throw imap.ImapException(this, 'NO [CANNOT] keywords not allowed');
    }
    return super.fakeStore(sequence, flags, action);
  }
}

/// Refuses only `$NotJunk`, as a server with a keyword blocklist might.
class _NoNotJunkImapClient extends SnoozeSpyImapClient {
  @override
  Future<imap.StoreImapResult> fakeStore(
    imap.MessageSequence sequence,
    List<String> flags,
    imap.StoreAction action,
  ) async {
    if (flags.contains(r'$NotJunk')) {
      throw imap.ImapException(this, 'NO [CANNOT] keyword not allowed');
    }
    return super.fakeStore(sequence, flags, action);
  }
}

/// Times out every STORE of a keyword on a socket that stays connected.
class _TimeoutStoreImapClient extends SnoozeSpyImapClient {
  @override
  Future<imap.StoreImapResult> fakeStore(
    imap.MessageSequence sequence,
    List<String> flags,
    imap.StoreAction action,
  ) async {
    if (flags.any((f) => !f.startsWith(r'\'))) {
      throw TimeoutException('no answer to STORE');
    }
    return super.fakeStore(sequence, flags, action);
  }
}
