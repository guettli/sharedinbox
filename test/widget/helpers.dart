// Shared helpers for widget tests.
//
// Each test pumps [buildApp] which wires up a fresh GoRouter (same route tree
// as the real app) inside a ProviderScope whose repository providers are
// replaced with lightweight in-memory fakes.  No database or network is used.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'package:sharedinbox/core/filter/filter_expression.dart';
import 'package:sharedinbox/core/models/account.dart';
import 'package:sharedinbox/core/models/discovery_result.dart';
import 'package:sharedinbox/core/models/draft.dart';
import 'package:sharedinbox/core/models/email.dart';
import 'package:sharedinbox/core/models/mailbox.dart';
import 'package:sharedinbox/core/models/outbox_message.dart';
import 'package:sharedinbox/core/models/pending_change.dart';
import 'package:sharedinbox/core/models/user_preferences.dart';
import 'package:sharedinbox/core/repositories/account_repository.dart';
import 'package:sharedinbox/core/repositories/draft_repository.dart';
import 'package:sharedinbox/core/repositories/email_repository.dart';
import 'package:sharedinbox/core/repositories/mailbox_repository.dart';
import 'package:sharedinbox/core/repositories/outbox_repository.dart';
import 'package:sharedinbox/core/repositories/search_history_repository.dart';
import 'package:sharedinbox/core/repositories/share_key_repository.dart';
import 'package:sharedinbox/core/repositories/sync_log_repository.dart';
import 'package:sharedinbox/core/repositories/user_preferences_repository.dart';
import 'package:sharedinbox/core/services/account_discovery_service.dart';
import 'package:sharedinbox/core/services/connection_test_service.dart';
import 'package:sharedinbox/core/services/db_encryption_service.dart';
import 'package:sharedinbox/core/services/encrypted_key_service.dart';
import 'package:sharedinbox/core/services/managesieve_probe_service.dart';
import 'package:sharedinbox/core/services/share_encryption_service.dart';
import 'package:sharedinbox/core/sync/message_debug_service.dart';
import 'package:sharedinbox/core/utils/mime_filename.dart';
import 'package:sharedinbox/data/db/database.dart'
    show AppDatabase, SyncHealthRow;
import 'package:sharedinbox/di.dart';
import 'package:sharedinbox/ui/screens/account_home_screen.dart';
import 'package:sharedinbox/ui/screens/account_list_screen.dart';
import 'package:sharedinbox/ui/screens/account_receive_screen.dart';
import 'package:sharedinbox/ui/screens/account_send_screen.dart';
import 'package:sharedinbox/ui/screens/add_account_screen.dart';
import 'package:sharedinbox/ui/screens/address_emails_screen.dart';
import 'package:sharedinbox/ui/screens/combined_inbox_screen.dart';
import 'package:sharedinbox/ui/screens/compose_screen.dart';
import 'package:sharedinbox/ui/screens/conflict_screen.dart';
import 'package:sharedinbox/ui/screens/conflicts_screen.dart';
import 'package:sharedinbox/ui/screens/edit_account_screen.dart';
import 'package:sharedinbox/ui/screens/email_detail_nav.dart';
import 'package:sharedinbox/ui/screens/email_detail_screen.dart';
import 'package:sharedinbox/ui/screens/email_list_screen.dart';
import 'package:sharedinbox/ui/screens/entries_screen.dart';
import 'package:sharedinbox/ui/screens/entry_edit_screen.dart';
import 'package:sharedinbox/ui/screens/folder_diagnostics_screen.dart';
import 'package:sharedinbox/ui/screens/mailbox_list_screen.dart';
import 'package:sharedinbox/ui/screens/message_debug_screen.dart';
import 'package:sharedinbox/ui/screens/pending_changes_screen.dart';
import 'package:sharedinbox/ui/screens/personal_data_screen.dart';
import 'package:sharedinbox/ui/screens/push_settings_screen.dart';
import 'package:sharedinbox/ui/screens/search_screen.dart';
import 'package:sharedinbox/ui/screens/study_screen.dart';
import 'package:sharedinbox/ui/screens/trusted_image_senders_screen.dart';
import 'package:sharedinbox/ui/screens/user_preferences_screen.dart';

// ---------------------------------------------------------------------------
// Fake repositories
// ---------------------------------------------------------------------------

class FakeAccountRepository implements AccountRepository {
  FakeAccountRepository([List<Account>? accounts])
      : _accounts = List.of(accounts ?? []);

  final List<Account> _accounts;
  bool hasPassword = true;

  /// What the screen under test actually persisted, for save-path assertions.
  List<Account> get accounts => List.unmodifiable(_accounts);

  @override
  Stream<List<Account>> observeAccounts() => Stream.value(List.of(_accounts));

  @override
  Future<Account?> getAccount(String id) async {
    for (final a in _accounts) {
      if (a.id == id) return a;
    }
    return null;
  }

  @override
  Future<void> addAccount(Account account, String password) async =>
      _accounts.add(account);

  @override
  Future<void> updateAccount(Account account, {String? password}) async {
    final idx = _accounts.indexWhere((a) => a.id == account.id);
    if (idx >= 0) _accounts[idx] = account;
  }

  @override
  Future<void> removeAccount(String id) async =>
      _accounts.removeWhere((a) => a.id == id);

  @override
  Future<String> getPassword(String accountId) async {
    if (!hasPassword) {
      throw StateError('No password stored for account $accountId');
    }
    return 'test-password';
  }
}

class FakeShareKeyRepository implements ShareKeyRepository {
  /// Returns [material] (or one generated key) on every call, unless
  /// [freshKeys] is set: then each call generates a new key.
  FakeShareKeyRepository({ShareKeyMaterial? material, this.freshKeys = false})
      : _material = material;

  ShareKeyMaterial? _material;
  final bool freshKeys;
  int createCount = 0;

  @override
  Future<ShareKeyMaterial> createKeyPair() async {
    createCount++;
    if (freshKeys || _material == null) {
      _material = await ShareEncryptionService.generateKeyPair();
    }
    return _material!;
  }

  @override
  Future<ShareKeyMaterial?> findByKeyId(dynamic keyId) async => _material;
}

