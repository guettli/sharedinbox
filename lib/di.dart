import 'dart:async';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:sharedinbox/core/encrypted_objects/account_key_store.dart';
import 'package:sharedinbox/core/encrypted_objects/entry_export.dart';
import 'package:sharedinbox/core/encrypted_objects/key_ring.dart';
import 'package:sharedinbox/core/flashcards/review_upload_scheduler.dart';
import 'package:sharedinbox/core/import/card_import.dart';
import 'package:sharedinbox/core/models/account.dart' as model;
import 'package:sharedinbox/core/models/card.dart';
import 'package:sharedinbox/core/models/duplicate_sent.dart';
import 'package:sharedinbox/core/models/email.dart';
import 'package:sharedinbox/core/models/entry.dart';
import 'package:sharedinbox/core/models/linked_note.dart';
import 'package:sharedinbox/core/models/mail_object.dart';
import 'package:sharedinbox/core/models/mailbox.dart';
import 'package:sharedinbox/core/models/mailbox_sync_state.dart';
import 'package:sharedinbox/core/models/notification_rule.dart';
import 'package:sharedinbox/core/models/outbox_message.dart';
import 'package:sharedinbox/core/models/pending_change.dart';
import 'package:sharedinbox/core/models/undo_action.dart';
import 'package:sharedinbox/core/models/user_preferences.dart';
import 'package:sharedinbox/core/net/resettable_client.dart';
import 'package:sharedinbox/core/repositories/account_repository.dart';
import 'package:sharedinbox/core/repositories/app_log_repository.dart';
import 'package:sharedinbox/core/repositories/card_repository.dart';
import 'package:sharedinbox/core/repositories/draft_repository.dart';
import 'package:sharedinbox/core/repositories/email_repository.dart';
import 'package:sharedinbox/core/repositories/entry_repository.dart';
import 'package:sharedinbox/core/repositories/legacy_note_migration.dart';
import 'package:sharedinbox/core/repositories/mail_object_store.dart';
import 'package:sharedinbox/core/repositories/mailbox_repository.dart';
import 'package:sharedinbox/core/repositories/note_repository.dart';
import 'package:sharedinbox/core/repositories/notification_rule_repository.dart';
import 'package:sharedinbox/core/repositories/outbox_repository.dart';
import 'package:sharedinbox/core/repositories/review_repository.dart';
import 'package:sharedinbox/core/repositories/search_history_repository.dart';
import 'package:sharedinbox/core/repositories/share_key_repository.dart';
import 'package:sharedinbox/core/repositories/sync_log_repository.dart';
import 'package:sharedinbox/core/repositories/sync_state_repository.dart';
import 'package:sharedinbox/core/repositories/undo_repository.dart';
import 'package:sharedinbox/core/repositories/unsynced_work_repository.dart';
import 'package:sharedinbox/core/repositories/user_preferences_repository.dart';
import 'package:sharedinbox/core/services/account_discovery_service.dart';
import 'package:sharedinbox/core/services/app_logger.dart';
import 'package:sharedinbox/core/services/body_cache_service.dart';
import 'package:sharedinbox/core/services/connection_test_service.dart';
import 'package:sharedinbox/core/services/connectivity_service.dart';
import 'package:sharedinbox/core/services/db_encryption_service.dart';
import 'package:sharedinbox/core/services/encrypted_key_service.dart';
import 'package:sharedinbox/core/services/encrypted_report_service.dart';
import 'package:sharedinbox/core/services/image_shrink_service.dart';
import 'package:sharedinbox/core/services/managesieve_probe_service.dart';
import 'package:sharedinbox/core/services/notification_dispatcher.dart';
import 'package:sharedinbox/core/services/notification_service.dart';
import 'package:sharedinbox/core/services/server_capabilities_service.dart';
import 'package:sharedinbox/core/services/undo_service.dart';
import 'package:sharedinbox/core/services/unified_push_service.dart';
import 'package:sharedinbox/core/storage/secure_storage.dart';
import 'package:sharedinbox/core/sync/account_sync_manager.dart';
import 'package:sharedinbox/core/sync/desktop_prefetch_scheduler.dart';
import 'package:sharedinbox/core/sync/log_retention_scheduler.dart';
import 'package:sharedinbox/core/sync/message_debug_service.dart';
import 'package:sharedinbox/core/sync/message_probe.dart';
import 'package:sharedinbox/core/sync/outbox_retry_scheduler.dart';
import 'package:sharedinbox/core/sync/reliability_runner.dart';
import 'package:sharedinbox/core/utils/logger.dart';
import 'package:sharedinbox/core/utils/stream_utils.dart';
import 'package:sharedinbox/data/db/database.dart'
    hide Email, EmailBody, UserPreferences;
import 'package:sharedinbox/data/db/local_sieve_repository.dart';
import 'package:sharedinbox/data/imap/imap_client_factory.dart';
import 'package:sharedinbox/data/import/card_importer.dart';
import 'package:sharedinbox/data/import/review_importer.dart';
import 'package:sharedinbox/data/jmap/sieve_repository.dart';
import 'package:sharedinbox/data/passkey/credential_manager_prf_provider.dart';
import 'package:sharedinbox/data/repositories/account_repository_impl.dart';
import 'package:sharedinbox/data/repositories/app_log_repository_impl.dart';
import 'package:sharedinbox/data/repositories/card_repository_impl.dart';
import 'package:sharedinbox/data/repositories/card_schedule_writer.dart';
import 'package:sharedinbox/data/repositories/draft_repository_impl.dart';
import 'package:sharedinbox/data/repositories/email_repository_impl.dart';
import 'package:sharedinbox/data/repositories/email_state_writer.dart';
import 'package:sharedinbox/data/repositories/entry_export_service.dart';
import 'package:sharedinbox/data/repositories/entry_repository_impl.dart';
import 'package:sharedinbox/data/repositories/legacy_note_migrator.dart';
import 'package:sharedinbox/data/repositories/mail_object_blobs.dart';
import 'package:sharedinbox/data/repositories/mail_object_device_state.dart';
import 'package:sharedinbox/data/repositories/mail_object_log.dart';
import 'package:sharedinbox/data/repositories/mail_object_store_factory.dart';
import 'package:sharedinbox/data/repositories/mailbox_repository_impl.dart';
import 'package:sharedinbox/data/repositories/note_repository_impl.dart';
import 'package:sharedinbox/data/repositories/notification_rule_repository_impl.dart';
import 'package:sharedinbox/data/repositories/outbox_repository_impl.dart';
import 'package:sharedinbox/data/repositories/review_compactor.dart';
import 'package:sharedinbox/data/repositories/review_repository_impl.dart';
import 'package:sharedinbox/data/repositories/review_uploader.dart';
import 'package:sharedinbox/data/repositories/search_history_repository_impl.dart';
import 'package:sharedinbox/data/repositories/share_key_repository_impl.dart';
import 'package:sharedinbox/data/repositories/sync_log_repository_impl.dart';
import 'package:sharedinbox/data/repositories/sync_state_repository_impl.dart';
import 'package:sharedinbox/data/repositories/undo_repository_impl.dart';
import 'package:sharedinbox/data/repositories/unsynced_work_repository_impl.dart';
import 'package:sharedinbox/data/repositories/user_preferences_repository_impl.dart';
import 'package:sharedinbox/data/storage/flutter_secure_storage_impl.dart';

