class MailboxSyncStats {
  const MailboxSyncStats({
    required this.mailboxPath,
    this.mailboxName,
    this.mailboxDisplayPath,
    required this.fetched,
    required this.skipped,
    required this.bytesTransferred,
    this.duration,
    this.error,
  });

  // Stable identifier: folder path for IMAP, opaque JMAP mailbox id for JMAP.
  final String mailboxPath;
  // Human-readable display name; null for pre-v44 rows (renderer falls back
  // to mailboxPath).
  final String? mailboxName;
  // Hierarchical, human-readable path (e.g. "Archive/2026"), so the app log
  // and the sync report name folders by their long path rather than the
  // opaque JMAP id — and two folders with the same leaf name ("Drafts" and
  // "[Gmail]/Drafts") stay apart. Persisted since schema v90; null for older
  // rows.
  final String? mailboxDisplayPath;
  final int fetched;
  final int skipped;
  final int bytesTransferred;
  final Duration? duration;
  // Why the folder failed in this cycle; null when it synced. Failed folders
  // are listed too, so the table accounts for every folder the cycle tried.
  final String? error;

  bool get failed => error != null;

  /// The name the report shows: the long path when known, else the leaf
  /// name, else the raw (possibly opaque JMAP) path.
  String get label => mailboxDisplayPath ?? mailboxName ?? mailboxPath;
}

/// How long a run of sync cycles that could not reach the server (DNS,
/// connect: the phone is offline, dozing or switching networks) is logged
/// as `offline` before it counts as an `error`, which shows the sync-error
/// banner. With the sync backoff (5 s doubling to 15 min) the first `error`
/// is logged some 30-45 minutes into an outage.
const offlineGracePeriod = Duration(minutes: 30);

/// A pause between two logged cycles longer than this (the longest sync
/// backoff is 15 min) means the sync loop did not run in between, e.g. the
/// phone slept: the run of offline cycles starts over, so a failure right
/// after a night in Doze is not an error at once.
const offlineStreakGap = Duration(minutes: 20);

class SyncLogEntry {
  const SyncLogEntry({
    required this.id,
    required this.result,
    this.errorMessage,
    this.stackTrace,
    this.isPermanent = false,
    required this.protocol,
    required this.emailsFetched,
    required this.emailsSkipped,
    required this.mailboxesSynced,
    required this.pendingFlushed,
    required this.bytesTransferred,
    required this.startedAt,
    required this.finishedAt,
    this.mailboxStats = const [],
    this.protocolLog,
  });

  final int id;

  /// 'ok', 'error', or 'offline': the server could not be reached
  /// ([SyncLogRepository.log]'s `offline`), and not for
  /// [offlineGracePeriod] yet.
  final String result;
  final String? errorMessage;
  final String? stackTrace;
  final bool isPermanent;
  final String protocol; // 'imap' or 'jmap'
  final int emailsFetched;
  final int emailsSkipped;
  final int mailboxesSynced;
  final int pendingFlushed;
  final int bytesTransferred;
  final DateTime startedAt;
  final DateTime finishedAt;
  final List<MailboxSyncStats> mailboxStats;
  final String? protocolLog;

  Duration get duration => finishedAt.difference(startedAt);
  bool get isOk => result == 'ok';
  bool get isOffline => result == 'offline';
}

abstract class SyncLogRepository {
  /// Inserts a sync-cycle audit row and returns its id so callers (e.g. the
  /// application logger) can correlate other rows back to this sync cycle.
  /// Implementations that swallow inserts (NoOp / failure) may return 0.
  ///
  /// With [offline] (only with `success: false`), the cycle could not reach
  /// the server: it is logged as `offline` while the account's run of
  /// failed cycles (since its last `ok`, without a pause longer than
  /// [offlineStreakGap]) is younger than [offlineGracePeriod], else as
  /// `error`.
  Future<int> log({
    required String accountId,
    required bool success,
    String? errorMessage,
    String? stackTrace,
    bool isPermanent = false,
    bool offline = false,
    required String protocol,
    required int emailsFetched,
    required int emailsSkipped,
    required int mailboxesSynced,
    required int pendingFlushed,
    required int bytesTransferred,
    required DateTime startedAt,
    required DateTime finishedAt,
    List<MailboxSyncStats> mailboxStats = const [],
    String? protocolLog,
  });

  Stream<List<SyncLogEntry>> observeSyncLogs(String accountId);

  /// Emits the error message of the most recent sync attempt for [accountId],
  /// or null when the last sync succeeded, was `offline` (not an error
  /// yet), or no syncs have run yet.
  Stream<String?> observeLastError(String accountId);

  /// Removes sync logs (and their per-mailbox rows) older than [maxAge] or
  /// beyond the newest [maxPerAccount] of their account. The newest log of
  /// each account is always kept. Idempotent — safe to call any time; errors
  /// (e.g. a closed database) are thrown to the caller.
  ///
  /// An account polling every 30 s (the JMAP no-push fallback) logs ~2900
  /// cycles a day, so for busy accounts [maxPerAccount] (about 8 h of
  /// history at that rate) is the binding limit; [maxAge] matters for
  /// accounts that sync rarely (IMAP IDLE, JMAP push) or not at all.
  Future<void> trim({
    int maxPerAccount = 1000,
    Duration maxAge = const Duration(days: 14),
  });
}

class NoOpSyncLogRepository implements SyncLogRepository {
  const NoOpSyncLogRepository();

  @override
  Future<int> log({
    required String accountId,
    required bool success,
    String? errorMessage,
    String? stackTrace,
    bool isPermanent = false,
    bool offline = false,
    required String protocol,
    required int emailsFetched,
    required int emailsSkipped,
    required int mailboxesSynced,
    required int pendingFlushed,
    required int bytesTransferred,
    required DateTime startedAt,
    required DateTime finishedAt,
    List<MailboxSyncStats> mailboxStats = const [],
    String? protocolLog,
  }) async =>
      0;

  @override
  Stream<List<SyncLogEntry>> observeSyncLogs(String accountId) =>
      Stream.value([]);

  @override
  Stream<String?> observeLastError(String accountId) => Stream.value(null);

  @override
  Future<void> trim({
    int maxPerAccount = 1000,
    Duration maxAge = const Duration(days: 14),
  }) async {}
}