class FakeDraftRepository extends DraftRepository {
  int _nextId = 1;
  final Map<int, SavedDraft> _drafts = {};

  /// Ids of every row [saveDraft] wrote, reply drafts included.
  final Set<int> savedIds = {};

  /// Awaited at the start of every [saveDraft]. Override it to hold a save
  /// in flight (or fail it) without restating [writeDraft].
  Future<void> beforeSave() async {}

  @override
  Future<SavedDraft> writeDraft(DraftInput input) async {
    await beforeSave();
    final draftId = input.id ?? _nextId++;
    final draft = SavedDraft(
      id: draftId,
      accountId: input.accountId,
      replyToEmailId: input.replyToEmailId,
      toText: input.toText,
      ccText: input.ccText,
      bccText: input.bccText,
      subjectText: input.subjectText,
      bodyText: input.bodyText,
      updatedAt: DateTime.now(),
      // Kept in place: the real repository's copies are covered by its own
      // tests.
      attachments: input.attachments,
    );
    _drafts[draftId] = draft;
    savedIds.add(draftId);
    return draft;
  }

  @override
  Future<List<SavedDraft>> listNewMessageDrafts({String? accountId}) async =>
      _drafts.values
          .where((d) => d.replyToEmailId == null)
          .where((d) => accountId == null || d.accountId == accountId)
          .toList()
        ..sort((a, b) {
          final byTime = b.updatedAt.compareTo(a.updatedAt);
          if (byTime != 0) return byTime;
          return b.id.compareTo(a.id);
        });

  @override
  Future<SavedDraft?> getDraft(int id) async => _drafts[id];

  @override
  Future<SavedDraft?> findDraftForEmail(Email email) async =>
      draftsByEmailId[email.id];

  /// What [findDraftForEmail] resolves, keyed by message row id.
  final Map<String, SavedDraft> draftsByEmailId = {};

  /// Accounts [syncDrafts] ran for.
  final List<String> syncedAccounts = [];

  /// Runs inside [syncDrafts], e.g. to pull a draft or to fail.
  Future<void> Function()? onSync;

  @override
  Future<void> deleteDraft(int id) async => _drafts.remove(id);

  @override
  Future<void> deleteOrphanedAttachments() async {}

  @override
  Future<void> syncDrafts(String accountId) async {
    syncedAccounts.add(accountId);
    await onSync?.call();
  }
}

class FakeMailboxRepository implements MailboxRepository {
  final List<Mailbox> _mailboxes;

  FakeMailboxRepository([List<Mailbox>? mailboxes])
      : _mailboxes = mailboxes ?? [];

  @override
  Stream<List<Mailbox>> observeMailboxes(String? accountId) =>
      Stream.value(List.of(_mailboxes));

  @override
  Stream<String> get onChangesQueued => const Stream.empty();

  @override
  Future<int> syncMailboxes(String accountId) async => 0;

  @override
  Stream<List<Mailbox>> observeAppDataFolders(String accountId) =>
      Stream.value(const []);
  @override
  Future<void> registerAppDataFolders(
    String accountId,
    Iterable<String> paths,
  ) async {}
  @override
  Future<Mailbox?> findMailboxByRole(String accountId, String role) async =>
      _mailboxes.where((m) => m.role == role).firstOrNull;

  @override
  Future<void> clearForResync(String accountId) async {}

  @override
  Future<Mailbox> createMailboxWithRole(
    String accountId,
    String name,
    String role, {
    String? parentDisplayPath,
  }) async {
    final displayPath =
        parentDisplayPath == null ? name : '$parentDisplayPath/$name';
    final mailbox = Mailbox(
      id: '$accountId:$displayPath',
      accountId: accountId,
      path: displayPath,
      name: name,
      displayPath: displayPath,
      role: role,
      unreadCount: 0,
      totalCount: 0,
    );
    _mailboxes.add(mailbox);
    return mailbox;
  }

  @override
  Future<Mailbox> createMailbox(
    String accountId,
    String name, {
    String? parentDisplayPath,
  }) async {
    final displayPath =
        parentDisplayPath == null ? name : '$parentDisplayPath/$name';
    final mailbox = Mailbox(
      id: '$accountId:$displayPath',
      accountId: accountId,
      path: displayPath,
      name: name,
      displayPath: displayPath,
      unreadCount: 0,
      totalCount: 0,
    );
    _mailboxes.add(mailbox);
    return mailbox;
  }

  final List<({String path, String newName})> renameCalls = [];
  final List<String> deleteCalls = [];

  /// The `removeEmails` argument of each [deleteMailbox] call.
  final List<bool> deleteRemoveEmails = [];

  /// When set, [deleteMailbox] records the call and throws this instead.
  Object? deleteError;
  final List<({String path, String? newParent})> moveCalls = [];

  @override
  Future<Mailbox> renameMailbox(
    String accountId,
    String mailboxPath,
    String newName,
  ) async {
    renameCalls.add((path: mailboxPath, newName: newName));
    final idx = _mailboxes.indexWhere(
      (m) => m.accountId == accountId && m.path == mailboxPath,
    );
    if (idx < 0) throw Exception('Mailbox "$mailboxPath" not found');
    final old = _mailboxes[idx];
    final parts = old.displayPath.split('/');
    parts[parts.length - 1] = newName;
    final newDisplay = parts.join('/');
    final updated = old.copyWith(name: newName, displayPath: newDisplay);
    _mailboxes[idx] = updated;
    return updated;
  }

  @override
  Future<void> deleteMailbox(
    String accountId,
    String mailboxPath, {
    bool removeEmails = false,
  }) async {
    deleteCalls.add(mailboxPath);
    deleteRemoveEmails.add(removeEmails);
    final error = deleteError;
    if (error != null) throw error;
    _mailboxes.removeWhere(
      (m) => m.accountId == accountId && m.path == mailboxPath,
    );
  }

  /// The mailbox id of each [undoFolderChange] call.
  final List<String> undoCalls = [];

  @override
  Future<bool> undoFolderChange(String accountId, String mailboxId) async {
    undoCalls.add(mailboxId);
    return true;
  }