/// Swappable IMAP connection factory — override in tests to use plaintext.
final imapConnectProvider = Provider<ImapConnectFn>((ref) => connectImap);

/// Swappable SMTP connection factory — override in tests to use plaintext.
final smtpConnectProvider = Provider<SmtpConnectFn>((ref) => connectSmtp);

final dbProvider = Provider<AppDatabase>((ref) {
  final db = AppDatabase();
  ref.onDispose(db.close);
  return db;
});

final secureStorageProvider = Provider<SecureStorage>((ref) {
  return const FlutterSecureStorageImpl();
});

/// Controls the SQLCipher encryption toggle exposed in Preferences. The
/// service operates on `<applicationSupportDir>/sharedinbox.db`, the same
/// path resolved by [initDatabasePath].
final dbEncryptionServiceProvider = Provider<DbEncryptionService>((ref) {
  return DbEncryptionService(currentDatabasePath());
});

final httpClientProvider = Provider<http.Client>((ref) {
  // ResettableClient so a connectivity reconnect can drop pooled connections
  // that went stale while offline / mid-handoff (see reconnectFlushProvider,
  // issue #1012). Delegate is a plain http.Client() — IOClient on mobile.
  final client = ResettableClient(http.Client.new);
  ref.onDispose(client.close);
  return client;
});

final accountRepositoryProvider = Provider<AccountRepository>((ref) {
  return AccountRepositoryImpl(
    ref.watch(dbProvider),
    ref.watch(secureStorageProvider),
  );
});

final shareKeyRepositoryProvider = Provider<ShareKeyRepository>((ref) {
  return ShareKeyRepositoryImpl(ref.watch(dbProvider));
});

final mailboxRepositoryProvider = Provider<MailboxRepository>((ref) {
  return MailboxRepositoryImpl(
    ref.watch(dbProvider),
    ref.watch(accountRepositoryProvider),
    imapConnect: ref.watch(imapConnectProvider),
    appLogger: ref.watch(appLoggerProvider),
  );
});

/// Streams the [Mailbox] for `(accountId, path)`, or `null` if not yet synced.
/// Used to resolve the human-readable name for a mailbox referenced by path —
/// JMAP accounts store the opaque server id (e.g. "a") as `path`, so anything
/// rendering the path directly would otherwise show the bare id.
final mailboxByPathProvider =
    StreamProvider.autoDispose.family<Mailbox?, (String, String)>((ref, key) {
  final (accountId, path) = key;
  return ref.watch(mailboxRepositoryProvider).observeMailboxes(accountId).map(
        (mailboxes) => mailboxes.cast<Mailbox?>().firstWhere(
              (m) => m?.path == path,
              orElse: () => null,
            ),
      );
});

/// The second Sent folder of an account to offer merging into the server's
/// one ([findDuplicateSentFolder]), or null: none, or the user answered "Not
/// now" less than 14 days ago, or "Don't ask again". The time is checked
/// whenever the folders or the answer change, so a prompt that comes due
/// shows at the next folder update (every sync) or screen open.
final duplicateSentPromptProvider = StreamProvider.autoDispose
    .family<DuplicateSentFolders?, String>((ref, accountId) {
  final repo = ref.watch(mailboxRepositoryProvider);
  final now = ref.watch(todayProvider);
  return combineLatest(
    repo.observeMailboxes(accountId),
    repo.watchDuplicateSentPromptAfter(accountId),
    (mailboxes, promptAfter) => shouldAskDuplicateSent(promptAfter, now())
        ? findDuplicateSentFolder(mailboxes)
        : null,
  );
});

final draftRepositoryProvider = Provider<DraftRepository>((ref) {
  return DraftRepositoryImpl(
    ref.watch(dbProvider),
    ref.watch(accountRepositoryProvider),
    imapConnect: ref.watch(imapConnectProvider),
    httpClient: ref.watch(httpClientProvider),
    appLogger: ref.watch(appLoggerProvider),
  );
});

/// A file the user picked to attach: its path and the name to send it as.
typedef PickedAttachmentFile = ({String path, String name});

/// Opens the platform file picker for Compose's "Add attachment"; empty when
/// the user cancels. A provider so widget tests can pick without a platform.
final pickAttachmentFilesProvider =
    Provider<Future<List<PickedAttachmentFile>> Function()>(
  (ref) => () async {
    final result = await FilePicker.pickFiles();
    return [
      for (final f in result?.files ?? const <PlatformFile>[])
        if (f.path case final path?) (path: path, name: f.name),
    ];
  },
);

/// An image the user picked: its path, name and bytes.
typedef PickedImageFile = ({String path, String name, Uint8List bytes});

/// Opens the platform file picker for one image (an entry's "Insert
/// image", #1377); null when the user cancels. A provider so widget tests
/// can pick without a platform.
final pickImageFileProvider = Provider<Future<PickedImageFile?> Function()>(
  (ref) => () async {
    final result = await FilePicker.pickFiles(type: FileType.image);
    final file = result?.files.firstOrNull;
    final path = file?.path;
    if (file == null || path == null) return null;
    return (path: path, name: file.name, bytes: await file.readAsBytes());
  },
);

/// App version (from `package_info_plus`) used to stamp the outgoing
/// `User-Agent` header. Overridden once at startup in `main()._bootApp` with
/// the real platform value; the `'dev'` default keeps widget/unit tests that
/// build a bare [ProviderScope] working without a platform channel.
final appVersionProvider = Provider<String>((ref) => 'dev');

final outboxRepositoryProvider = Provider<OutboxRepository>((ref) {
  return OutboxRepositoryImpl(
    ref.watch(dbProvider),
    appVersion: ref.watch(appVersionProvider),
  );
});

/// Live list of every queued outbox row across all accounts, ordered oldest
/// first. Backs the global "Sent Queue" screen and its drawer badge.
final allOutboxProvider = StreamProvider<List<OutboxMessage>>((ref) {
  return ref.watch(outboxRepositoryProvider).observeAllOutbox();
});

/// Every row in the outbound `pending_changes` queue, oldest first. Backs
/// the global Pending Changes screen and the "Pending Changes" drawer badge.
final allPendingChangesProvider = StreamProvider<List<PendingChange>>((ref) {
  return ref.watch(emailRepositoryProvider).observeAllPendingChanges();
});

