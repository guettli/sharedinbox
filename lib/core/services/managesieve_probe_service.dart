import 'package:sharedinbox/core/models/account.dart';
import 'package:sharedinbox/core/repositories/account_repository.dart';
import 'package:sharedinbox/core/utils/logger.dart';
import 'package:sharedinbox/data/imap/managesieve_client.dart';

/// Returns true if the endpoint accepts a ManageSieve handshake.
typedef ManageSieveProbeFn = Future<bool> Function({
  required String host,
  required int port,
  required bool useTls,
});

Future<bool> _defaultManageSieveProbe({
  required String host,
  required int port,
  required bool useTls,
}) async {
  try {
    final client = await ManageSieveClient.connect(
      host: host,
      port: port,
      useTls: useTls,
    );
    try {
      await client.logout();
    } catch (_) {
      /* best-effort */
    }
    return true;
  } catch (e) {
    log('ManageSieve probe failed for $host:$port — $e');
    return false;
  }
}

/// Probes whether [account]'s configured ManageSieve endpoint accepts a TCP
/// + STARTTLS handshake, and persists the result on the account row.
///
/// Runs after account add / edit so the IMAP/SMTP form can omit Sieve fields
/// for the common case (port 4190 on the IMAP host). The result drives whether
/// the "Remote email filters" menu item is shown for this account.
class ManageSieveProbeService {
  ManageSieveProbeService(
    this._accounts, {
    ManageSieveProbeFn probeFn = _defaultManageSieveProbe,
  }) : _probeFn = probeFn;

  final AccountRepository _accounts;
  final ManageSieveProbeFn _probeFn;

  Future<void> probe(Account account) async {
    if (account.type != AccountType.imap) return;
    final target = _sieveTarget(account);
    final (host, port, useTls) = target;
    if (host.isEmpty) return;
    final available = await _probeFn(host: host, port: port, useTls: useTls);
    if (account.manageSieveAvailable == available) return;
    // Write onto the account as it is now, not onto [account]: the probe
    // took a while, and a field-by-field copy of the snapshot dropped
    // `signature` and `notificationsEnabled` (#1440) and would undo any edit
    // saved meanwhile.
    final current = await _accounts.getAccount(account.id);
    if (current == null) return;
    // The result belongs to the server probed; if the Sieve settings changed
    // meanwhile, the probe that change started writes its own.
    if (_sieveTarget(current) != target) return;
    if (current.manageSieveAvailable == available) return;
    await _accounts.updateAccount(
      current.copyWith(manageSieveAvailable: available),
    );
  }

  /// The server [probe] talks to for [a]: host, port, TLS.
  static (String, int, bool) _sieveTarget(Account a) => (
        a.manageSieveHost.trim().isNotEmpty
            ? a.manageSieveHost.trim()
            : a.imapHost,
        a.manageSievePort,
        a.manageSieveSsl,
      );
}