  /// Feeds [observeHiddenFolders]: add a set to report folders whose
  /// delete is queued. Lives as long as the fake.
  // ignore: close_sinks
  final hiddenFolders = StreamController<Set<FolderRef>>.broadcast();

  @override
  Stream<Set<FolderRef>> observeHiddenFolders() => hiddenFolders.stream;

  /// Every [mergeMailboxInto] call as `(from, into)`.
  final List<(String, String)> mergeCalls = [];

  /// When set, [mergeMailboxInto] throws it (e.g. the server is offline).
  Object? mergeError;

  /// When set, [mergeMailboxInto] waits for it before it answers.
  Future<void>? mergeGate;

  @override
  Future<int> mergeMailboxInto(
    String accountId,
    String fromPath,
    String intoPath,
  ) async {
    mergeCalls.add((fromPath, intoPath));
    await mergeGate;
    if (mergeError case final error?) throw error;
    return 0;
  }

  /// What [watchDuplicateSentPromptAfter] reports, for every account.
  DateTime? duplicateSentPromptAfter;
  // Lives as long as the fake.
  // ignore: close_sinks
  final _promptAfterChanges = StreamController<DateTime?>.broadcast();

  @override
  Stream<DateTime?> watchDuplicateSentPromptAfter(String accountId) async* {
    yield duplicateSentPromptAfter;
    yield* _promptAfterChanges.stream;
  }

  @override
  Future<void> setDuplicateSentPromptAfter(
    String accountId,
    DateTime? at,
  ) async {
    duplicateSentPromptAfter = at;
    _promptAfterChanges.add(at);
  }

  /// What [counterpartAccountIds] answers, for every account.
  List<String> counterparts = const [];

  /// When set, [counterpartAccountIds] throws it.
  Object? counterpartsError;

  @override
  Future<List<String>> counterpartAccountIds(String accountId) async {
    if (counterpartsError case final e?) throw e;
    return counterparts;
  }

  @override
  Future<Mailbox> moveMailbox(
    String accountId,
    String mailboxPath, {
    required String? newParentDisplayPath,
  }) async {
    moveCalls.add((path: mailboxPath, newParent: newParentDisplayPath));
    final idx = _mailboxes.indexWhere(
      (m) => m.accountId == accountId && m.path == mailboxPath,
    );
    if (idx < 0) throw Exception('Mailbox "$mailboxPath" not found');
    final old = _mailboxes[idx];
    final newDisplay = newParentDisplayPath == null
        ? old.name
        : '$newParentDisplayPath/${old.name}';
    final updated = old.copyWith(displayPath: newDisplay);
    _mailboxes[idx] = updated;
    return updated;
  }
}

class FakeOutboxRepository implements OutboxRepository {
  final List<OutboxMessage> messages = [];

  @override
  Future<int> enqueue(String accountId, EmailDraft draft) async => 0;

  @override
  Future<int> flush(
    String accountId,
    Future<void> Function(OutboxJob job) sender, {
    DateTime? now,
    OutboxFlushObserver? observer,
    bool skipIfBusy = false,
    int? firstRowId,
  }) async =>
      0;

  @override
  Stream<List<OutboxMessage>> observeOutbox(String accountId) =>
      Stream.value(messages);

  @override
  Stream<List<OutboxMessage>> observeAllOutbox() => Stream.value(messages);

  @override
  Future<void> retry(int id) async {}

  @override
  Future<int> resetPendingBackoff() async => 0;

  @override
  Future<void> discard(int id) async {}

  @override
  Future<void> deleteOrphanedAttachments() async {}

  /// Jobs [takeForEdit] hands off, keyed by row id. A row without one is
  /// treated as gone (null), like the real repository.
  final Map<int, OutboxJob> jobs = {};

  @override
  Future<T?> takeForEdit<T>(
    int id,
    Future<T> Function(OutboxJob job) handOff,
  ) async {
    final job = jobs[id];
    if (job == null) return null;
    final result = await handOff(job);
    jobs.remove(id);
    messages.removeWhere((m) => m.id == id);
    return result;
  }
}

/// A minimal but valid 1×1 transparent PNG, used as the default bytes written
/// by [FakeEmailRepository.downloadAttachment] so inline-image previews pass
/// the signature sniff.
final Uint8List _tinyPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk'
  '+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
);

class FakeEmailRepository implements EmailRepository {
  final List<Email> _emails;
  final Email? _emailDetail;
  final EmailBody _emailBody;
  final String _rawRfc822;

  final List<Email> _searchResults;

  /// Optional override: when set, [searchEmails] calls this instead of
  /// returning [_searchResults]. Useful for testing race-condition fixes.
  final Future<List<Email>> Function(String query)? onSearch;

  final List<PendingChange> _pendingChanges;

  final List<FailedMutation> _failedMutations;

  FakeEmailRepository({
    List<Email>? emails,
    Email? emailDetail,
    EmailBody? emailBody,
    EmailBody? refreshedEmailBody,
    List<Email>? searchResults,
    List<Email>? byAddressResults,
    List<Email>? structuredSearchResults,
    List<PendingChange>? pendingChanges,
    List<FailedMutation>? failedMutations,
    String rawRfc822 = '',
    Uint8List? attachmentBytes,
    this.onSearch,
  })  : attachmentBytes = attachmentBytes ?? _tinyPng,
        _pendingChanges = pendingChanges ?? const [],
        _failedMutations = failedMutations ?? const [],
        _emails = emails ?? [],
        _emailDetail = emailDetail,
        _searchResults = searchResults ?? [],
        _byAddressResults = byAddressResults ?? const [],
        _structuredSearchResults = structuredSearchResults ?? const [],
        _rawRfc822 = rawRfc822,
        _refreshedEmailBody = refreshedEmailBody,
        _emailBody = emailBody ?? const EmailBody(emailId: '', attachments: []);

  final List<Email> _byAddressResults;

  final List<Email> _structuredSearchResults;

  /// Returned when [getEmailBody] is called with `forceRefresh: true`. Falls
  /// back to [_emailBody] when null, so existing tests stay unaffected.
  final EmailBody? _refreshedEmailBody;

  /// Forced-refresh call counter, asserted in tests that exercise the
  /// "self-heal" path triggered by the structure / headers menu items.
  int getEmailBodyForceRefreshCalls = 0;