/// Per-account pending-change count — powers the badge next to each account
/// row in the Manage Accounts (Settings) screen.
final pendingChangeCountForAccountProvider =
    StreamProvider.autoDispose.family<int, String>((ref, accountId) {
  return ref
      .watch(emailRepositoryProvider)
      .observePendingChanges(accountId)
      .map((rows) => rows.length);
});

/// One sampler per container, outside [emailRepositoryProvider], so a
/// rebuild of the repository keeps the per-account interval.
final overlayConsistencySamplerProvider = Provider<OverlayConsistencySampler>(
  (ref) => OverlayConsistencySampler(),
);

final emailRepositoryProvider = Provider<EmailRepository>((ref) {
  return EmailRepositoryImpl(
    ref.watch(dbProvider),
    ref.watch(accountRepositoryProvider),
    imapConnect: ref.watch(imapConnectProvider),
    smtpConnect: ref.watch(smtpConnectProvider),
    outbox: ref.watch(outboxRepositoryProvider),
    appLogger: ref.watch(appLoggerProvider),
    // The overlay's consistency checks, sampled (SYNC-REDESIGN.md §8
    // phase 3b): App Log errors `overlay.inconsistent`.
    consistencySampler: ref.watch(overlayConsistencySamplerProvider),
  );
});

final undoRepositoryProvider = Provider<UndoRepository>((ref) {
  return UndoRepositoryImpl(ref.watch(dbProvider));
});

final searchHistoryRepositoryProvider = Provider<SearchHistoryRepository>((
  ref,
) {
  return SearchHistoryRepositoryImpl(ref.watch(dbProvider));
});

final syncLogRepositoryProvider = Provider<SyncLogRepository>((ref) {
  return SyncLogRepositoryImpl(ref.watch(dbProvider));
});

final syncStateRepositoryProvider = Provider<SyncStateRepository>((ref) {
  return SyncStateRepositoryImpl(ref.watch(dbProvider));
});

final unsyncedWorkRepositoryProvider = Provider<UnsyncedWorkRepository>((ref) {
  return UnsyncedWorkRepositoryImpl(ref.watch(dbProvider));
});

/// One-shot future of the per-mailbox sync state for a single account.
/// autoDispose so leaving the screen releases the loaded snapshot.
final syncStateForAccountProvider = FutureProvider.autoDispose
    .family<List<MailboxSyncState>, String>((ref, accountId) {
  return ref.watch(syncStateRepositoryProvider).statesForAccount(accountId);
});

final appLogRepositoryProvider = Provider<AppLogRepository>((ref) {
  return AppLogRepositoryImpl(ref.watch(dbProvider));
});

final appLoggerProvider = Provider<AppLogger>((ref) {
  return AppLogger(ref.watch(appLogRepositoryProvider));
});

final appLogEntriesProvider = StreamProvider.autoDispose
    .family<List<AppLogEntry>, AppLogFilter>((ref, filter) {
  return ref.watch(appLogRepositoryProvider).watchEntries(filter);
});

/// Streams the newest `sync.jmap.push` log entry for [accountId]. Backs the
/// "Push" row on the sync-state view — see `push_status.dart` for the
/// vocabulary of values encoded in the entry's `push_status` data field.
final jmapPushStatusProvider =
    StreamProvider.autoDispose.family<AppLogEntry?, String>((ref, accountId) {
  return ref.watch(appLogRepositoryProvider).watchLatestForAccount(
        accountId: accountId,
        event: 'sync.jmap.push',
      );
});

final syncLastErrorProvider =
    StreamProvider.autoDispose.family<String?, String>((ref, accountId) {
  return ref.watch(syncLogRepositoryProvider).observeLastError(accountId);
});

final reliabilityRunnerProvider = Provider<ReliabilityRunner>((ref) {
  final runner = ReliabilityRunner(
    ref.watch(dbProvider),
    ref.watch(accountRepositoryProvider),
    ref.watch(mailboxRepositoryProvider),
    ref.watch(emailRepositoryProvider),
    ref.watch(appLoggerProvider),
  );
  ref.onDispose(runner.stop);
  return runner;
});

/// Account ids whose sync health is currently being verified. The account list
/// shows an in-progress indicator for these so a manual "Verify sync health"
/// is visibly running rather than silent.
final syncHealthVerifyingProvider = StreamProvider<Set<String>>((ref) {
  return ref.watch(reliabilityRunnerProvider).verifyingAccounts;
});

final syncHealthProvider =
    StreamProvider.autoDispose.family<SyncHealthRow?, String>((ref, accountId) {
  final db = ref.watch(dbProvider);
  return (db.select(
    db.syncHealth,
  )..where((t) => t.accountId.equals(accountId)))
      .watchSingleOrNull();
});

final isSyncingProvider = StreamProvider.autoDispose.family<bool, String>((
  ref,
  accountId,
) {
  return ref.watch(syncManagerProvider).watchSyncing(accountId);
});

/// Read-only "fetch a single message from the server" probe used by the
/// per-message debug screen (`/debug/messages`) to compare local vs remote.
final messageProbeProvider = Provider<MessageProbe>((ref) {
  return MessageProbeImpl(
    imapConnect: ref.watch(imapConnectProvider),
    httpClient: ref.watch(httpClientProvider),
  );
});

/// Streams a per-message debug snapshot used by the debug screen at
/// `/debug/messages`. Kept out of `core/` so the UI never has to import
/// `data/db/*` (enforced by the layer check in `ci/main.go`).
final messageDebugSnapshotProvider = FutureProvider.autoDispose
    .family<MessageDebugSnapshot, DebugMessageRef>((ref, messageRef) async {
  final database = ref.watch(dbProvider);
  return loadMessageDebugSnapshot(database, messageRef);
});

/// Resolves the account + password behind [messageRef] and fetches the remote
/// snapshot of [email] from where the server has it. Shared by the "Debug
/// messages" and "Debug Mail" screens so the probe wiring isn't duplicated.
/// Returns [ProbeResult.error] when the account has gone; the probe itself
/// never throws for network issues.
Future<ProbeResult> fetchRemoteMessageSnapshot(
  WidgetRef ref,
  DebugMessageRef messageRef,
  MessageDebugEmail email,
) async {
  final accountRepo = ref.read(accountRepositoryProvider);
  final account = await accountRepo.getAccount(messageRef.accountId);
  if (account == null) return const ProbeResult.error('Account not found');
  final password = await accountRepo.getPassword(account.id);
  final srvUid = email.srvUid;
  // No server location recorded: the row's `uid` may name another mail
  // (its folder was renumbered and the sync has not matched it yet,
  // SYNC-REDESIGN.md §6), so nothing is fetched by it.
  if (email.srvJmapId == null && srvUid == null) {
    return const ProbeResult.error(
      'Not located: the server UID of this message is not known (its '
      'folder was renumbered). Available after the next sync.',
    );
  }
  final probe = ref.read(messageProbeProvider);
  return probe.fetch(
    account: account,
    password: password,
    mailboxPath: email.srvMailboxPath ?? messageRef.mailboxPath,
    uid: srvUid ?? email.uid,
    jmapId: email.srvJmapId,
    uidValidity: email.srvUidValidity,
  );
}

