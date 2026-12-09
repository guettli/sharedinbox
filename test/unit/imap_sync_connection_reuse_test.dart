import 'dart:async';
import 'dart:io' show SocketException;

import 'package:enough_mail/enough_mail.dart' as imap;
import 'package:flutter_test/flutter_test.dart';

import 'package:sharedinbox/core/models/account.dart';
import 'package:sharedinbox/data/imap/imap_client_factory.dart'
    show verboseLogKey;
import 'package:sharedinbox/data/repositories/account_repository_impl.dart';
import 'package:sharedinbox/data/repositories/email_repository_impl.dart';

import 'account_repository_impl_test.dart' show MapSecureStorage;
import 'db_test_helper.dart';
import 'fake_imap.dart' show FakeImapClient, fakeMailbox;

const _account = Account(
  id: 'acc-1',
  displayName: 'Alice',
  email: 'alice@example.com',
  imapHost: 'imap.example.com',
  smtpHost: 'smtp.example.com',
);

/// Serves empty folders and records what the sync asked of it.
class _SyncImapClient extends FakeImapClient {
  _SyncImapClient({
    this.failSelectOf = const {},
    this.refuseSelectOf = const {},
  });

  /// Folders whose SELECT fails with a dropped connection.
  final Set<String> failSelectOf;

  /// Folders whose SELECT the server refuses (a NO, not a dropped
  /// connection).
  final Set<String> refuseSelectOf;

  final selected = <String>[];
  int logouts = 0;

  @override
  Future<dynamic> logout() async {
    logouts++;
    fakeConnected = false;
  }

  @override
  Future<imap.Mailbox> selectMailboxByPath(
    String path, {
    bool enableCondStore = false,
    imap.QResyncParameters? qresync,
  }) async {
    if (failSelectOf.contains(path)) {
      throw const SocketException('Connection reset by peer');
    }
    if (refuseSelectOf.contains(path)) {
      throw imap.ImapException(this, 'NO [UNAVAILABLE] Try again later');
    }
    selected.add(path);
    return fakeMailbox(path)..uidValidity = 1;
  }

  @override
  Future<imap.SearchImapResult> uidSearchMessages({
    String searchCriteria = 'UNSEEN',
    List<imap.ReturnOption>? returnOptions,
    Duration? responseTimeout,
  }) async =>
      imap.SearchImapResult();
}

void main() {
  setUpAll(configureSqliteForTests);
  late List<_SyncImapClient> clients;
  late List<_SyncImapClient> Function() nextClients;

  Future<EmailRepositoryImpl> makeRepo() async {
    final db = openTestDatabase();
    addTearDown(db.close);
    final accounts = AccountRepositoryImpl(db, MapSecureStorage());
    await accounts.addAccount(_account, 'pw');
    final emails = EmailRepositoryImpl(
      db,
      accounts,
      imapConnect: (_, __, ___) async {
        final queued = nextClients();
        final client = queued.isEmpty ? _SyncImapClient() : queued.removeAt(0);
        clients.add(client);
        return client;
      },
      smtpConnect: (_, __, ___) => Future.error(UnsupportedError('no SMTP')),
    );
    addTearDown(emails.dispose);
    return emails;
  }

  setUp(() {
    clients = [];
    final queued = <_SyncImapClient>[];
    nextClients = () => queued;
  });

  test('the folders of a cycle share one logged-in connection', () async {
    final emails = await makeRepo();

    await emails.syncEmails('acc-1', 'INBOX');
    await emails.syncEmails('acc-1', 'Archive');
    await emails.syncEmails('acc-1', 'Sent');

    expect(clients, hasLength(1), reason: 'one LOGIN for the whole cycle');
    expect(clients.single.selected, ['INBOX', 'Archive', 'Sent']);
    expect(clients.single.logouts, 0, reason: 'kept for the next folder');

    await emails.dispose();
    expect(clients.single.logouts, 1, reason: 'dispose logs it out');
  });

  test('a folder whose sync failed does not hand its connection on', () async {
    final emails = await makeRepo();
    nextClients().add(_SyncImapClient(failSelectOf: {'Broken'}));

    await expectLater(
      emails.syncEmails('acc-1', 'Broken'),
      throwsA(isA<SocketException>()),
    );
    await emails.syncEmails('acc-1', 'INBOX');

    expect(clients, hasLength(2), reason: 'the failed one is not reused');
    expect(clients.first.logouts, 1);
    expect(clients.last.selected, ['INBOX']);
  });

  test('a kept connection that died is replaced, not reported as a failure',
      () async {
    final emails = await makeRepo();
    // The first connection syncs INBOX and is kept; by the time the next
    // folder takes it, the server has dropped it.
    nextClients().add(_SyncImapClient(failSelectOf: {'Archive'}));

    await emails.syncEmails('acc-1', 'INBOX');
    final result = await emails.syncEmails('acc-1', 'Archive');

    expect(result.fetched, 0);
    expect(clients, hasLength(2), reason: 'reconnected once');
    expect(clients.first.selected, ['INBOX']);
    expect(clients.last.selected, ['Archive']);
  });

  test('a connection that went away while kept is not reused', () async {
    final emails = await makeRepo();

    await emails.syncEmails('acc-1', 'INBOX');
    clients.single.fakeConnected = false;
    await emails.syncEmails('acc-1', 'Archive');

    expect(clients, hasLength(2));
    expect(clients.last.selected, ['Archive']);
  });

  test('a refused SELECT on a kept connection is not retried', () async {
    final emails = await makeRepo();
    nextClients().add(_SyncImapClient(refuseSelectOf: {'Archive'}));

    await emails.syncEmails('acc-1', 'INBOX');
    await expectLater(
      emails.syncEmails('acc-1', 'Archive'),
      throwsA(isA<imap.ImapException>()),
    );

    expect(clients, hasLength(1), reason: 'no extra login for a NO');
  });

  test('a sync capturing another protocol log does not reuse it', () async {
    final emails = await makeRepo();

    await runZoned(
      () => emails.syncEmails('acc-1', 'INBOX'),
      zoneValues: {verboseLogKey: StringBuffer()},
    );
    await emails.syncEmails('acc-1', 'Archive');

    expect(clients, hasLength(2));
    expect(clients.first.logouts, 1, reason: 'the kept one is closed');
  });
}