  @override
  Stream<List<Email>> observeEmails(
    String accountId,
    String mailboxPath, {
    int limit = 50,
  }) =>
      Stream.value(List.of(_emails));

  @override
  Stream<List<EmailThread>> observeThreads(
    String accountId,
    String mailboxPath, {
    int limit = 50,
  }) =>
      observeEmails(accountId, mailboxPath)
          .map((emails) => emails.map(_toThread).toList());

  @override
  Stream<List<EmailThread>> observeAllInboxThreads({int limit = 50}) =>
      Stream.value(_emails.map(_toThread).toList());

  @override
  Stream<List<EmailThread>> observeStarredThreads(
    String accountId, {
    int limit = 50,
  }) =>
      Stream.value(
        _emails
            .where((e) => e.accountId == accountId && e.isFlagged)
            .map(_toThread)
            .toList(),
      );

  static EmailThread _toThread(Email e) => EmailThread(
        threadId: e.threadId ?? e.id,
        subject: e.subject,
        preview: e.preview,
        participants: e.from,
        latestDate: e.sentAt ?? e.receivedAt,
        messageCount: 1,
        hasUnread: !e.isSeen,
        isFlagged: e.isFlagged,
        latestEmailId: e.id,
        emailIds: [e.id],
        accountId: e.accountId,
        mailboxPath: e.mailboxPath,
      );

  @override
  Stream<List<Email>> observeEmailsInThread(
    String accountId,
    String mailboxPath,
    String threadId,
  ) =>
      Stream.value(_emails.where((e) => e.threadId == threadId).toList());

  @override
  Stream<List<Email>> observeThreadAcrossFolders(
    String accountId,
    String threadId,
  ) =>
      Stream.value(
        _emails
            .where((e) => e.accountId == accountId && e.threadId == threadId)
            .toList(),
      );

  @override
  Future<Email?> getEmail(String emailId) async {
    for (final e in _searchResults) {
      if (e.id == emailId) return e;
    }
    for (final e in _emails) {
      if (e.id == emailId) return e;
    }
    return _emailDetail;
  }

  @override
  Future<EmailBody> getEmailBody(
    String emailId, {
    bool forceRefresh = false,
  }) async {
    if (forceRefresh) {
      getEmailBodyForceRefreshCalls++;
      return _refreshedEmailBody ?? _emailBody;
    }
    return _emailBody;
  }

  @override
  Future<SyncEmailsResult> syncEmails(
    String accountId,
    String mailboxPath,
  ) async =>
      SyncEmailsResult.zero;

  @override
  Future<ImapMailboxState?> lastImapMailboxState(
    String accountId,
    String mailboxPath,
  ) async =>
      null;

  /// Records every [setFlag] call so tests can assert on batch behaviour.
  final List<({String emailId, bool? seen, bool? flagged})> setFlagCalls = [];

  @override
  Future<void> setFlag(String emailId, {bool? seen, bool? flagged}) async {
    setFlagCalls.add((emailId: emailId, seen: seen, flagged: flagged));
  }

  @override
  Future<void> markAllAsRead(String accountId, String mailboxPath) async {}

  @override
  Future<void> moveEmail(String emailId, String destMailboxPath) async {}

  @override
  Future<bool> isSnoozedMailbox(String accountId, String mailboxPath) async =>
      false;

  @override
  Future<void> restoreLocalSnooze(
    String emailId, {
    required DateTime until,
    String? fromMailboxPath,
  }) async {}

  @override
  Future<bool> cancelPendingChange(String id, String type) async => false;

  @override
  Future<(T, Map<String, List<int>>)> captureOps<T>(
    Future<T> Function() apply,
  ) async =>
      (await apply(), const <String, List<int>>{});

  @override
  Future<Set<int>> cancelOps(Iterable<int> ids) async => const {};

  @override
  Future<void> snoozeEmail(String emailId, DateTime until) async {}

  @override
  Future<int> wakeUpEmails(String accountId) async => 0;

  @override
  Future<void> restoreEmails(List<Email> emails) async {}

  @override
  Future<Email?> findEmailByMessageId(
    String accountId,
    String messageId, {
    String? preferMailboxPath,
  }) async =>
      null;

  @override
  Future<String?> deleteEmail(String emailId) async => null;

  @override
  Future<String?> deleteEmails(List<String> emailIds) async => null;

  @override
  Stream<String> get onChangesQueued => const Stream.empty();

  @override
  Future<int> flushPendingChanges(String accountId, String password) async => 0;

  /// Records the most recent [sendEmail] call so tests can assert on it.
  String? sentEmailAccountId;
  EmailDraft? sentEmailDraft;

  /// How often [sendEmail] (the direct send past the outbox) was called.
  int sendEmailCalls = 0;

  /// Outbox row id returned by [enqueueSend].
  int enqueueSendRowId = 0;

  @override
  Future<void> sendEmail(String accountId, EmailDraft draft) async {
    sendEmailCalls++;
    sentEmailAccountId = accountId;
    sentEmailDraft = draft;
  }

  @override
  Future<int> enqueueSend(String accountId, EmailDraft draft) async {
    sentEmailAccountId = accountId;
    sentEmailDraft = draft;
    return enqueueSendRowId;
  }

  @override
  Future<int> flushOutbox(String accountId, String password) async => 0;

  /// Result returned by [sendNow]; defaults to a successful send. Tests set this
  /// to exercise the queued/failed SnackBar branches.
  SendNowResult sendNowResult = const SendNowResult(SendNowOutcome.sent);

  /// The `outboxRowId`s passed to [sendNow], in call order.
  final List<int?> sendNowRowIds = [];

  /// When set, [sendNow] throws this instead of returning [sendNowResult], so
  /// tests can exercise the Retry error path (e.g. no stored password).
  Object? sendNowError;

  /// When set, [sendNow] waits for it, like a send on a dead link that hangs
  /// until its SMTP timeout (#1331).
  Completer<SendNowResult>? sendNowGate;

  @override
  Future<SendNowResult> sendNow(String accountId, {int? outboxRowId}) async {
    sendNowRowIds.add(outboxRowId);
    final gate = sendNowGate;
    if (gate != null) return gate.future;
    final error = sendNowError;
    if (error != null) throw error;
    return sendNowResult;
  }