/// Callback wrapper around [AccountSyncManager.syncNow]. The queued-message
/// tiles depend on this instead of the full [syncManagerProvider] so widget
/// tests can override the kick without materialising a real sync manager.
final syncNowProvider = Provider<bool Function(String accountId)>((ref) {
  return ref.watch(syncManagerProvider).syncNow;
});

final notificationRuleRepositoryProvider =
    Provider<NotificationRuleRepository>((ref) {
  return NotificationRuleRepositoryImpl(ref.watch(dbProvider));
});

/// Reactive list of the notification rules configured for one account.
final notificationRulesProvider = StreamProvider.autoDispose
    .family<List<NotificationRule>, String>((ref, accountId) {
  return ref.watch(notificationRuleRepositoryProvider).watchRules(accountId);
});

/// Evaluates each account's notification rules after a sync and fires one OS
/// notification per matching new message. Default behaviour is silent.
final notificationDispatcherProvider = Provider<NotificationDispatcher>((ref) {
  return NotificationDispatcher(
    rules: ref.watch(notificationRuleRepositoryProvider),
    accounts: ref.watch(accountRepositoryProvider),
    show: ({
      required String accountId,
      required String emailId,
      required String title,
      required String body,
    }) =>
        showNewMailNotification(
      title: title,
      body: body,
      id: emailId.hashCode & 0x7FFFFFFF,
      payload: '$accountId|$emailId',
      accountId: accountId,
      emailId: emailId,
    ),
  );
});

final syncManagerProvider = Provider<AccountSyncManager>((ref) {
  final dispatcher = ref.watch(notificationDispatcherProvider);
  final manager = AccountSyncManager(
    ref.watch(accountRepositoryProvider),
    ref.watch(mailboxRepositoryProvider),
    ref.watch(emailRepositoryProvider),
    syncLog: ref.watch(syncLogRepositoryProvider),
    appLogger: ref.watch(appLoggerProvider),
    imapConnect: ref.watch(imapConnectProvider),
    drafts: ref.watch(draftRepositoryProvider),
    notes: ref.watch(noteRepositoryProvider),
    objects: ref.watch(mailObjectStoreProvider),
    legacyNotes: ref.watch(legacyNoteMigrationProvider),
    onObjectsSynced: (accountId) {
      // A regular sync cycle is an upload trigger of the reviews (#1380).
      ref.read(reviewUploadSchedulerProvider).synced(accountId);
      return ref
          .read(encryptedKeyServiceProvider)
          .afterSync(accountId, foreground: true);
    },
    onNewMail: dispatcher.dispatchForAccount,
  );
  ref.onDispose(manager.dispose);
  return manager;
});

/// UnifiedPush registration owned by the running app. Reads back to the
/// [AccountSyncManager] to trigger an immediate fetch on every push wake-up.
final unifiedPushServiceProvider = Provider<UnifiedPushService>((ref) {
  final service = UnifiedPushService(
    onPushKick: () => ref.read(syncManagerProvider).syncAll(),
  );
  ref.onDispose(service.dispose);
  return service;
});

/// Watches offline → online transitions so the outbox is drained as soon as
/// the device is back on the network (#353). Owned by the running app; a
/// missing platform channel just makes the reconnect kick a no-op.
final connectivityServiceProvider = Provider<ConnectivityService>((ref) {
  final service = ConnectivityService();
  ref.onDispose(service.dispose);
  return service;
});

/// Installs the subscription that turns each connectivity reconnect into an
/// immediate outbox flush: clears the per-row backoff (so rows currently
/// waiting on `nextAttemptAt` are eligible now) and kicks every account's
/// sync loop (which calls `flushOutbox` at the start of its next iteration).
///
/// Reading this provider from app startup installs the subscription; the
/// `onDispose` hook cancels it on shutdown.
final reconnectFlushProvider = Provider<StreamSubscription<void>>((ref) {
  final connectivity = ref.watch(connectivityServiceProvider);
  final outbox = ref.watch(outboxRepositoryProvider);
  final syncManager = ref.watch(syncManagerProvider);
  final httpClient = ref.watch(httpClientProvider);
  final sub = connectivity.onOnline.listen((_) async {
    // Drop any pooled connection that went stale while the device was offline
    // or mid-handoff, so the sync kicked below opens fresh sockets instead of
    // hanging on a dead keep-alive until it times out (issue #1012).
    if (httpClient is ResettableClient) httpClient.reset();
    await outbox.resetPendingBackoff();
    syncManager.syncAll();
  });
  ref.onDispose(sub.cancel);
  return sub;
});

/// Sends a queued message again once its retry time comes, also while the
/// sync loops wait in IDLE or push (#1331). Reading the provider installs
/// the schedule; it is started here, so an instance rebuilt after a
/// dependency changed keeps retrying.
final outboxRetrySchedulerProvider = Provider<OutboxRetryScheduler>((ref) {
  final emails = ref.watch(emailRepositoryProvider);
  final scheduler = OutboxRetryScheduler(
    outbox: ref.watch(outboxRepositoryProvider).observeAllOutbox(),
    drain: (accountId) => emails.sendNow(accountId),
    logger: ref.watch(appLoggerProvider),
  )..start();
  // A suspended laptop or a dozing phone delays the timer; re-arm it from
  // the wall clock when the app comes back.
  final lifecycle = AppLifecycleListener(onResume: scheduler.rearm);
  ref.onDispose(() {
    lifecycle.dispose();
    scheduler.dispose();
  });
  return scheduler;
});

final accountDiscoveryServiceProvider = Provider<AccountDiscoveryService>((
  ref,
) {
  return AccountDiscoveryServiceImpl(ref.watch(httpClientProvider));
});

final encryptedReportServiceProvider = Provider<EncryptedReportService>((ref) {
  return EncryptedReportService(ref.watch(httpClientProvider));
});

final imageShrinkServiceProvider = Provider<ImageShrinkService>((ref) {
  return const ImageShrinkService();
});

final sieveRepositoryProvider = Provider<SieveRepository>((ref) {
  return SieveRepository(
    ref.watch(accountRepositoryProvider),
    ref.watch(httpClientProvider),
  );
});

final localSieveRepositoryProvider = Provider<LocalSieveRepository>((ref) {
  return LocalSieveRepository(ref.watch(dbProvider));
});

