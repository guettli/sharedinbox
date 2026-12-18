import 'package:sharedinbox/core/repositories/sync_log_repository.dart';

/// [SyncLogRepository] stand-in that records which account each logged sync
/// was for, whether it succeeded and what error text it stored, shared by the sync-manager and
/// reliability-runner suites instead of each restating the interface (jscpd
/// duplication gate). [SyncLogRepository.log] is taken through
/// [noSuchMethod], so its long signature is not copied here either.
class FakeSyncLogRepository implements SyncLogRepository {
  /// Every [log] call, in order.
  final records = <({
    String accountId,
    bool success,
    String? errorMessage,
    String? stackTrace,
    bool offline,
  })>[];

  /// `success` of every [log] call, in order.
  List<bool> get logs => [for (final r in records) r.success];

  int _nextId = 1;

  static const _noOp = NoOpSyncLogRepository();

  @override
  Stream<List<SyncLogEntry>> observeSyncLogs(String accountId) =>
      _noOp.observeSyncLogs(accountId);

  @override
  Stream<String?> observeLastError(String accountId) =>
      _noOp.observeLastError(accountId);

  @override
  Future<void> trim({
    int maxPerAccount = 1000,
    Duration maxAge = const Duration(days: 14),
  }) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName != #log) return super.noSuchMethod(invocation);
    final args = invocation.namedArguments;
    records.add(
      (
        accountId: args[#accountId] as String,
        success: args[#success] as bool,
        errorMessage: args[#errorMessage] as String?,
        stackTrace: args[#stackTrace] as String?,
        offline: args[#offline] as bool? ?? false,
      ),
    );
    return Future<int>.value(_nextId++);
  }
}