  /// Bytes written to disk by [downloadAttachment]. Defaults to a valid 1×1
  /// PNG so image-preview tests pass the signature sniff in the detail screen;
  /// override with garbage to exercise the "could not be displayed" fallback.
  final Uint8List attachmentBytes;

  /// How often [downloadAttachment] was called.
  int downloadAttachmentCalls = 0;

  /// File names [downloadAttachment] was called for, in call order.
  final List<String> downloadedAttachmentNames = [];

  /// File names whose [downloadAttachment] throws.
  final Set<String> failingAttachmentNames = {};

  @override
  Future<String> downloadAttachment(
    String emailId,
    EmailAttachment attachment,
  ) async {
    downloadAttachmentCalls++;
    downloadedAttachmentNames.add(attachment.filename);
    if (failingAttachmentNames.contains(attachment.filename)) {
      throw Exception('download of ${attachment.filename} failed');
    }
    final dir = Directory.systemTemp.createTempSync('fake_attachment');
    // Sanitised like the real repository, so crafted names stay in [dir].
    final file = File('${dir.path}/${safeFileName(attachment.filename)}')
      ..writeAsBytesSync(attachmentBytes);
    return file.path;
  }

  @override
  Future<String> fetchRawRfc822(String emailId) async => _rawRfc822;

  @override
  Future<List<Email>> searchEmails(
    String accountId,
    String mailboxPath,
    String query, {
    int limit = searchPageSize,
  }) async {
    if (onSearch != null) return onSearch!(query);
    return _searchResults;
  }

  /// Every accountId passed to [searchEmailsGlobal], in call order, so tests
  /// can assert what account a search was scoped to (null = all accounts).
  final List<String?> searchGlobalAccountIds = [];

  @override
  Future<List<Email>> searchEmailsGlobal(
    String? accountId,
    String query, {
    int limit = searchPageSize,
  }) async {
    searchGlobalAccountIds.add(accountId);
    return _searchResults;
  }

  /// Every filter passed to [searchEmailsStructured] in call order, so tests
  /// can assert that the UI produced the expected [FilterGroup].
  final List<FilterGroup> structuredSearchCalls = [];

  @override
  Future<List<Email>> searchEmailsStructured(
    String? accountId,
    FilterGroup filter, {
    int limit = searchPageSize,
  }) async {
    structuredSearchCalls.add(filter);
    return List.of(_structuredSearchResults);
  }

  @override
  Future<List<Email>> getEmailsByAddress(
    String? accountId,
    String address, {
    int? limit,
  }) async =>
      List.of(_byAddressResults);

  @override
  Future<List<EmailAddress>> searchAddresses(
    String? accountId,
    String query, {
    int limit = 10,
  }) async =>
      [];

  @override
  Stream<void> watchJmapPush(String accountId, String password) =>
      const Stream.empty();

  @override
  Future<ReliabilityResult> verifySyncReliability(
    String accountId,
    String mailboxPath,
  ) async =>
      ReliabilityResult.healthy;

  @override
  Future<MailboxDiagnostics> diagnoseMailbox(String a, String m) async =>
      MailboxDiagnostics.empty(accountId: a, mailboxPath: m);

  @override
  Future<int> sweepOrphanThreads(String a, String m) async => 0;

  @override
  Stream<List<FailedMutation>> observeFailedMutations(String accountId) =>
      Stream.value(
        _failedMutations.where((m) => m.accountId == accountId).toList(),
      );

  @override
  Stream<List<PendingChange>> observePendingChanges(String accountId) =>
      Stream.value(
        _pendingChanges.where((c) => c.accountId == accountId).toList(),
      );

  @override
  Stream<List<PendingChange>> observeAllPendingChanges() =>
      Stream.value(List.of(_pendingChanges));

  @override
  Future<void> discardMutation(int id) async {}

  @override
  Future<void> retryMutation(int id) async {}

  @override
  Future<void> clearForResync(String accountId) async {}

  @override
  Future<void> sweepRowsOutsideFolders(String accountId) async {}

  @override
  Future<void> sweepStarredFolderRows(String accountId) async {}

  @override
  Future<void> clearMailboxForResync(
    String accountId,
    String mailboxPath,
  ) async {}

  @override
  Future<int> applySieveRules(String accountId) async => 0;

  @override
  Future<int> previewSieveRuleMatches(
    String accountId,
    String scriptContent,
  ) async =>
      0;

  @override
  Future<int> applySieveScriptToInbox(
    String accountId,
    String scriptContent,
  ) async =>
      0;
}

// ---------------------------------------------------------------------------
// Fake services
// ---------------------------------------------------------------------------

class FakeDiscoveryService implements AccountDiscoveryService {
  FakeDiscoveryService(this._result);
  final DiscoveryResult _result;

  @override
  Future<DiscoveryResult> discover(String email) async => _result;
}

class FakeConnectionTestService implements ConnectionTestService {
  FakeConnectionTestService({Exception? error, String? identityWarning})
      : _error = error,
        _identityWarning = identityWarning;
  final Exception? _error;
  final String? _identityWarning;

  @override
  Future<ConnectionTestResult> testConnection(
    Account account,
    String password,
  ) async {
    if (_error != null) throw _error;
    return ConnectionTestResult(
      username: account.username.isNotEmpty ? account.username : account.email,
      identityWarning: _identityWarning,
    );
  }
}

class _NoOpManageSieveProbeService implements ManageSieveProbeService {
  @override
  Future<void> probe(Account account) async {
    /* no-op in tests */
  }
}

// ---------------------------------------------------------------------------
// App builder
// ---------------------------------------------------------------------------