final connectionTestServiceProvider = Provider<ConnectionTestService>((ref) {
  return ConnectionTestServiceImpl(
    ref.watch(httpClientProvider),
    imapConnect: ref.watch(imapConnectProvider),
    smtpConnect: ref.watch(smtpConnectProvider),
  );
});

final manageSieveProbeServiceProvider = Provider<ManageSieveProbeService>((
  ref,
) {
  return ManageSieveProbeService(ref.watch(accountRepositoryProvider));
});

final serverCapabilitiesServiceProvider =
    Provider<ServerCapabilitiesService>((ref) {
  return ServerCapabilitiesServiceImpl(
    ref.watch(httpClientProvider),
    imapConnect: ref.watch(imapConnectProvider),
  );
});

/// Live probe of the mail server's advertised capabilities for one account.
/// autoDispose so leaving the screen drops the result; invalidate to refresh.
final serverCapabilitiesProvider = FutureProvider.autoDispose
    .family<ServerCapabilities, String>((ref, accountId) async {
  final repo = ref.read(accountRepositoryProvider);
  final account = await repo.getAccount(accountId);
  if (account == null) throw Exception('Account not found');
  final password = await repo.getPassword(accountId);
  return ref.read(serverCapabilitiesServiceProvider).fetch(account, password);
});

final undoServiceProvider = NotifierProvider<UndoService, List<UndoAction>>(
  UndoService.new,
);

/// Streams every message in a thread (oldest first) across all folders of the
/// account, so Inbox, Sent and Archive copies form one conversation (#754).
/// Backs the reply tree in the mail detail view. Key is `(accountId, threadId)`.
final threadEmailsProvider = StreamProvider.autoDispose
    .family<List<Email>, (String, String)>((ref, key) {
  final (accountId, threadId) = key;
  return ref
      .watch(emailRepositoryProvider)
      .observeThreadAcrossFolders(accountId, threadId);
});

/// Loads email header + body and marks the email as seen.
/// Owned by [EmailDetailScreen]; decouples data loading from the widget tree.
final emailDetailProvider = AsyncNotifierProvider.autoDispose
    .family<EmailDetailNotifier, (Email?, EmailBody), String>(
  EmailDetailNotifier.new,
);

class EmailDetailNotifier extends AsyncNotifier<(Email?, EmailBody)> {
  EmailDetailNotifier(this._emailId);
  final String _emailId;

  /// Set once the user picked the read state on this screen (Mark as
  /// unread). The load must not mark the mail read after that (#1347).
  bool _readStateChosen = false;

  /// Marks the mail unread at the user's request. Wins over the mark-as-read
  /// that a still running load would queue when it finishes (#1347).
  Future<void> markUnread() {
    _readStateChosen = true;
    return ref.read(emailRepositoryProvider).setFlag(_emailId, seen: false);
  }

  @override
  Future<(Email?, EmailBody)> build() async {
    // Riverpod hands each build its own Ref, and only the latest one stays
    // mounted. Kept so an older build still loading after a Retry does not
    // mark read or prefetch a second time.
    final buildRef = ref;
    final repo = ref.read(emailRepositoryProvider);
    // Read before the await: the screen may be left meanwhile, and a
    // disposed ref can no longer be used to log the failure.
    final logger = ref.read(appLoggerProvider);
    final List<Object?> results;
    try {
      results = await Future.wait([
        repo.getEmail(_emailId),
        repo.getEmailBody(_emailId),
      ]);
    } catch (e, stack) {
      // A malformed body is now decoded best-effort inside getEmailBody, so a
      // throw here means something else failed (network, DB, …). Record it so
      // the dead detail screen isn't silent in the App Log / "Show Logs" (#579).
      unawaited(
        logger.error(
          'email.detail.load_failed',
          'Could not open message',
          emailId: _emailId,
          error: e,
          stack: stack,
        ),
      );
      rethrow;
    }
    var header = results[0] as Email?;
    // getEmailBody may backfill Reply-To/Bcc from the body's headers, after
    // the parallel getEmail read the row; re-read so this open shows it.
    if (header != null && (header.replyTo.isEmpty || header.bcc.isEmpty)) {
      header = await repo.getEmail(_emailId) ?? header;
    }
    final body = results[1] as EmailBody;
    // The screen was left (Back, Prev/Next) while the mail loaded: the user
    // never saw it, so it stays unread, and nothing is prefetched (#1347).
    // Same when a newer build (Retry) took over: that one does it.
    if (!buildRef.mounted) return (header, body);
    // Only mark as read on the false→true transition. Re-opening an
    // already-read message must not re-enqueue a flag change or re-log it (#644;
    // setFlag itself also short-circuits, this just avoids the round-trip).
    // "Mark as unread" tapped during the load wins over it (#1347).
    if (header?.isSeen == false && !_readStateChosen) {
      unawaited(repo.setFlag(_emailId, seen: true));
    }
    if (header != null) {
      unawaited(_prefetchNextEmailBody(repo, header));
    }
    return (header, body);
  }

  Future<void> _prefetchNextEmailBody(
    EmailRepository repo,
    Email header,
  ) async {
    // Prefetch is purely opportunistic — swallow any failure (malformed body
    // decode, network, DB) so a background prefetch cannot tear the app down
    // via the runZonedGuarded → CrashScreen path (see #232). The specific
    // trigger from #232 is fixed upstream in Enough-Software/enough_mail#283;
    // once released we still keep this guard for network/DB failures.
    try {
      final action = await storedAfterMailViewAction(
        ref.read(userPreferencesRepositoryProvider),
      );
      if (action != AfterMailViewAction.nextMessage) return;

      // Restrict to threads in the current mailbox so a stray thread from
      // another folder (e.g. Junk) does not cause us to prefetch — and later
      // navigate to — a mail that isn't the actual next inbox message (#293).
      final threads = (await repo
              .observeThreads(header.accountId, header.mailboxPath)
              .first)
          .where((t) => t.mailboxPath == header.mailboxPath)
          .toList();
      final currentIndex = threads.indexWhere(
        (t) => t.emailIds.contains(_emailId),
      );
      if (currentIndex < 0 || currentIndex + 1 >= threads.length) return;

      final nextId = threads[currentIndex + 1].latestEmailId;
      // Tag the background prefetch so its App Log entry is distinguishable
      // from the foreground open that later reads the same body from cache
      // (#642). Only the concrete repository carries the [prefetch] flag.
      if (repo is EmailRepositoryImpl) {
        await repo.getEmailBody(nextId, prefetch: true);
      } else {
        await repo.getEmailBody(nextId);
      }
    } catch (e, st) {
      log('prefetch next email body failed', error: e, stackTrace: st);
    }
  }
}

final allAccountsProvider = StreamProvider<List<model.Account>>((ref) {
  return ref.watch(accountRepositoryProvider).observeAccounts();
});