/// Builds a fully wired test app that starts at [initialLocation].
///
/// Providers are replaced with [overrides], so no database or network is used.
/// A fresh [GoRouter] is created for every call so tests are independent.
/// A minimal two-route router: a `/home` landing spot a test can navigate away
/// from, plus `/compose` built by [compose].
///
/// Shared rather than copied: three widget tests had drifted into their own
/// copies of this scaffolding, which the duplication gate correctly flags as one
/// clone. Pass [compose] to decide what `/compose` renders -- the real
/// ComposeScreen, a prefilled one, or a bare stub.
GoRouter homeAndComposeRouter({
  required Widget Function(GoRouterState state) compose,
}) =>
    GoRouter(
      initialLocation: '/home',
      routes: [
        GoRoute(
          path: '/home',
          builder: (ctx, state) =>
              const Scaffold(body: Center(child: Text('home'))),
        ),
        GoRoute(
          path: '/compose',
          builder: (ctx, state) => compose(state),
        ),
      ],
    );

Widget buildApp({
  required String initialLocation,
  required List<Override> overrides,
  UserPreferencesRepository? userPreferences,
  EncryptedKeyService? keyService,
  ThemeMode themeMode = ThemeMode.light,
  bool debugShowCheckedModeBanner = true,
  Object? initialExtra,
}) {
  final testRouter = GoRouter(
    initialLocation: initialLocation,
    initialExtra: initialExtra,
    routes: [
      // Mirror of the real app's root redirect (see lib/ui/router.dart): `/`
      // resolves to the inbox instead of the "Page Not Found" screen.
      GoRoute(
        path: '/',
        redirect: (ctx, state) => '/inbox',
      ),
      GoRoute(
        path: '/accounts',
        builder: (ctx, state) => const AccountListScreen(),
        routes: [
          GoRoute(
            path: 'add',
            builder: (ctx, state) => const AddAccountScreen(),
          ),
          GoRoute(
            path: 'receive',
            builder: (ctx, state) => const AccountReceiveScreen(),
          ),
          GoRoute(
            path: 'send',
            builder: (ctx, state) => const AccountSendScreen(),
          ),
          GoRoute(
            path: 'preferences',
            builder: (ctx, state) => const UserPreferencesScreen(),
          ),
          GoRoute(
            path: 'push',
            builder: (ctx, state) => const PushSettingsScreen(),
          ),
          GoRoute(
            path: 'trusted-senders',
            builder: (ctx, state) => TrustedImageSendersScreen(
              highlightedSender: state.extra as String?,
            ),
          ),
          GoRoute(
            path: ':accountId',
            builder: (ctx, state) => AccountHomeScreen(
              accountId: state.pathParameters['accountId']!,
            ),
          ),
          GoRoute(
            path: ':accountId/personal-data',
            builder: (ctx, state) => PersonalDataScreen(
              accountId: state.pathParameters['accountId']!,
            ),
          ),
          GoRoute(
            path: ':accountId/entries',
            builder: (ctx, state) => EntriesScreen(
              accountId: state.pathParameters['accountId']!,
            ),
          ),
          GoRoute(
            path: ':accountId/decks/:deckId/study',
            builder: (ctx, state) => StudyScreen(
              accountId: state.pathParameters['accountId']!,
              deckId: state.pathParameters['deckId']!,
            ),
          ),
          GoRoute(
            path: ':accountId/entries/:itemId',
            builder: (ctx, state) => EntryEditScreen(
              accountId: state.pathParameters['accountId']!,
              itemId: state.pathParameters['itemId']!,
            ),
          ),
          GoRoute(
            path: ':accountId/conflicts',
            builder: (ctx, state) => ConflictsScreen(
              accountId: state.pathParameters['accountId']!,
            ),
          ),
          GoRoute(
            path: ':accountId/conflicts/:itemHmac',
            builder: (ctx, state) => ConflictScreen(
              accountId: state.pathParameters['accountId']!,
              itemHmac: state.pathParameters['itemHmac']!,
            ),
          ),
          GoRoute(
            path: ':accountId/edit',
            builder: (ctx, state) => EditAccountScreen(
              accountId: state.pathParameters['accountId']!,
            ),
          ),
          GoRoute(
            path: ':accountId/search',
            builder: (ctx, state) => SearchScreen(
              accountId: state.pathParameters['accountId']!,
              initialFilter: state.extra as FilterGroup?,
              initialQuery: state.uri.queryParameters['q'],
            ),
          ),
          GoRoute(
            path: ':accountId/emails/by-address/:address',
            builder: (ctx, state) => AddressEmailsScreen(
              accountId: state.pathParameters['accountId']!,
              address: state.pathParameters['address']!,
            ),
          ),
          GoRoute(
            path: ':accountId/mailboxes',
            builder: (ctx, state) => MailboxListScreen(
              accountId: state.pathParameters['accountId']!,
            ),
            routes: [
              GoRoute(
                path: ':mailboxPath/emails',
                builder: (ctx, state) => EmailListScreen(
                  accountId: state.pathParameters['accountId']!,
                  mailboxPath: state.pathParameters['mailboxPath']!,
                ),
                routes: [
                  GoRoute(
                    path: ':emailId',
                    builder: (ctx, state) => EmailDetailScreen(
                      emailId: state.pathParameters['emailId']!,
                      nav: state.extra is EmailDetailNav
                          ? state.extra as EmailDetailNav
                          : null,
                    ),
                  ),
                ],
              ),
              GoRoute(
                path: ':mailboxPath/diagnostics',
                builder: (ctx, state) => FolderDiagnosticsScreen(
                  accountId: state.pathParameters['accountId']!,
                  mailboxPath: state.pathParameters['mailboxPath']!,
                ),
              ),
            ],
          ),
        ],
      ),
      GoRoute(
        path: '/search',
        builder: (ctx, state) =>
            SearchScreen(initialFilter: state.extra as FilterGroup?),
      ),
      GoRoute(
        path: '/compose',
        builder: (ctx, state) => ComposeScreen.fromExtra(
          state.extra as Map<String, dynamic>?,
        ),
      ),
      GoRoute(
        path: '/inbox',
        builder: (ctx, state) => const CombinedInboxScreen(),
      ),
      GoRoute(
        path: '/pending-changes',
        builder: (ctx, state) => const PendingChangesScreen(),
      ),
      GoRoute(
        path: '/debug/messages',
        builder: (ctx, state) {
          final messages = (state.extra as List<DebugMessageRef>?) ?? const [];
          return MessageDebugScreen(messages: messages);
        },
      ),
    ],
  );

  return ProviderScope(
    // Defaults come first so tests can override them via [overrides].
    //
    // syncLogRepositoryProvider is backed by a Drift StreamQuery. When the
    // provider is disposed, Drift schedules a Timer.run() for cache
    // debouncing. Flutter's test framework then fails the test with "A Timer
    // is still pending". Replacing it with a synchronous stream avoids this.
    // syncHealthProvider has the same issue and is overridden in baseOverrides.
    overrides: [
      dbProvider.overrideWith((ref) {
        final db = AppDatabase(NativeDatabase.memory());
        // The accounts and mail of a widget test live in the fake
        // repositories, so this scratch database has no rows for the undo
        // log, filters etc. to reference. Queued first, the pragma runs right
        // after the open, before any statement of the screen under test.
        unawaited(db.customStatement('PRAGMA foreign_keys = OFF'));
        ref.onDispose(db.close);
        return db;
      }),
      syncLogRepositoryProvider.overrideWithValue(
        const NoOpSyncLogRepository(),
      ),
      userPreferencesRepositoryProvider.overrideWithValue(
        userPreferences ?? FakeUserPreferencesRepository(),
      ),
      // A Drift StreamQuery too (#1375): no legacy notes to migrate.
      legacyNotesAwaitingConfirmationProvider
          .overrideWith((ref, accountId) => Stream.value(0)),
      // Personal data is opt-in per account: by default no account has a
      // key, so notes on mails stay plaintext. Tests of the encrypted
      // features pass their own [keyService].
      encryptedKeyServiceProvider
          .overrideWithValue(keyService ?? const NotSetUpKeyService()),
      ...overrides,
      manageSieveProbeServiceProvider.overrideWith(
        (ref) => _NoOpManageSieveProbeService(),
      ),
    ],
    child: MaterialApp.router(
      routerConfig: testRouter,
      themeMode: themeMode,
      debugShowCheckedModeBanner: debugShowCheckedModeBanner,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.indigo),
        useMaterial3: true,
        splashFactory: NoSplash.splashFactory,
      ),
      darkTheme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.indigo,
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
        splashFactory: NoSplash.splashFactory,
      ),
    ),
  );
}

/// Convenience override list used by most widget tests.
///
/// Includes fakes for all repositories and the two network services so tests
/// never hit the real database, network, or IMAP server.
List<Override> baseOverrides({
  List<Account>? accounts,
  List<Mailbox>? mailboxes,
  DiscoveryResult? discovery,
  Exception? connectionError,
  String? connectionIdentityWarning,
  AccountRepository? accountRepository,
  ShareKeyRepository? shareKeyRepository,
  bool hasStoredPassword = true,
  SyncHealthRow? syncHealth,
  List<PendingChange>? pendingChanges,
  Set<String> verifying = const <String>{},
  EmailRepository? emailRepository,
}) =>
    [
      accountRepositoryProvider.overrideWithValue(
        accountRepository ??
            (FakeAccountRepository(accounts)..hasPassword = hasStoredPassword),
      ),
      mailboxRepositoryProvider
          .overrideWithValue(FakeMailboxRepository(mailboxes)),
      emailRepositoryProvider.overrideWithValue(
        emailRepository ?? FakeEmailRepository(pendingChanges: pendingChanges),
      ),
      outboxRepositoryProvider.overrideWithValue(FakeOutboxRepository()),
      draftRepositoryProvider.overrideWithValue(FakeDraftRepository()),
      accountDiscoveryServiceProvider.overrideWithValue(
        FakeDiscoveryService(discovery ?? UnknownDiscovery()),
      ),
      connectionTestServiceProvider.overrideWithValue(
        FakeConnectionTestService(
          error: connectionError,
          identityWarning: connectionIdentityWarning,
        ),
      ),
      shareKeyRepositoryProvider.overrideWithValue(
        shareKeyRepository ?? FakeShareKeyRepository(),
      ),
      // syncHealthProvider is backed by a Drift StreamQuery; override with a
      // plain stream to avoid "A Timer is still pending" in tests.
      syncHealthProvider.overrideWith((ref, _) => Stream.value(syncHealth)),
      // Backed by the ReliabilityRunner's broadcast stream in production;
      // override with a plain stream so widget tests never build the real
      // runner and can drive the in-progress indicator directly.
      syncHealthVerifyingProvider
          .overrideWith((ref) => Stream.value(verifying)),
      // The real provider reads the resolved DB path which is only set in
      // production after initDatabasePath() runs. Point it at a temp file
      // so the Preferences screen can render in widget tests.
      dbEncryptionServiceProvider.overrideWith(
        (ref) => DbEncryptionService(_makeTempDbPathForTest()),
      ),
    ];

String _makeTempDbPathForTest() {
  final dir = Directory.systemTemp.createTempSync('si_widget_db_');
  return '${dir.path}/sharedinbox.db';
}

// ---------------------------------------------------------------------------
// Common test fixtures
// ---------------------------------------------------------------------------

const kTestAccount = Account(
  id: 'acc-1',
  displayName: 'Alice',
  email: 'alice@example.com',
  imapHost: 'imap.example.com',
  smtpHost: 'smtp.example.com',
);

/// Like [kTestAccount] but carries a plain-text signature.
const kSignedAccount = Account(
  id: 'acc-1',
  displayName: 'Alice',
  email: 'alice@example.com',
  imapHost: 'imap.example.com',
  smtpHost: 'smtp.example.com',
  signature: 'Cheers,\nAlice',
);

const kTestMailbox = Mailbox(
  id: 'acc-1:INBOX',
  accountId: 'acc-1',
  path: 'INBOX',
  name: 'INBOX',
  unreadCount: 3,
  totalCount: 10,
);

Email testEmail({
  String id = 'acc-1:42',
  String subject = 'Hello world',
  String accountId = 'acc-1',
  bool isSeen = false,
  bool isFlagged = false,
  bool hasAttachment = false,
  String? listUnsubscribeHeader,
}) =>
    Email(
      id: id,
      accountId: accountId,
      mailboxPath: 'INBOX',
      uid: 42,
      subject: subject,
      receivedAt: DateTime(2024, 6),
      sentAt: DateTime(2024, 6),
      from: const [EmailAddress(name: 'Bob', email: 'bob@example.com')],
      to: const [EmailAddress(email: 'alice@example.com')],
      cc: const [],
      isSeen: isSeen,
      isFlagged: isFlagged,
      hasAttachment: hasAttachment,
      listUnsubscribeHeader: listUnsubscribeHeader,
    );