final accountByIdProvider =
    StreamProvider.autoDispose.family<model.Account?, String>((ref, accountId) {
  return ref.watch(accountRepositoryProvider).observeAccounts().map(
        (accounts) => accounts.cast<model.Account?>().firstWhere(
              (a) => a?.id == accountId,
              orElse: () => null,
            ),
      );
});

final accountConnectionStatusProvider =
    FutureProvider.autoDispose.family<void, String>((ref, accountId) async {
  final repo = ref.read(accountRepositoryProvider);
  final account = await repo.getAccount(accountId);
  if (account == null) throw Exception('Account not found');
  final password = await repo.getPassword(accountId);
  await ref
      .read(connectionTestServiceProvider)
      .testConnection(account, password);
});

final userPreferencesRepositoryProvider = Provider<UserPreferencesRepository>((
  ref,
) {
  return UserPreferencesRepositoryImpl(ref.watch(dbProvider));
});

/// The stored "after mail action" preference. Use this rather than
/// `ref.read(userPreferencesProvider).value` outside a build: that provider is
/// autoDispose, and when nothing watches it (opened from the combined inbox or
/// search) the read finds no value yet and the default silently wins.
Future<AfterMailViewAction> storedAfterMailViewAction(
  UserPreferencesRepository repo,
) async =>
    (await repo.observePreferences().first).afterMailViewAction;

/// In-process body prefetch for platforms without WorkManager (desktop).
/// Follows the stored prefetch preference and runs the same
/// [BodyCacheService] pass as the Android WorkManager task, at most hourly.
/// Unlike the WorkManager task (one batch of 20 per run) a desktop run keeps
/// going for up to [_desktopPrefetchMaxBatches] batches while it makes
/// progress, with a short pause between fetches so the UI stays responsive.
/// Reading the provider and calling `start()` installs the schedule.
final desktopPrefetchSchedulerProvider = Provider<DesktopPrefetchScheduler>((
  ref,
) {
  // One service for the app's lifetime so it remembers recently failed
  // messages across runs.
  final service = BodyCacheService(
    ref.watch(dbProvider),
    ref.watch(accountRepositoryProvider),
    imapConnect: ref.watch(imapConnectProvider),
    appLogger: ref.watch(appLoggerProvider),
  );
  final scheduler = DesktopPrefetchScheduler(
    modes: ref
        .watch(userPreferencesRepositoryProvider)
        .observePreferences()
        .map((p) => p.prefetchMode),
    runPrefetch: () async {
      await service.run(
        maxBatches: _desktopPrefetchMaxBatches,
        pauseBetweenFetches: const Duration(milliseconds: 200),
      );
    },
  );
  ref.onDispose(scheduler.dispose);
  return scheduler;
});

const _desktopPrefetchMaxBatches = 10;

/// Trims `app_logs` and `sync_logs` at launch and periodically while the app
/// runs. Reading the provider and calling `start()` installs the schedule.
final logRetentionSchedulerProvider = Provider<LogRetentionScheduler>((ref) {
  final appLogs = ref.watch(appLogRepositoryProvider);
  final syncLogs = ref.watch(syncLogRepositoryProvider);
  final scheduler = LogRetentionScheduler(
    trim: () async {
      await appLogs.trim();
      await syncLogs.trim();
    },
  );
  ref.onDispose(scheduler.dispose);
  return scheduler;
});

final userPreferencesProvider = StreamProvider.autoDispose<UserPreferences>((
  ref,
) {
  return ref.watch(userPreferencesRepositoryProvider).observePreferences();
});

final trustedImageSendersProvider =
    StreamProvider.autoDispose<List<String>>((ref) {
  return ref
      .watch(userPreferencesRepositoryProvider)
      .observeTrustedImageSenders();
});

final noteRepositoryImplProvider = Provider<NoteRepositoryImpl>((ref) {
  return NoteRepositoryImpl(
    ref.watch(dbProvider),
    ref.watch(accountRepositoryProvider),
    imapConnect: ref.watch(imapConnectProvider),
    appLogger: ref.watch(appLoggerProvider),
    notesMode: (accountId) =>
        ref.read(encryptedKeyServiceProvider).notesMode(accountId),
  );
});

final noteRepositoryProvider = Provider<NoteRepository>(
  (ref) => ref.watch(noteRepositoryImplProvider),
);

/// Moves the legacy plaintext notes of encrypted accounts into entries
/// (#1375); run by the foreground sync.
final legacyNoteMigrationProvider = Provider<LegacyNoteMigration>(
  (ref) => LegacyNoteMigrator(
    ref.watch(dbProvider),
    ref.watch(mailObjectStoreProvider),
    ref.watch(noteRepositoryImplProvider),
    notesMode: (accountId) =>
        ref.read(encryptedKeyServiceProvider).notesMode(accountId),
    appLogger: ref.watch(appLoggerProvider),
  ),
);

/// The synced legacy notes of an account waiting for the user's
/// confirmation to move into entries (#1375); 0 once confirmed.
final legacyNotesAwaitingConfirmationProvider =
    StreamProvider.autoDispose.family<int, String>(
  (ref, accountId) => ref
      .watch(legacyNoteMigrationProvider)
      .watchAwaitingConfirmation(accountId),
);

/// How notes on the mails of an account work (#1375); null while not known
/// yet.
final notesModeProvider =
    Provider.autoDispose.family<NotesMode?, String>((ref, accountId) {
  final status = ref.watch(personalDataStatusProvider(accountId)).value;
  return status == null ? null : notesModeOf(status);
});

/// The unlocked keys of this device, shared by the object store and the
/// key lifecycle (#1366).
final keyRingProvider = Provider<KeyRing>((ref) => KeyRing());

/// The encrypted-object store (#1370 IMAP, #1371 JMAP). Opens and writes
/// with the keys the key lifecycle put into the [keyRingProvider] (#1366);
/// without them rows stay unopened and writes throw `NoWriteKeyException`.
final mailObjectStoreProvider = Provider<MailObjectStore>((ref) {
  final ring = ref.watch(keyRingProvider);
  final db = ref.watch(dbProvider);
  final accounts = ref.watch(accountRepositoryProvider);
  final mailboxes = ref.watch(mailboxRepositoryProvider);
  final storage = ref.watch(secureStorageProvider);
  final appLogger = ref.watch(appLoggerProvider);
  return buildMailObjectStore(
    db,
    accounts,
    mailboxes,
    storage,
    ring: ring,
    imapConnect: ref.watch(imapConnectProvider),
    httpClient: ref.watch(httpClientProvider),
    appLogger: appLogger,
  );
});

/// The entries of the encrypted personal data (#1373).
final entryRepositoryProvider = Provider<EntryRepository>(
  (ref) => EntryRepositoryImpl(
    ref.watch(dbProvider),
    ref.watch(mailObjectStoreProvider),
  ),
);

/// The entries of an account, newest first, filtered by a search query
/// (empty: all).
final entriesProvider = StreamProvider.autoDispose
    .family<List<Entry>, (String accountId, String query)>((ref, args) {
  final (accountId, query) = args;
  return ref
      .watch(entryRepositoryProvider)
      .observeEntries(accountId, query: query);
});

/// The journal entries of an account, newest day first (#1358).
final journalProvider = StreamProvider.autoDispose.family<List<Entry>, String>(
  (ref, accountId) =>
      ref.watch(entryRepositoryProvider).observeJournal(accountId),
);

/// Today as a local date; overridden in tests.
final todayProvider = Provider<DateTime Function()>((ref) => DateTime.now);

/// The ids of the accounts whose personal data is unlocked on this device
/// (#1357), in account order.
final unlockedPersonalDataAccountsProvider =
    FutureProvider.autoDispose<List<String>>((ref) async {
  final accounts = await ref.watch(allAccountsProvider.future);
  final unlocked = <String>[];
  for (final a in accounts) {
    final status = await ref.watch(personalDataStatusProvider(a.id).future);
    if (status == PersonalDataStatus.unlocked ||
        status == PersonalDataStatus.foreignKeyWarning) {
      unlocked.add(a.id);
    }
  }
  return unlocked;
});

/// The todos of every unlocked account matching a filter on a day
/// (`YYYY-MM-DD`), see `EntryRepository.observeTodos` (#1357).
final todosProvider = StreamProvider.autoDispose
    .family<List<Entry>, (TodoFilter filter, String today)>((ref, args) async* {
  final (filter, today) = args;
  final repo = ref.watch(entryRepositoryProvider);
  final accountIds =
      await ref.watch(unlockedPersonalDataAccountsProvider.future);
  yield* repo.observeTodos(
    accountIds: accountIds.toSet(),
    filter: filter,
    today: today,
  );
});

/// The encrypted objects of an account in conflict, any kind (#1374).
final conflictsProvider =
    StreamProvider.autoDispose.family<List<ConflictItem>, String>(
  (ref, accountId) =>
      ref.watch(mailObjectStoreProvider).observeConflicts(accountId),
);

/// One encrypted object with its opened versions, or null (#1374).
final conflictItemProvider = FutureProvider.autoDispose
    .family<MailObjectItem?, (String accountId, String itemHmac)>((ref, args) {
  final (accountId, itemHmac) = args;
  return ref.watch(mailObjectStoreProvider).item(accountId, itemHmac);
});

/// The flash cards and decks of the encrypted personal data (#1379); a new
/// deck gets its collection key from the key lifecycle.
final cardRepositoryProvider = Provider<CardRepository>(
  (ref) => CardRepositoryImpl(
    ref.watch(dbProvider),
    ref.watch(mailObjectStoreProvider),
    ensureCollection: (accountId, collectionId) => ref
        .read(encryptedKeyServiceProvider)
        .ensureCollection(accountId, collectionId),
  ),
);

/// Imports Anki `.apkg` and CSV files into the decks (#1383).
final cardImporterProvider = Provider<CardImporter>(
  (ref) => CardImporterImpl(
    ref.watch(cardRepositoryProvider),
    ref.watch(mailObjectBlobStoreProvider),
    ReviewImporter(ref.watch(dbProvider), ref.watch(mailObjectLogProvider)),
    appLogger: ref.watch(appLoggerProvider),
  ),
);

/// The decks of an account, by name.
final decksProvider =
    StreamProvider.autoDispose.family<List<Deck>, String>((ref, accountId) {
  return ref.watch(cardRepositoryProvider).observeDecks(accountId);
});

/// A file picked for a card import: its name and bytes.
typedef PickedImportFile = ({String name, Uint8List bytes});

/// Opens the platform file picker for an `.apkg` or `.csv`; null when the
/// user cancels. A provider so widget tests can pick without a platform.
final pickImportFileProvider = Provider<Future<PickedImportFile?> Function()>(
  (ref) => () async {
    final result = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['apkg', 'csv'],
    );
    final file = result?.files.firstOrNull;
    if (file == null) return null;
    return (name: file.name, bytes: await file.readAsBytes());
  },
);

/// The deck a card was last added to, per account; in memory only.
final lastCardDeckProvider = Provider<Map<String, String>>((ref) => {});

/// What is left to study per deck of an account (#1381). Recomputed every
/// minute, so learning cards show up once they are due.
final deckCountsProvider = StreamProvider.autoDispose
    .family<Map<String, DeckCounts>, String>((ref, accountId) {
  final timer = Timer(const Duration(minutes: 1), ref.invalidateSelf);
  ref.onDispose(timer.cancel);
  final now = ref.watch(todayProvider)();
  return ref
      .watch(reviewRepositoryProvider)
      .observeDeckCounts(accountId, now.millisecondsSinceEpoch);
});

/// The cards of a deck that are not deleted.
final deckCardsProvider = StreamProvider.autoDispose
    .family<List<FlashCard>, (String accountId, String deckId)>((ref, args) {
  final (accountId, deckId) = args;
  return ref.watch(cardRepositoryProvider).observeCards(accountId, deckId);
});

/// Log segments and packs of the encrypted-object store (#1372).
final mailObjectLogProvider = Provider<MailObjectLog>(
  (ref) => MailObjectLog(
    ref.watch(dbProvider),
    ref.watch(mailObjectStoreProvider),
  ),
);

/// Blobs (images) of the encrypted-object store and their decrypted cache
/// (#1372).
final mailObjectBlobStoreProvider = Provider<MailObjectBlobStore>(
  (ref) => MailObjectBlobStore(
    ref.watch(dbProvider),
    ref.watch(mailObjectStoreProvider),
  ),
);

/// The plaintext export of the entries of an account (#1356).
final entryExportServiceProvider = Provider<EntryExportService>(
  (ref) => EntryExportServiceImpl(
    ref.watch(entryRepositoryProvider),
    ref.watch(mailObjectStoreProvider),
    ref.watch(mailObjectBlobStoreProvider),
  ),
);

/// The per-device state docs of the encrypted-object store (#1372).
final deviceStateStoreProvider = Provider<DeviceStateStore>(
  (ref) => DeviceStateStore(
    ref.watch(dbProvider),
    ref.watch(mailObjectStoreProvider),
  ),
);

/// The schedule cache of the flash card reviews (#1380).
final cardScheduleWriterProvider = Provider<CardScheduleWriter>(
  (ref) => CardScheduleWriter(
    ref.watch(dbProvider),
    appLogger: ref.watch(appLoggerProvider),
  ),
);

/// Replays the reviews of the decks whose params (device state) change
/// (#1380). Reading the provider installs the watch.
final reviewParamsWatchProvider = Provider<StreamSubscription<void>>((ref) {
  final sub = ref.watch(cardScheduleWriterProvider).watchParams();
  ref.onDispose(sub.cancel);
  return sub;
});