class FakeUserPreferencesRepository implements UserPreferencesRepository {
  FakeUserPreferencesRepository({
    this.menuPosition = MenuPosition.bottom,
    this.afterMailViewAction = AfterMailViewAction.nextMessage,
    this.defaultItemsAccountId,
    List<String>? trustedImageSenders,
  }) : _trustedImageSenders = trustedImageSenders ?? [];

  MenuPosition menuPosition;
  AfterMailViewAction afterMailViewAction;
  String? defaultItemsAccountId;
  final _changes = StreamController<void>.broadcast();
  final List<String> _trustedImageSenders;

  List<String> get trustedImageSendersForTest =>
      List.unmodifiable(_trustedImageSenders);

  @override
  Stream<UserPreferences> observePreferences() async* {
    yield _current();
    yield* _changes.stream.map((_) => _current());
  }

  UserPreferences _current() => UserPreferences(
        menuPosition: menuPosition,
        afterMailViewAction: afterMailViewAction,
        defaultItemsAccountId: defaultItemsAccountId,
      );

  @override
  Future<void> updateMenuPosition(MenuPosition position) async {
    menuPosition = position;
  }

  @override
  Future<void> updateAfterMailViewAction(AfterMailViewAction action) async {
    afterMailViewAction = action;
  }

  @override
  Future<void> updatePrefetchMode(PrefetchMode mode) async {}

  @override
  Future<void> updateBodyCacheLimitMb(int mb) async {}

  @override
  Future<void> updateDefaultItemsAccountId(String? accountId) async {
    defaultItemsAccountId = accountId;
    _changes.add(null);
  }

  @override
  Stream<List<String>> observeTrustedImageSenders() =>
      Stream.value(List.of(_trustedImageSenders));

  @override
  Future<void> addTrustedImageSender(String senderEmail) async {
    final normalized = senderEmail.toLowerCase();
    if (!_trustedImageSenders.contains(normalized)) {
      _trustedImageSenders.add(normalized);
    }
  }

  @override
  Future<void> removeTrustedImageSender(String senderEmail) async {
    _trustedImageSenders.remove(senderEmail.toLowerCase());
  }
}

class FakeSearchHistoryRepository implements SearchHistoryRepository {
  FakeSearchHistoryRepository([List<String> initial = const []])
      : _history = List.of(initial);

  final List<String> _history;

  @override
  Future<List<String>> getRecentSearches() async => List.unmodifiable(_history);

  @override
  Future<void> saveSearch(String query) async {
    _history.remove(query);
    _history.insert(0, query);
    if (_history.length > 10) _history.removeLast();
  }

  @override
  Future<void> deleteSearch(String query) async {
    _history.remove(query);
  }

  @override
  Future<void> clearHistory() async => _history.clear();
}

/// Walks every rich-text span on screen and returns the tap recognizers
/// attached to a span whose text is exactly [url] — mirrors how
/// LinkifiedText renders hyperlinks, so tests can invoke the same callback a
/// real tap would.
List<GestureRecognizer> linkRecognizersFor(WidgetTester tester, String url) {
  final recognizers = <GestureRecognizer>[];
  for (final richText in tester.widgetList<Text>(
    find.byWidgetPredicate((w) => w is Text && w.textSpan != null),
  )) {
    void walk(InlineSpan span) {
      if (span is TextSpan) {
        if (span.text == url && span.recognizer != null) {
          recognizers.add(span.recognizer!);
        }
        for (final child in span.children ?? const <InlineSpan>[]) {
          walk(child);
        }
      }
    }

    walk(richText.textSpan!);
  }
  return recognizers;
}

/// Search fake that honours the `limit` paging parameter like the real
/// repository: every search returns the first `limit` of [matches] (which the
/// test supplies newest first) and records each requested limit in [limits].
/// Address search returns nothing so merged searches see each match once.
class PagedSearchRepository extends FakeEmailRepository {
  PagedSearchRepository(this.matches);

  final List<Email> matches;
  final List<int> limits = [];

  List<Email> _page(int limit) {
    limits.add(limit);
    return matches.take(limit).toList();
  }

  @override
  Future<List<Email>> searchEmails(
    String accountId,
    String mailboxPath,
    String query, {
    int limit = searchPageSize,
  }) async =>
      _page(limit);

  @override
  Future<List<Email>> searchEmailsGlobal(
    String? accountId,
    String query, {
    int limit = searchPageSize,
  }) async =>
      _page(limit);

  @override
  Future<List<Email>> searchEmailsStructured(
    String? accountId,
    FilterGroup filter, {
    int limit = searchPageSize,
  }) async =>
      _page(limit);
}

/// Subject of the [i]-th [bulkSearchHits] entry: "Bulk 000", "Bulk 001", …
String bulkLabel(int i) => 'Bulk ${i.toString().padLeft(3, '0')}';

/// [count] distinct search hits "Bulk 000", "Bulk 001", …, newest first
/// (each one minute older than the previous, so merged searches that re-sort
/// newest first keep this order).
List<Email> bulkSearchHits(int count) => [
      for (var i = 0; i < count; i++)
        testEmail(
          id: 'acc-1:bulk-$i',
          subject: bulkLabel(i),
        ).copyWith(
          receivedAt: DateTime(2024, 6).subtract(Duration(minutes: i)),
        ),
    ];

/// A key lifecycle for an account without personal data set up: the default
/// of [buildApp].
class NotSetUpKeyService implements EncryptedKeyService {
  const NotSetUpKeyService();

  @override
  Stream<PersonalDataStatus> watchStatus(String accountId) =>
      Stream.value(PersonalDataStatus.notSetUp);

  @override
  Future<PersonalDataStatus> status(String accountId) async =>
      PersonalDataStatus.notSetUp;

  @override
  bool get passkeysAvailable => false;

  @override
  Future<bool> hasPassphraseSlot(String accountId) async => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