/// Writes the pending reviews as log segments (#1380).
final reviewUploaderProvider = Provider<ReviewUploader>(
  (ref) => ReviewUploader(
    ref.watch(dbProvider),
    ref.watch(mailObjectLogProvider),
  ),
);

/// Compacts the review log after each flush (#1382).
final reviewCompactorProvider = Provider<ReviewCompactor>(
  (ref) => ReviewCompactor(ref.watch(mailObjectLogProvider)),
);

/// When the pending reviews are written for upload (#1380): app to the
/// background, session end, 5 min idle, 300 pending, a sync cycle; each
/// flush is followed by a compaction when due (#1382).
final reviewUploadSchedulerProvider = Provider<ReviewUploadScheduler>((ref) {
  final uploader = ref.watch(reviewUploaderProvider);
  final compactor = ref.watch(reviewCompactorProvider);
  final scheduler = ReviewUploadScheduler(
    flush: uploader.flush,
    pendingAccounts: uploader.pendingAccounts,
    compact: compactor.maybeCompact,
    appLogger: ref.watch(appLoggerProvider),
  );
  void paused() => unawaited(scheduler.appPaused());
  final lifecycle = AppLifecycleListener(onPause: paused, onHide: paused);
  ref.onDispose(() {
    lifecycle.dispose();
    scheduler.dispose();
  });
  return scheduler;
});

/// The flash card reviews and their schedules (#1380).
final reviewRepositoryProvider = Provider<ReviewRepository>(
  (ref) => ReviewRepositoryImpl(
    ref.watch(dbProvider),
    ref.watch(mailObjectStoreProvider),
    deviceState: ref.watch(deviceStateStoreProvider),
    schedules: ref.watch(cardScheduleWriterProvider),
    uploads: ref.watch(reviewUploadSchedulerProvider),
  ),
);

/// Key mail, key-creation race and unlock of the encrypted personal data
/// (#1366). Opt-in per account: nothing happens until a key exists.
final encryptedKeyServiceProvider = Provider<EncryptedKeyService>((ref) {
  final mailboxes = ref.watch(mailboxRepositoryProvider);
  final service = EncryptedKeyService(
    db: ref.watch(dbProvider),
    store: ref.watch(mailObjectStoreProvider),
    keys: AccountKeyStore(ref.watch(secureStorageProvider)),
    ring: ref.watch(keyRingProvider),
    listFolders: (accountId) => mailboxes.syncMailboxes(accountId),
    shareKeys: ref.watch(shareKeyRepositoryProvider),
    findAccount: ref.watch(accountRepositoryProvider).getAccount,
    appLogger: ref.watch(appLoggerProvider),
    prf: !kIsWeb && Platform.isAndroid
        ? const CredentialManagerPrfProvider()
        : null,
  );
  ref.onDispose(service.dispose);
  return service;
});

/// The key status of one account for the personal-data screen.
final personalDataStatusProvider = StreamProvider.autoDispose
    .family<PersonalDataStatus, String>((ref, accountId) {
  return ref.watch(encryptedKeyServiceProvider).watchStatus(accountId);
});

final installedVersionsProvider = FutureProvider<Map<String, DateTime>>((ref) {
  return ref.watch(dbProvider).loadInstalledVersions();
});

/// UI-facing view of a locally recorded bug report (no data-layer type crosses
/// the ui boundary). Newest first.
typedef BugReportInfo = ({
  String issueUrl,
  int? issueNumber,
  DateTime createdAt
});

final bugReportsProvider = FutureProvider<List<BugReportInfo>>((ref) async {
  final rows = await ref.watch(dbProvider).loadBugReports();
  return [
    for (final r in rows)
      (
        issueUrl: r.issueUrl,
        issueNumber: r.issueNumber,
        createdAt: r.createdAt
      ),
  ];
});

/// Value-comparable set of the message IDs whose notes feed one conversation,
/// used as the `.select` key for [conversationNotesProvider].
///
/// Riverpod compares `.select` values with `==`, and Dart collections compare
/// by identity, so watching a raw `Set`/`List` would re-fire on every emit. The
/// IDs are deduped and sorted so equal membership always produces an equal key
/// regardless of source order.
class _ConversationNoteIds {
  _ConversationNoteIds(Iterable<String> ids)
      : ids = List<String>.unmodifiable(ids.toSet().toList()..sort());

  final List<String> ids;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! _ConversationNoteIds || ids.length != other.ids.length) {
      return false;
    }
    for (var i = 0; i < ids.length; i++) {
      if (ids[i] != other.ids[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(ids);
}

/// Notes of every mail in the conversation of one email, so a note added to
/// the Sent copy shows up when reading the reply (#870). Key is
/// `(accountId, messageId, threadId)`; without a thread only the mail's own
/// notes are returned. For an encrypted account the entries linked to those
/// mails show too, next to the legacy notes not migrated yet (#1375).
final conversationNotesProvider = StreamProvider.autoDispose
    .family<List<LinkedNote>, (String, String, String?)>((ref, key) {
  final (accountId, messageId, threadId) = key;
  final ids = threadId == null
      ? [messageId]
      : _conversationNoteIds(ref, accountId, messageId, threadId);
  final notes =
      ref.watch(noteRepositoryProvider).observeNotesForMessages(accountId, ids);
  // Only a switch between legacy and encrypted resubscribes, not the mode
  // becoming known (#1056).
  final withEntries = ref.watch(
    notesModeProvider(accountId).select(
      (m) => m == NotesMode.entries || m == NotesMode.locked,
    ),
  );
  if (!withEntries) {
    return notes.map((list) => [for (final n in list) linkedNoteOf(n)]);
  }
  final entries = ref
      .watch(entryRepositoryProvider)
      .observeEntriesForMessages(accountId, ids);
  return combineLatest(entries, notes, (e, n) => (e, n)).asyncMap(
    (both) => mergeLinkedNotes(messageId, ids, both.$1, both.$2),
  );
});

List<String> _conversationNoteIds(
  Ref ref,
  String accountId,
  String messageId,
  String threadId,
) {
  // threadEmailsProvider is a drift .watch() that re-emits a fresh list on
  // every write to the emails table — constant while a sync runs. Only the
  // *set* of message IDs feeds the notes query, so select a value-comparable
  // key: the provider then resubscribes (and re-queries) only when thread
  // membership actually changes, not on every re-emit (#1056).
  final idSet = ref.watch(
    threadEmailsProvider((accountId, threadId)).select(
      (async) => _ConversationNoteIds([
        messageId,
        for (final e in (async.value ?? const <Email>[]))
          if (e.messageId != null) e.messageId!,
      ]),
    ),
  );
  return idSet.ids;
}
