import 'dart:async';
import 'dart:convert';
import 'dart:math' show max;

import 'package:drift/drift.dart';
import 'package:enough_mail/enough_mail.dart' as imap;
import 'package:http/http.dart' as http;

import 'package:sharedinbox/core/models/account.dart' as account_model;
import 'package:sharedinbox/core/models/mailbox.dart' as model;
import 'package:sharedinbox/core/repositories/account_repository.dart';
import 'package:sharedinbox/core/repositories/mailbox_repository.dart';
import 'package:sharedinbox/core/services/app_logger.dart';
import 'package:sharedinbox/core/sync/account_comparison.dart'
    show AccountComparison;
import 'package:sharedinbox/core/utils/logger.dart';
import 'package:sharedinbox/data/db/database.dart';
import 'package:sharedinbox/data/db/mailbox_fold.dart';
import 'package:sharedinbox/data/imap/imap_client_factory.dart';
import 'package:sharedinbox/data/imap/imap_errors.dart';
import 'package:sharedinbox/data/imap/imap_namespace.dart';
import 'package:sharedinbox/data/imap/mail_object_folders.dart';
import 'package:sharedinbox/data/imap/mailbox_id_status.dart';
import 'package:sharedinbox/data/imap/mailbox_path_codec.dart';
import 'package:sharedinbox/data/imap/message_id_search.dart';
import 'package:sharedinbox/data/jmap/jmap_client.dart';
import 'package:sharedinbox/data/repositories/email_state_writer.dart';
import 'package:sharedinbox/data/repositories/mailbox_merge.dart';
import 'package:sharedinbox/data/repositories/mailbox_state_writer.dart';
import 'package:sharedinbox/data/repositories/thread_aggregate.dart';

/// The mailboxes (`m.*`, filtered and ordered by [where]) with the change
/// in their unread and total counts that the stored server counts
/// (`unread_count`, `total_count`, read at `unread_seq`) do not reflect
/// yet, as `unread_delta` and `total_delta` (SYNC-REDESIGN.md §7).
///
/// Over the rows with a change that is queued, being sent, stuck, parked
/// or a counterpart's shadow, or acked after the count was read
/// (`ack_seq > m.unread_seq`): the rows the app shows in `m` minus the
/// rows the server had in `m` when it counted (the unread ones for the
/// unread count). This covers read/unread changes, and moves, deletes and
/// snoozes, each once; a change the count already reflects is not counted
/// again, so the number does not flicker back. Virtual rows (no server
/// copy) are left out: the server's counts never had them.
///
/// The server's state when it counted ([_srvSeenAtCountSql],
/// [_srvPathAtCountSql]) is not always `srv_*`: an acked read/unread
/// change waits for a read of the mail to confirm it (#1333), and an acked
/// move or delete has written its new location already. An acked op keeps
/// what a count read before its ack needs of an older acked op it dropped
/// (`countPrev`, `EmailStateWriter.ack`).
///
/// One pass, grouped per folder and joined to the folders (not one scan
/// per folder): the rows with a change some folder's count may not reflect
/// (a row whose acked changes are older than every folder's count is
/// skipped at once), as shown and as the server had them; the folders a
/// location op acked after a count took a mail from come from those ops.
/// Every lookup is one probe of `pending_changes_resource_state` or the
/// `emails` primary key.
///
/// Limits: a row read again after the count (its change confirmed and
/// dropped) adds nothing any more, so until the next count read the folder
/// shows the older server count; a count read before a mail arrived can
/// make a sum negative ([MailboxRepositoryImpl] shows 0 and logs it); an
/// op keeps one dropped older op, not a chain of them (three acked changes
/// of one mail before a read of it can be off by one).
///
/// [oneAccount]: `?1` is the account the folders of [where] belong to, and
/// only its changes are read.
String mailboxesWithCountDeltasSql(String where, {bool oneAccount = false}) {
  final account = oneAccount ? 'AND o.account_id = ?1 ' : '';
  final queued = _queuedRowsSql(oneAccount: oneAccount);
  return 'WITH c AS ('
      // As the app shows the row.
      'SELECT m.id AS mid, 1 AS n, e.is_seen = 0 AS u FROM emails e '
      'JOIN mailboxes m ON m.account_id = e.account_id '
      'AND m.path = e.mailbox_path '
      'WHERE e.id IN ($queued) AND e.is_local = 0 '
      'AND $_unreflectedSql '
      'UNION ALL '
      // As the server had it, in the folder it has it in now.
      'SELECT m.id, -1, $_srvSeenAtCountSql = 0 FROM emails e '
      'JOIN mailboxes m ON m.account_id = e.account_id '
      'AND m.path = e.srv_mailbox_path '
      'WHERE e.id IN ($queued) AND e.is_local = 0 '
      'AND $_unreflectedSql AND $_srvPathAtCountSql = m.path '
      'UNION ALL '
      // As the server had it, in a folder an op acked after the count took
      // it from.
      'SELECT m.id, -1, $_srvSeenAtCountSql = 0 FROM ('
      'SELECT o.resource_id AS id, $_opSourceSql AS src '
      'FROM pending_changes o '
      "WHERE o.state = 'acked' AND o.change_type IN $_locationOpTypesSql "
      '$account'
      'UNION '
      r"SELECT o.resource_id, json_extract(o.payload, '$.countPrev.path') "
      'FROM pending_changes o '
      "WHERE o.state = 'acked' AND o.change_type IN $_locationOpTypesSql "
      '$account) l '
      'JOIN emails e ON e.id = l.id '
      'JOIN mailboxes m ON m.account_id = e.account_id AND m.path = l.src '
      'WHERE e.is_local = 0 AND l.src IS NOT e.srv_mailbox_path '
      'AND $_unreflectedSql AND $_srvPathAtCountSql = m.path), '
      'd AS (SELECT mid, SUM(n) AS total_delta, SUM(n * u) AS unread_delta '
      'FROM c GROUP BY mid) '
      'SELECT m.*, COALESCE(d.unread_delta, 0) AS unread_delta, '
      'COALESCE(d.total_delta, 0) AS total_delta '
      'FROM mailboxes m LEFT JOIN d ON d.mid = m.id WHERE $where';
}

/// The rows (of account `?1` when [oneAccount]) with a change some folder's
/// count may not reflect: one not acked, or acked after the oldest count
/// of a shown server folder of its account (none counted yet: any). The
/// app's own data folders show nowhere and are not counted (#1364).
String _queuedRowsSql({required bool oneAccount}) =>
    'SELECT p.resource_id FROM pending_changes p '
    'LEFT JOIN (SELECT account_id, MIN(unread_seq) AS seq FROM mailboxes '
    'WHERE is_local = 0 AND local_hidden = 0 '
    'AND NOT ${appDataFolderSql('mailboxes')} '
    '${oneAccount ? 'AND account_id = ?1 ' : ''}'
    'GROUP BY account_id) a ON a.account_id = p.account_id '
    'WHERE ${oneAccount ? 'p.account_id = ?1 AND ' : ''}'
    "(p.state IN ('pending', 'inflight', 'stuck', 'parked', 'shadow') "
    "OR (p.state = 'acked' AND (a.seq IS NULL OR p.ack_seq > a.seq)))";

/// Row `e` has a change folder `m`'s stored counts do not reflect.
const _unreflectedSql = '(EXISTS (SELECT 1 FROM pending_changes p '
    'WHERE p.resource_id = e.id '
    "AND (p.state IN ('pending', 'inflight', 'stuck', 'parked', 'shadow') "
    "OR (p.state = 'acked' AND p.ack_seq > m.unread_seq))))";

/// Whether the server had row `e` read when it counted `m`: the state the
/// newest acked read/unread change that knows one at or before
/// `m.unread_seq` knows (its own, unless a read contradicted it by then,
/// or that of the older op it dropped, `countPrev`), else `srv_is_seen`. A read change acked before
/// the count is reflected by it, while `srv_is_seen` waits for a read of
/// the mail; without this a mail marked read and then moved was taken off
/// its folder's unread count twice (#1333).
const _srvSeenAtCountSql = '(COALESCE((SELECT CASE '
    'WHEN s.ack_seq <= m.unread_seq THEN CASE WHEN s.contradicted_seq IS NULL '
    r"OR s.contradicted_seq > m.unread_seq THEN json_extract(s.payload, '$.seen') "
    r"END WHEN json_extract(s.payload, '$.countPrev.seq') <= m.unread_seq "
    r"THEN json_extract(s.payload, '$.countPrev.seen') END "
    'FROM pending_changes s WHERE s.resource_id = e.id '
    "AND s.state = 'acked' AND s.change_type = 'flag_seen' "
    'AND (s.ack_seq <= m.unread_seq '
    r"OR json_extract(s.payload, '$.countPrev.seq') <= m.unread_seq) "
    'ORDER BY s.id DESC LIMIT 1), e.srv_is_seen))';

/// The folder the server had row `e` in when it counted `m` (NULL: in
/// none). When its location was written after the count: the folder the
/// oldest move, snooze or delete acked after the count took it from (the
/// one of the older op it dropped, `countPrev`, when that was acked after
/// the count too). Else `srv_mailbox_path`, unless gone. Without this a
/// mail moved after the count was taken off the folder it went to, whose
/// count never had it.
const _srvPathAtCountSql = '(CASE WHEN e.srv_location_seq > m.unread_seq '
    'THEN COALESCE((SELECT CASE '
    r"WHEN json_extract(o.payload, '$.countPrev.seq') > m.unread_seq "
    r"THEN json_extract(o.payload, '$.countPrev.path') "
    'ELSE $_opSourceSql END '
    'FROM pending_changes o WHERE o.resource_id = e.id '
    "AND o.state = 'acked' AND o.change_type IN $_locationOpTypesSql "
    'AND o.ack_seq > m.unread_seq ORDER BY o.ack_seq LIMIT 1), '
    'CASE WHEN e.srv_gone = 0 THEN e.srv_mailbox_path END) '
    'WHEN e.srv_gone = 0 THEN e.srv_mailbox_path END)';

/// The folder location op `o` took its mail from (JMAP `src`, IMAP
/// `mailboxPath`).
const _opSourceSql = r"COALESCE(json_extract(o.payload, '$.src'), "
    r"json_extract(o.payload, '$.mailboxPath'))";

/// The ops that write a row's location (`locationColumnsOf`).
const _locationOpTypesSql = "('move', 'snooze', 'unsnooze', 'delete')";

/// `sync_states` key (per account) of the folders a listing that was not
/// trusted left out (#1312): a JSON list of paths (JMAP: mailbox ids). The
/// next listing that leaves them out too removes them.
const pendingPruneKey = 'Mailbox:PendingPrune';

/// `sync_states` key (per account) of giving the Archive known by its name
/// the `archive` role on the server ([MailboxRepositoryImpl
/// ._sendGuessedArchiveRole]): JSON `{"sent": [ids], "checked": bool}`.
/// `sent`: the mailbox ids the server answered for (updated or refused),
/// never asked again. `checked`: a full listing was looked at and no ask
/// is due; while false (or no row: an account synced before this) the next
/// incremental sync reads the folder list once more.
const archiveRoleKey = 'Mailbox:ArchiveRole';

/// What a check of one folder a listing left out says about it
/// ([MailboxRepositoryImpl._prune]).
enum _FolderCheck { gone, present, unknown }

/// One listed IMAP folder's STATUS: the read sequence taken right before
/// it, and its answer or the error it failed with.
typedef _ListedStatus = ({
  int readSeq,
  ImapFolderStatus? status,
  (Object, StackTrace)? error,
});

/// A match [MailboxRepositoryImpl._followRenamesElsewhere] found for a
/// cached folder ([row]): the listed paths it may be at now ([to]), by
/// which rule ([how]), and the server id it went by ([id], MAILBOXID).
typedef _RenameMatch = ({
  List<String> to,
  String how,
  MailboxRow row,
  String? id,
});

/// Why a listing does not take a queued delete along to where it found
/// the folder ([MailboxRepositoryImpl._failDeleteNotFollowed], #1340).
enum _NotFollowed { contents, sentBefore, carried }

/// A folder a listing that was not trusted left out: since when, and how
/// many listings (that one included) have left it out since.
typedef _Missing = ({DateTime since, int listings});

class MailboxRepositoryImpl implements MailboxRepository {
  MailboxRepositoryImpl(
    this._db,
    this._accounts, {
    ImapConnectFn imapConnect = connectImap,
    StatusWithMailboxIdFn statusWithMailboxId = statusWithMailboxIdFromServer,
    ImapNamespaceFn namespace = imapNamespaceFromServer,
    http.Client? httpClient,
    AppLogger? appLogger,
    DateTime Function()? now,
  })  : _imapConnect = imapConnect,
        _statusWithMailboxId = statusWithMailboxId,
        _namespace = namespace,
        _httpClient = httpClient ?? http.Client(),
        _appLogger = appLogger,
        _now = now ?? DateTime.now,
        _writer = MailboxStateWriter(_db, appLogger: appLogger);

  final AppDatabase _db;
  final AccountRepository _accounts;
  final ImapConnectFn _imapConnect;
  final StatusWithMailboxIdFn _statusWithMailboxId;
  final ImapNamespaceFn _namespace;

  /// The personal NAMESPACE prefix ([imapNamespacePrefix], cached), asked
  /// only once the listing has a `SharedInbox` below the top level: only
  /// then can the store's folders sit under a prefix (#1370).
  Future<String> _namespacePrefix(
    String accountId,
    imap.ImapClient client,
    Set<String> serverPaths,
  ) async {
    if (!serverPaths.any(
      (p) => p != appDataRootName && p.endsWith(appDataRootName),
    )) {
      return storedImapNamespacePrefix(_db, accountId);
    }
    return imapNamespacePrefix(_db, accountId, client, _namespace);
  }

  /// Connections whose server advertises OBJECTID but refused a STATUS
  /// with `MAILBOXID` that went through without it ([_status]).
  final _mailboxIdsRefused = Expando<bool>('mailboxIdsRefused');
  final http.Client _httpClient;
  final AppLogger? _appLogger;
  final DateTime Function() _now;

  /// The only writer of `mailboxes` (SYNC-REDESIGN.md §7).
  final MailboxStateWriter _writer;

  // Lives as long as the repository, like the email repository's.
  // ignore: close_sinks
  final _queuedCtrl = StreamController<String>.broadcast();

  @override
  Stream<String> get onChangesQueued => _queuedCtrl.stream;

  String _effectiveUsername(account_model.Account account) =>
      account.username.isNotEmpty ? account.username : account.email;

  /// The mailboxes, each with the unread and total counts the UI shows:
  /// the server's counts plus the effect of the user's changes they do not
  /// reflect yet (SYNC-REDESIGN.md §7, [mailboxesWithCountDeltasSql]).
  @override
  Stream<List<model.Mailbox>> observeMailboxes(String? accountId) {
    return _db
        .customSelect(
          mailboxesWithCountDeltasSql(
            '${mailboxShownSql('m')}'
            '${accountId == null ? '' : ' AND m.account_id = ?1'} '
            'ORDER BY m.path',
            oneAccount: accountId != null,
          ),
          variables: [if (accountId != null) Variable.withString(accountId)],
          readsFrom: {
            _db.mailboxes,
            _db.emails, // not an emails write
            _db.pendingChanges,
            _db.appDataFolders,
          },
        )
        .watch()
        .map(
          (rows) => [
            for (final r in rows)
              _shownCounts(
                _db.mailboxes.map(r.data),
                unreadDelta: r.read<int>('unread_delta'),
                totalDelta: r.read<int>('total_delta'),
              ),
          ],
        );
  }

  @override
  Stream<Set<FolderRef>> observeHiddenFolders() =>
      (_db.select(_db.mailboxes)..where((t) => t.localHidden))
          .watch()
          .map(
            (rows) => {
              for (final r in rows) (accountId: r.accountId, path: r.path),
            },
          )
          .distinct((a, b) => a.length == b.length && a.containsAll(b));

  /// Folders whose shown unread or total count came out negative (keys
  /// `unread:<id>`, `total:<id>`), with the `unread_seq` of the count that
  /// was logged: logged once per count read.
  final _negativeLogged = <String, int>{};

  /// [row] with the counts the UI shows (server counts plus [unreadDelta]
  /// and [totalDelta]); a negative sum (a count read before mail it now
  /// has, see [mailboxesWithCountDeltasSql]) shows as 0 and is logged once
  /// per folder, count and count read.
  model.Mailbox _shownCounts(
    MailboxRow row, {
    required int unreadDelta,
    required int totalDelta,
  }) {
    _logNegative(row, 'unread', row.unreadCount, unreadDelta);
    _logNegative(row, 'total', row.totalCount, totalDelta);
    return _toModel(row, unreadDelta: unreadDelta, totalDelta: totalDelta);
  }

  void _logNegative(MailboxRow row, String count, int server, int delta) {
    final shown = server + delta;
    if (shown >= 0) return;
    final key = '$count:${row.id}';
    if (_negativeLogged[key] == row.unreadSeq) return;
    _negativeLogged[key] = row.unreadSeq;
    unawaited(
      _appLogger?.warn(
        'mailbox.${count}_negative',
        'The $count count of "${row.name}" came out at $shown (server '
            '$server, local changes $delta); showing 0 until the next '
            'count read',
        accountId: row.accountId,
        mailboxPath: row.path,
        data: {'server': server, 'delta': delta, 'countSeq': row.unreadSeq},
      ),
    );
  }

  @override
  Stream<List<model.Mailbox>> observeAppDataFolders(String accountId) => _db
      .customSelect(
        'SELECT m.* FROM mailboxes m WHERE m.account_id = ?1 '
        'AND ${appDataFolderSql('m')} ORDER BY m.path',
        variables: [Variable.withString(accountId)],
        readsFrom: {_db.mailboxes, _db.appDataFolders},
      )
      .watch()
      .map(
        (rows) => [
          for (final r in rows)
            _toModel(_db.mailboxes.map(r.data), isAppData: true),
        ],
      );

  @override
  Future<void> registerAppDataFolders(
    String accountId,
    Iterable<String> paths,
  ) async {
    final known = {
      for (final r in await (_db.select(_db.appDataFolders)
            ..where((t) => t.accountId.equals(accountId)))
          .get())
        r.path,
    };
    for (final path in paths.toSet().difference(known)) {
      await _db.into(_db.appDataFolders).insertOnConflictUpdate(
            AppDataFoldersCompanion.insert(accountId: accountId, path: path),
          );
      await _dropMailOfAppDataFolder(accountId, path);
    }
  }

  /// A folder just recorded as an app data folder may have been mail-synced
  /// before (#1364): its cached mail, threads and sync checkpoints go, as
  /// for a folder gone on the server ([removeLocalMailbox]), but the folder
  /// row stays (hidden).
  Future<void> _dropMailOfAppDataFolder(String accountId, String path) async {
    await _db.transaction(() async {
      await (_db.delete(_db.threads)
            ..where(
              (t) => t.accountId.equals(accountId) & t.mailboxPath.equals(path),
            ))
          .go();
      await (_db.delete(_db.syncStates)
            ..where(
              (t) =>
                  t.accountId.equals(accountId) &
                  t.resourceType.isIn([
                    'IMAP:$path',
                    'JMAP:Email:$path',
                    'JMAP:FullSync:$path',
                    'JMAP:Reconcile:$path',
                  ]),
            ))
          .go();
    });
    final (:kept, :removed) = await EmailStateWriter(_db, appLogger: _appLogger)
        .markFolderGone(accountId, path);
    unawaited(
      _appLogger?.info(
        'mailbox.app_data_folder',
        'The folder "$path" holds the app\'s own data: hidden, and its mail '
            'is not synced (dropped $removed cached mail(s))',
        accountId: accountId,
        mailboxPath: path,
        data: {'removedEmails': removed, 'kept': kept.length},
      ),
    );
  }

  @override
  Future<model.Mailbox?> findMailboxByRole(
    String accountId,
    String role,
  ) async {
    final rows = await _db.customSelect(
      'SELECT m.* FROM mailboxes m WHERE m.account_id = ?1 AND m.role = ?2 '
      'AND ${mailboxShownSql('m')} LIMIT 1',
      variables: [Variable.withString(accountId), Variable.withString(role)],
      readsFrom: {_db.mailboxes, _db.pendingChanges},
    ).get();
    return rows.isEmpty ? null : _toModel(_db.mailboxes.map(rows.first.data));
  }

  @override
  Future<int> syncMailboxes(String accountId) async {
    final account = (await _accounts.getAccount(accountId))!;
    final password = await _accounts.getPassword(accountId);
    switch (account.type) {
      case account_model.AccountType.imap:
        return _syncMailboxesImap(account, password);
      case account_model.AccountType.jmap:
        return _syncMailboxesJmap(account, password);
    }
  }

  // ── IMAP ──────────────────────────────────────────────────────────────────

  Future<int> _syncMailboxesImap(
    account_model.Account account,
    String password,
  ) async {
    final client = await _imapConnect(
      account,
      _effectiveUsername(account),
      password,
    );
    try {
      // Before LIST: a folder created or renamed by a flush after this does
      // not count as gone, and an old path it renamed away is not stored
      // again (SYNC-REDESIGN.md §4.3).
      final listSeq = await EmailStateWriter(_db).nextReadSeq();
      final mailboxes = await client.listMailboxes(recursive: true);
      final separator = imapSeparatorOf(mailboxes);
      await _writer.recordImapSeparator(account.id, separator);

      // Reconcile server-side deletions: any locally cached mailbox that the
      // server no longer lists has been deleted upstream, so drop it (and its
      // cached emails / sync state) before upserting the survivors.
      final serverPaths = mailboxes.map((mb) => mb.path).toSet();
      // A rename whose answer was lost but that the listing shows done
      // moves the folder first, so it is not taken for deleted.
      await _writer.completeLostRenames(account.id, serverPaths);
      // A rename or move being sent that the listing shows done already:
      // its ack moves the folder to the new path (phase 6b).
      final arriving =
          await _writer.pathsArrivingByRename(account.id, serverPaths);
      // Every listed folder's STATUS first, each with the read sequence of
      // its count (SYNC-REDESIGN.md §7): with its MAILBOXID where the
      // server gives folder ids, which the renames elsewhere go by (#1315).
      final statusOf = <String, _ListedStatus>{};
      for (final mb in mailboxes) {
        final readSeq = await EmailStateWriter(_db).nextReadSeq();
        try {
          final status = await _status(client, mb, [
            imap.StatusFlags.messages,
            imap.StatusFlags.unseen,
            imap.StatusFlags.uidValidity,
          ]);
          statusOf[mb.path] = (readSeq: readSeq, status: status, error: null);
        } catch (e, stack) {
          statusOf[mb.path] =
              (readSeq: readSeq, status: null, error: (e, stack));
        }
      }
      // A connection lost on the way: no folder is followed or pruned on
      // the STATUS answers that are missing.
      if (!client.isConnected) {
        for (final listed in statusOf.values) {
          if (listed.error case (final e, final stack)) {
            Error.throwWithStackTrace(e, stack);
          }
        }
      }
      // A folder another client renamed or moved: its mail and the changes
      // queued for it follow instead of failing as "folder removed".
      final (moved: followed, :hold, :doubt) = await _followRenamesElsewhere(
        client,
        account.id,
        [
          for (final mb in mailboxes)
            if (!MailboxStateWriter.isRenamedAway(mb.path, arriving, separator))
              mb,
        ],
        listSeq,
        allListed: serverPaths,
        statusOf: statusOf,
      );
      final (:trusted, settled: _) = await _prune(
        account.id,
        serverPaths,
        listSeq,
        jmap: false,
        check: (path) => _imapFolderCheck(client, path, separator),
        doubt: doubt,
      );
      final renamedAway = await _writer.renamedAwaySince(account.id, listSeq);

      // Pre-load existing DB roles so we can preserve manually-set roles for
      // folders the server doesn't tag with a special-use attribute (after
      // the renames elsewhere were followed: a role moves with its folder).
      final existingRows = await (_db.select(
        _db.mailboxes,
      )..where((t) => t.accountId.equals(account.id)))
          .get();
      final existingRoles = {for (final r in existingRows) r.path: r.role};
      // The ids cached folders have: a new folder with another id is no
      // cached folder, also in a listing in doubt.
      final cachedIds = {
        for (final r in existingRows)
          if (r.srvMailboxId case final id?) id,
      };
      // The ids of cached folders the follow left where they were because
      // a rename or move of theirs is being sent right now (#1341), and
      // that this listing does not have at their own path: such a folder
      // is at the new folder with its id, and the next listing (the op
      // settled) follows it there. Only an op being sent, so the wait ends
      // with it (not a retry hours later); not the inbox, whose name a
      // server may list in another case.
      final idsAway = <String>{};
      if (_idsUsable(client)) {
        for (final r in existingRows) {
          final id = r.srvMailboxId;
          if (id == null || statusOf[r.path]?.status?.mailboxId == id) {
            continue;
          }
          if (r.path.toUpperCase() == 'INBOX') continue;
          if (await _writer.isBeingMoved(r.id)) idsAway.add(id);
        }
      }
      var deferred = false;
      // The roles the server's flags or the folder names give: a folder
      // followed to another path keeps its old role only when no listed
      // folder has it that way (a renamed "Archive" next to a new one).
      final flagRoles = {
        for (final mb in mailboxes)
          if (_imapFlagRole(mb) case final role?) role,
      };
      final listedRoles = {
        for (final mb in mailboxes)
          if (_imapRole(mb, flagRoles) case final role?) role,
      };

      for (final mb in mailboxes) {
        final path = mb.path;
        // An old path (or a subfolder of one) a rename acked after this
        // listing started moved away from.
        if (MailboxStateWriter.isRenamedAway(path, renamedAway, separator)) {
          continue;
        }
        // The new path of a rename or move being sent: not a second folder
        // next to the one moving there (the ack moves that one).
        if (MailboxStateWriter.isRenamedAway(path, arriving, separator) &&
            await _writer.rowByPath(account.id, path) == null) {
          unawaited(
            _appLogger?.info(
              'mailbox.listing_skipped_arriving',
              'Not storing "$path" from this listing: a rename or move of a '
                  'folder to it is being sent, and its answer moves the '
                  'folder there',
              accountId: account.id,
              mailboxPath: path,
            ),
          );
          continue;
        }

        final listed = statusOf[path]!;
        final readSeq = listed.readSeq;
        final unread = listed.status?.unseen ?? 0;
        final total = listed.status?.messages ?? 0;
        // An id the follow could not settle is not stored yet, nor any of
        // a listing that had ids refused on the way.
        final mailboxId = !_idsUsable(client) || hold.contains(path)
            ? null
            : listed.status?.mailboxId;
        if (listed.error case (final e, final stack)) {
          log('STATUS skipped for $path: $e');
          // Surface the failure in the App Log so a folder that silently shows
          // no count (falling back to 0) is discoverable (#498).
          unawaited(
            _appLogger?.warn(
              'mailbox_count_failed',
              'Could not compute message count for "$path"',
              accountId: account.id,
              mailboxPath: path,
              error: e,
              stack: stack,
            ),
          );
        }
        // A new folder with the id of a cached folder this listing did not
        // follow (it may be moving, #1341) is that folder: not stored as a
        // second row, which the next listing could not follow it onto (no
        // row is merged into another); that listing follows it here.
        final listedId = listed.status?.mailboxId;
        if (listedId != null &&
            idsAway.contains(listedId) &&
            await _writer.rowByPath(account.id, path) == null) {
          deferred = true;
          unawaited(
            _appLogger?.info(
              'mailbox.listing_skipped_followable',
              'Not storing "$path" from this listing yet: it has the folder '
                  'id of a cached folder that was not followed here (a '
                  'rename or move of it is being sent); the next listing '
                  'follows that folder to it',
              accountId: account.id,
              mailboxPath: path,
              data: {'mailboxId': listedId},
            ),
          );
          continue;
        }
        // A listing in doubt about folder ids stores no new folder: one of
        // them may be a cached folder whose id did not come (the next
        // listing follows it there instead of making a second row).
        if (doubt != null &&
            !_storableInDoubt(listed, cachedIds, client) &&
            await _writer.rowByPath(account.id, path) == null) {
          unawaited(
            _appLogger?.info(
              'mailbox.listing_skipped_unsure',
              'Not storing "$path" from this listing yet: $doubt',
              accountId: account.id,
              mailboxPath: path,
            ),
          );
          continue;
        }

        // Use the server-assigned role when available; fall back to the
        // existing DB role so that manually-created folders (e.g. a user
        // who just created their Archive folder) keep their role across syncs
        // when the IMAP server does not expose a special-use attribute.
        // A kept role that another listed folder has by flag is dropped:
        // the server names that folder, not this one.
        final kept = existingRoles[path];
        final role = _imapRole(mb, flagRoles) ??
            ((followed.contains(path) && listedRoles.contains(kept)) ||
                    flagRoles.contains(kept)
                ? null
                : kept);

        // IMAP paths are already hierarchical + human-readable, so the
        // display path mirrors `path` (with a pending rename's name).
        await _writer.writeServer(
          accountId: account.id,
          path: path,
          name: mb.name,
          role: role,
          parentId: null,
          unreadCount: unread,
          totalCount: total,
          unreadSeq: readSeq,
          readSeq: listSeq,
          mailboxId: mailboxId,
        );
        if (_imapFlagRole(mb) case final byFlag?) {
          await _writer.clearRoleElsewhere(account.id, byFlag, path);
        }
      }
      await _writer.rebuildDisplayPaths(account.id);
      await registerAppDataFolders(
        account.id,
        imapAppDataFolderPaths(
          serverPaths,
          separator,
          prefix: await _namespacePrefix(account.id, client, serverPaths),
        ),
      );
      await _afterListing(account.id, listSeq, trusted: trusted);
      // Every folder of this listing is stored now: a mail gone from one
      // folder that waits for a foreign move's destination does not stop
      // waiting before the folders listed after it synced
      // ([EmailStateWriter.expireForeignMoveWaits], #1313).
      await _saveSyncState(
        account.id,
        EmailStateWriter.folderListedKey,
        '$listSeq',
      );
      // Only a listing that could follow every folder ends the wait of a
      // change marked gone (#1339): one in doubt may have kept a folder it
      // did not follow, and so may one that deferred a folder (#1341).
      if (trusted && doubt == null && hold.isEmpty && !deferred) {
        await _saveSyncState(
          account.id,
          EmailStateWriter.folderListedTrustedKey,
          '$listSeq',
        );
      }
      return mailboxes.length;
    } finally {
      await closeImapClient(client);
    }
  }

  // ── JMAP ──────────────────────────────────────────────────────────────────

  Future<int> _syncMailboxesJmap(
    account_model.Account account,
    String password,
  ) async {
    final jmapUrl = account.jmapUrl;
    if (jmapUrl == null || jmapUrl.isEmpty) {
      throw Exception('JMAP account ${account.id} has no jmapUrl');
    }

    final jmap = await JmapClient.connect(
      httpClient: _httpClient,
      jmapUrl: Uri.parse(jmapUrl),
      username: _effectiveUsername(account),
      password: password,
    );

    final storedState = await _loadSyncState(account.id, 'Mailbox');

    final synced = storedState == null
        ? await _jmapFullMailboxSync(account.id, jmap)
        : await _jmapIncrementalMailboxSync(account.id, jmap, storedState);
    await registerAppDataFolders(
      account.id,
      jmapAppDataFolderIds(
        await (_db.select(_db.mailboxes)
              ..where((t) => t.accountId.equals(account.id)))
            .get(),
      ),
    );
    return synced;
  }

  /// First-time sync: fetch all mailboxes and persist state.
  Future<int> _jmapFullMailboxSync(String accountId, JmapClient jmap) async {
    final readSeq = await EmailStateWriter(_db).nextReadSeq();
    final responses = await jmap.call([
      [
        'Mailbox/get',
        {'accountId': jmap.accountId, 'ids': null},
        '0',
      ],
    ]);

    final result = _responseArgs(responses, 0, 'Mailbox/get');
    final mailboxes = result['list'] as List<dynamic>;
    final newState = result['state'] as String;

    // Reconcile server-side deletions: for JMAP, `path` stores the opaque
    // server mailbox id, so we filter against the ids in the returned list.
    final serverIds = {
      for (final mb in mailboxes) (mb as Map<String, dynamic>)['id'] as String,
    };
    final (:trusted, :settled) = await _prune(
      accountId,
      serverIds,
      readSeq,
      jmap: true,
      check: (id) => _jmapFolderCheck(jmap, id),
    );

    final guessedArchive =
        await _upsertJmapMailboxes(accountId, mailboxes, readSeq: readSeq);
    await _afterListing(accountId, readSeq, trusted: trusted);
    await _sendGuessedArchiveRole(
      accountId,
      jmap,
      (ids: guessedArchive, state: newState),
      fullListing: true,
    );
    // While a folder it left out is kept, no state: the next sync lists in
    // full again, and that listing confirms the absence or not
    // (`Mailbox/changes` would never name the folders it left out).
    if (settled) await _saveSyncState(accountId, 'Mailbox', newState);
    log(
      'JMAP full mailbox sync: ${mailboxes.length} mailboxes, state=$newState'
      '${settled ? '' : ' (folders kept unconfirmed, state not kept)'}',
    );
    return mailboxes.length;
  }

  /// Incremental sync using Mailbox/changes since [sinceState].
  Future<int> _jmapIncrementalMailboxSync(
    String accountId,
    JmapClient jmap,
    String sinceState,
  ) async {
    // Before the requests: the counts read below are at least this new.
    final readSeq = await EmailStateWriter(_db).nextReadSeq();
    // An account whose folders were not looked at for an Archive known by
    // its name only (synced before, or the last ask failed): the folder
    // list once more, in the same request ([_sendGuessedArchiveRole]).
    final archiveCheck = !(await _loadArchiveRole(accountId)).checked;
    final responses = await jmap.call([
      [
        'Mailbox/changes',
        {'accountId': jmap.accountId, 'sinceState': sinceState},
        '0',
      ],
      if (archiveCheck)
        [
          'Mailbox/get',
          {
            'accountId': jmap.accountId,
            'ids': null,
            'properties': ['name', 'role', 'parentId'],
          },
          '1',
        ],
    ]);

    final changes = _responseArgs(responses, 0, 'Mailbox/changes');
    final newState = changes['newState'] as String;
    final created = List<String>.from(changes['created'] as List? ?? []);
    final updated = List<String>.from(changes['updated'] as List? ?? []);
    final destroyed = List<String>.from(changes['destroyed'] as List? ?? []);

    // Fetch details for created + updated mailboxes, plus any of their
    // ancestors not already cached, so displayPath can be built from real
    // names instead of leaking an opaque parent id into the UI (#605).
    final toFetch = [...created, ...updated];
    var guessedArchive = const <String>[];
    if (toFetch.isNotEmpty) {
      final fetched = await _fetchJmapMailboxesWithAncestors(
        jmap,
        accountId,
        toFetch,
      );
      guessedArchive = await _upsertJmapMailboxes(
        accountId,
        fetched,
        readSeq: readSeq,
        destroyed: destroyed.toSet(),
      );
    }

    // Remove destroyed mailboxes (and their cached emails / sync state).
    // `destroyed` is explicit and honoured, except for the inbox: an
    // account without one is more likely a server glitch (#1312). It is
    // kept, and the next sync lists in full ([_prune] confirms or not).
    var inboxDestroyed = false;
    for (final jmapId in destroyed) {
      final row = await _writer.rowByPath(accountId, jmapId);
      if (row != null && !row.isLocal && _isInbox(row)) {
        inboxDestroyed = true;
        await _db.transaction(() async {
          final marks = await _loadPendingPrune(accountId);
          marks[jmapId] ??= (since: _now(), listings: 1);
          await _savePendingPrune(accountId, marks);
        });
        unawaited(
          _appLogger?.warn(
            'mailbox.listing_untrusted',
            'The server reports the inbox "${row.name}" destroyed: kept, and '
                'the folder list is read in full again; it is removed only '
                'when that listing does not have it either and the server '
                'confirms it is gone',
            accountId: accountId,
            mailboxPath: jmapId,
            data: {'reason': 'inbox destroyed', 'destroyed': destroyed.length},
          ),
        );
        continue;
      }
      await removeLocalMailbox(
        _db,
        accountId,
        jmapId,
        appLogger: _appLogger,
      );
    }

    await _afterListing(accountId, readSeq);
    final listed =
        archiveCheck ? _archiveCandidatesOf(accountId, responses) : null;
    await _sendGuessedArchiveRole(
      accountId,
      jmap,
      listed ?? (ids: guessedArchive, state: newState),
      fullListing: listed != null,
    );
    if (inboxDestroyed) {
      await _forgetSyncState(accountId, 'Mailbox');
    } else {
      await _saveSyncState(accountId, 'Mailbox', newState);
    }
    log(
      'JMAP incremental mailbox sync: +${created.length} '
      '~${updated.length} -${destroyed.length}, state=$newState',
    );
    return toFetch.length + destroyed.length;
  }

  /// Fetches [ids] via `Mailbox/get`, then follows every `parentId` that is
  /// neither in the response nor already cached locally, repeating until the
  /// ancestor chain is closed. An incremental sync only reports the mailboxes
  /// that changed, so a child whose (unchanged) parent isn't cached would
  /// otherwise have no name for that parent and render it as the opaque server
  /// id — the recurring "a instead of folder name" bug (#605).
  Future<List<dynamic>> _fetchJmapMailboxesWithAncestors(
    JmapClient jmap,
    String accountId,
    List<String> ids,
  ) async {
    final cachedRows = await (_db.select(_db.mailboxes)
          ..where((t) => t.accountId.equals(accountId)))
        .get();
    final cachedIds = {for (final r in cachedRows) r.path};

    final collected = <String, Map<String, dynamic>>{};
    final requested = <String>{};
    var pending = ids.toSet();
    while (pending.isNotEmpty) {
      requested.addAll(pending);
      final getResponses = await jmap.call([
        [
          'Mailbox/get',
          {'accountId': jmap.accountId, 'ids': pending.toList()},
          '1',
        ],
      ]);
      final getResult = _responseArgs(getResponses, 0, 'Mailbox/get');
      for (final mb in getResult['list'] as List<dynamic>) {
        final m = mb as Map<String, dynamic>;
        collected[m['id'] as String] = m;
      }
      final next = <String>{};
      for (final m in collected.values) {
        final parent = m['parentId'] as String?;
        if (parent == null || parent.isEmpty) continue;
        if (collected.containsKey(parent)) continue;
        if (cachedIds.contains(parent)) continue;
        // Skip ids we already asked for: a parent the server didn't return
        // (e.g. concurrently deleted) must not loop us forever.
        if (requested.contains(parent)) continue;
        next.add(parent);
      }
      pending = next;
    }
    return collected.values.toList();
  }

  static String? _fallbackJmapRole(String? name) {
    if (name == null) return null;
    final lowerName = name.toLowerCase();
    if (lowerName == 'inbox') return 'inbox';
    if (lowerName == 'archive') return 'archive';
    if (lowerName == 'drafts' || lowerName == 'draft') return 'drafts';
    if (lowerName == 'trash' ||
        lowerName == 'deleted items' ||
        lowerName == 'deleted messages' ||
        lowerName == 'bin') {
      return 'trash';
    }
    if (lowerName == 'sent' ||
        lowerName == 'sent items' ||
        lowerName == 'sent messages') {
      return 'sent';
    }
    if (lowerName == 'junk' ||
        lowerName == 'junk mail' ||
        lowerName == 'spam') {
      return 'junk';
    }
    // Not a registered role, but the app's own Snoozed folder (created
    // without a role where the server refuses it) gets the snooze icon.
    if (lowerName == 'snoozed') return 'snoozed';
    return null;
  }

  /// [readSeq]: the read sequence taken before the requests that returned
  /// [mailboxes], stored with their unread counts (SYNC-REDESIGN.md §7).
  /// Returns the ids of the top-level folders the server gives no role and
  /// that got the `archive` role by their name
  /// ([_sendGuessedArchiveRole]).
  Future<List<String>> _upsertJmapMailboxes(
    String accountId,
    List<dynamic> mailboxes, {
    required int readSeq,
    Set<String> destroyed = const {},
  }) async {
    // For JMAP, `path` stores the opaque mailbox ID (so Email rows can
    // reference it via mailboxPath) but the UI wants the hierarchical,
    // human-readable path — e.g. "Archive/2026": the writer builds it from
    // each mailbox's `parentId` chain of (effective) names once the batch
    // is stored. A parent neither in this batch nor cached truncates the
    // path rather than embedding the opaque parent id, so we never store
    // "a/Work" (#605).
    // A folder deleted (acked) after these were read: a stale answer must
    // not bring it back (SYNC-REDESIGN.md §4.3).
    final deletedSince = await _writer.renamedAwaySince(accountId, readSeq);
    // Roles the server gives in this batch, and the ones cached folders
    // outside it have: a role guessed from a name is given only when no
    // other folder has it, so a plain "Sent" next to the server's "Sent
    // Items" is no second Sent folder. An incremental batch may hold only
    // the plain one; the cached rows stand for the rest. Not a local row
    // (a counterpart's stand-in or a folder whose create is not acked yet
    // carries the role it is meant to have, and a listed folder may adopt
    // it), nor one this batch's changes destroy (its replacement may be
    // in the batch).
    final batch = [for (final mb in mailboxes) mb as Map<String, dynamic>];
    final batchIds = {for (final m in batch) m['id'] as String};
    final serverRoles = {
      for (final m in batch)
        if (m['role'] case final String role) role,
    };
    final cachedRoles = {
      for (final r in await (_db.select(
        _db.mailboxes,
      )..where((t) => t.accountId.equals(accountId)))
          .get())
        if (r.role != null &&
            !r.isLocal &&
            !batchIds.contains(r.path) &&
            !destroyed.contains(r.path))
          r.role!,
    };
    // A role guessed by name goes to one folder of the batch: "Archive"
    // and "archive" side by side are not two Archives.
    final guesses = <String, String>{};
    for (final m in [...batch]..sort(_compareGuessCandidates)) {
      final jmapId = m['id'] as String;
      if (deletedSince.contains(jmapId)) continue;
      final serverRole = m['role'] as String?;
      if (serverRole != null && serverRole != 'flagged') continue;
      final guessed = _fallbackJmapRole(m['name'] as String? ?? jmapId);
      if (guessed == null ||
          serverRoles.contains(guessed) ||
          cachedRoles.contains(guessed)) {
        continue;
      }
      guesses.putIfAbsent(guessed, () => jmapId);
    }
    final guessedArchive = <String>[];
    for (final m in batch) {
      final jmapId = m['id'] as String;
      if (deletedSince.contains(jmapId)) continue;
      final name = m['name'] as String? ?? jmapId;
      // A JMAP "flagged" mailbox stays an ordinary synced folder: JMAP
      // keeps one row per email, recorded in one of its mailboxes, so not
      // syncing that one could hide mail of the others. Only IMAP's
      // \Flagged folder is the local Starred view (`isLocalStarredView`).
      final serverRole = m['role'] as String?;
      final guessed = _fallbackJmapRole(name);
      final role = (serverRole == 'flagged' ? null : serverRole) ??
          (guesses[guessed] == jmapId ? guessed : null);
      if (serverRole == null && role == 'archive' && m['parentId'] == null) {
        guessedArchive.add(jmapId);
      }
      if (m['totalEmails'] is! int || m['unreadEmails'] is! int) {
        // The server omitted the count properties; we fall back to 0 but log it
        // so a folder that shows no real count is discoverable (#498).
        unawaited(
          _appLogger?.warn(
            'mailbox_count_failed',
            'JMAP mailbox "$name" is missing totalEmails/unreadEmails',
            accountId: accountId,
            mailboxPath: jmapId,
          ),
        );
      }
      await _writer.writeServer(
        accountId: accountId,
        path: jmapId,
        name: name,
        role: role,
        parentId: m['parentId'] as String?,
        unreadCount: (m['unreadEmails'] as int?) ?? 0,
        totalCount: (m['totalEmails'] as int?) ?? 0,
        unreadSeq: readSeq,
        readSeq: readSeq,
        displayPath: name,
      );
      if (serverRole != null && serverRole != 'flagged') {
        await _writer.clearRoleElsewhere(accountId, serverRole, jmapId);
      }
    }
    // When a parent's name changes, every descendant's displayPath goes
    // stale: the writer recomputes every one that changed.
    await _writer.rebuildDisplayPaths(accountId);
    return guessedArchive;
  }

  /// Which of the folders that may get a role by their name gets it
  /// first: a top-level one, then one spelled like "Archive" (not all
  /// lower or upper case), then by id.
  static int _compareGuessCandidates(
    Map<String, dynamic> a,
    Map<String, dynamic> b,
  ) {
    int rank(Map<String, dynamic> m) {
      final name = m['name'] as String? ?? '';
      final plain = name == name.toLowerCase() || name == name.toUpperCase();
      return (m['parentId'] == null ? 0 : 2) + (plain ? 1 : 0);
    }

    final byRank = rank(a).compareTo(rank(b));
    if (byRank != 0) return byRank;
    return (a['id'] as String).compareTo(b['id'] as String);
  }

  /// The Archive known by its name only in the full folder list of the
  /// `Mailbox/get` (call id `1`) of [responses], with the list's state:
  /// the top-level folder without a server role that the listing would
  /// give the `archive` role ([_compareGuessCandidates]), none when a
  /// folder has the role on the server. Null when the answer has no such
  /// list (the check stays due).
  ({List<String> ids, String state})? _archiveCandidatesOf(
    String accountId,
    List<dynamic> responses,
  ) {
    try {
      if (responses.length < 2) return null;
      final result = _responseArgs(responses, 1, 'Mailbox/get');
      final state = result['state'] as String;
      final list =
          (result['list'] as List<dynamic>).cast<Map<String, dynamic>>();
      if (list.any((m) => m['role'] == 'archive')) {
        return (ids: const <String>[], state: state);
      }
      final candidates = [
        for (final m in list)
          if (m['role'] == null &&
              m['parentId'] == null &&
              _fallbackJmapRole(m['name'] as String?) == 'archive')
            m,
      ]..sort(_compareGuessCandidates);
      return (
        ids: [for (final m in candidates.take(1)) m['id'] as String],
        state: state,
      );
    } catch (e) {
      unawaited(
        _appLogger?.warn(
          'mailbox.archive_role_failed',
          'Reading the folder list to look for an Archive known by its name '
              'failed: $e',
          accountId: accountId,
        ),
      );
      return null;
    }
  }

  /// Gives the server's top-level folder of [found] (a JMAP mailbox id:
  /// role-less on the server, called "Archive", "archive" or "ARCHIVE",
  /// while no other folder has the role) the `archive` role on the server,
  /// with `Mailbox/set` (`ifInState`: the [found] listing's state): the
  /// server and every other client (Thunderbird, phone apps) then show it
  /// as the Archive, not only this app, which knows it by its name.
  ///
  /// Only `archive`: the other roles change what the server does with the
  /// folder's mail (Stalwart's spam training skips Trash). Best effort: a
  /// failure is logged and the sync goes on. Once per folder
  /// ([archiveRoleKey]): a folder the server answered for (updated or
  /// refused) is not asked again; after an error, a state mismatch or a
  /// lost connection the next sync asks again (setting a role it has
  /// already changes nothing). Not a queued change: no user action asked
  /// for it, and the local row has the role already. Not while a folder
  /// change of the user is queued for it (a rename away from "Archive").
  /// [fullListing]: [found] comes from the whole folder list, so the
  /// account is checked when no ask failed.
  Future<void> _sendGuessedArchiveRole(
    String accountId,
    JmapClient jmap,
    ({List<String> ids, String state}) found, {
    required bool fullListing,
  }) async {
    final record = await _loadArchiveRole(accountId);
    var checked = record.checked || fullListing;
    var answered = false;
    for (final id in found.ids) {
      if (record.sent.contains(id)) continue;
      final row = await _writer.rowByPath(accountId, id);
      if (row == null || row.isLocal || row.role != 'archive') continue;
      if (await _hasQueuedFolderOp(row.id)) continue;
      if (await _setArchiveRole(accountId, jmap, row, found.state)) {
        record.sent.add(id);
        answered = true;
      } else {
        checked = false;
      }
      break;
    }
    if (checked == record.checked && !answered) return;
    await _saveSyncState(
      accountId,
      archiveRoleKey,
      jsonEncode({'sent': record.sent.toList(), 'checked': checked}),
    );
  }

  Future<({Set<String> sent, bool checked})> _loadArchiveRole(
    String accountId,
  ) async {
    final raw = await _loadSyncState(accountId, archiveRoleKey);
    if (raw == null) return (sent: <String>{}, checked: false);
    try {
      final json = jsonDecode(raw) as Map<String, dynamic>;
      return (
        sent: {...(json['sent'] as List<dynamic>).cast<String>()},
        checked: json['checked'] == true,
      );
    } catch (_) {
      return (sent: <String>{}, checked: false);
    }
  }

  /// Whether mailbox [mailboxId] has a folder change queued or being sent.
  Future<bool> _hasQueuedFolderOp(String mailboxId) async =>
      await (_db.select(_db.pendingChanges)
            ..where(
              (t) =>
                  t.resourceType.equals(mailboxResourceType) &
                  t.resourceId.equals(mailboxId) &
                  t.state
                      .isIn(const ['pending', 'stuck', 'inflight', 'parked']),
            )
            ..limit(1))
          .getSingleOrNull() !=
      null;

  /// `Mailbox/set` of role `archive` on folder [row], if the server's
  /// folders are still in [state]; never throws. Whether the server
  /// answered for the folder (updated or refused it); false after an
  /// error, a state mismatch or a lost connection.
  Future<bool> _setArchiveRole(
    String accountId,
    JmapClient jmap,
    MailboxRow row,
    String state,
  ) async {
    try {
      final responses = await jmap.call([
        [
          'Mailbox/set',
          {
            'accountId': jmap.accountId,
            'ifInState': state,
            'update': {
              row.path: {'role': 'archive'},
            },
          },
          '0',
        ],
      ]);
      final result = _responseArgs(responses, 0, 'Mailbox/set');
      final updated = result['updated'] as Map<String, dynamic>?;
      if (updated != null && updated.containsKey(row.path)) {
        unawaited(
          _appLogger?.info(
            'mailbox.archive_role_set',
            'The folder "${row.name}" was the Archive by its name only: the '
                'server has it as the Archive now',
            accountId: accountId,
            mailboxPath: row.path,
          ),
        );
        return true;
      }
      final err = (result['notUpdated'] as Map<String, dynamic>?)?[row.path]
          as Map<String, dynamic>?;
      unawaited(
        _appLogger?.warn(
          'mailbox.archive_role_failed',
          'The server did not make "${row.name}" its Archive: '
              '${err == null ? 'no answer for the folder' : jmapMailboxSetErrorText(err)}',
          accountId: accountId,
          mailboxPath: row.path,
        ),
      );
      return err != null;
    } catch (e) {
      unawaited(
        _appLogger?.warn(
          'mailbox.archive_role_failed',
          'Giving "${row.name}" the archive role on the server failed '
              '(asked again at the next sync): $e',
          accountId: accountId,
          mailboxPath: row.path,
        ),
      );
      return false;
    }
  }

  // ── sync_state helpers ────────────────────────────────────────────────────

  Future<String?> _loadSyncState(String accountId, String resourceType) async {
    final row = await (_db.select(_db.syncStates)
          ..where(
            (t) =>
                t.accountId.equals(accountId) &
                t.resourceType.equals(resourceType),
          ))
        .getSingleOrNull();
    return row?.state;
  }

  Future<void> _saveSyncState(
    String accountId,
    String resourceType,
    String state,
  ) async {
    await _db.into(_db.syncStates).insertOnConflictUpdate(
          SyncStatesCompanion.insert(
            accountId: accountId,
            resourceType: resourceType,
            state: state,
            syncedAt: DateTime.now(),
          ),
        );
  }

  Future<void> _forgetSyncState(String accountId, String resourceType) =>
      (_db.delete(_db.syncStates)
            ..where(
              (t) =>
                  t.accountId.equals(accountId) &
                  t.resourceType.equals(resourceType),
            ))
          .go();

  /// The folders (paths; JMAP ids) listings that were not trusted left
  /// out, with since when and how often ([_prune]).
  Future<Map<String, _Missing>> _loadPendingPrune(String accountId) async {
    final raw = await _loadSyncState(accountId, pendingPruneKey);
    if (raw == null) return {};
    try {
      return {
        for (final MapEntry(:key, :value)
            in (jsonDecode(raw) as Map<String, dynamic>).entries)
          key: _missingFromJson(value as Map<String, dynamic>),
      };
    } catch (_) {
      return {};
    }
  }

  static _Missing _missingFromJson(Map<String, dynamic> json) => (
        since: DateTime.parse(json['since'] as String),
        listings: json['listings'] as int,
      );

  Future<void> _savePendingPrune(
    String accountId,
    Map<String, _Missing> marks,
  ) async {
    if (marks.isEmpty) return _forgetSyncState(accountId, pendingPruneKey);
    await _saveSyncState(
      accountId,
      pendingPruneKey,
      jsonEncode({
        for (final path in marks.keys.toList()..sort())
          path: {
            'since': marks[path]!.since.toUtc().toIso8601String(),
            'listings': marks[path]!.listings,
          },
      }),
    );
  }

  // ── helpers ───────────────────────────────────────────────────────────────

  /// Extracts the argument map from a methodResponse at [index].
  /// Throws [JmapException] if the response is an error.
  Map<String, dynamic> _responseArgs(
    List<dynamic> responses,
    int index,
    String expectedMethod,
  ) {
    final triple = responses[index] as List<dynamic>;
    final method = triple[0] as String;
    if (method == 'error') {
      final err = triple[1] as Map<String, dynamic>;
      throw JmapException('$expectedMethod error: ${err['type']}');
    }
    return triple[1] as Map<String, dynamic>;
  }

  /// [row] as a model; [unreadDelta] and [totalDelta] are the local
  /// changes its server counts do not reflect yet. The total shown is at
  /// least the unread count: both are server counts, and one read before
  /// the other or before mail arrived must not show unread mail in a
  /// folder counted empty (#1333).
  model.Mailbox _toModel(
    MailboxRow row, {
    int unreadDelta = 0,
    int totalDelta = 0,
    bool isAppData = false,
  }) {
    final unread = max(0, row.unreadCount + unreadDelta);
    return model.Mailbox(
      id: row.id,
      accountId: row.accountId,
      path: row.path,
      name: row.name,
      // Fall back to `path` when display_path is empty (row predates the
      // v47 migration, or was inserted by test setup with the older API).
      displayPath: row.displayPath.isEmpty ? row.path : row.displayPath,
      parentId: effectiveMailboxParent(
        parentId: row.parentId,
        localParent: row.localParent,
      ),
      unreadCount: unread,
      totalCount: max(unread, row.totalCount + totalDelta),
      role: row.role,
      isLocal: row.isLocal,
      isAppData: isAppData,
    );
  }

  /// The role a folder gets from this listing: its special-use flags first,
  /// then its name, but a name-guessed role only while no listed folder has
  /// that role by flag ([flagRoles]). A server with a flagged "Sent Items"
  /// and a plain "Sent" (left by an older client) has one Sent folder, the
  /// flagged one; guessing "sent" for both let an unordered lookup pick the
  /// plain one, and Sent copies landed outside the server's Sent folder.
  static String? _imapRole(imap.Mailbox mb, Set<String> flagRoles) {
    final byFlag = _imapFlagRole(mb);
    if (byFlag != null) return byFlag;
    final byName = _imapNameRole(mb);
    if (byName == null || flagRoles.contains(byName)) return null;
    return byName;
  }

  /// Maps enough_mail special-use flags (RFC 6154) to JMAP role strings (RFC 8621).
  static String? _imapFlagRole(imap.Mailbox mb) {
    if (mb.isInbox) {
      return 'inbox';
    }
    if (mb.isArchive) {
      return 'archive';
    }
    if (mb.isTrash) {
      return 'trash';
    }
    if (mb.isSent) {
      return 'sent';
    }
    if (mb.isDrafts) {
      return 'drafts';
    }
    if (mb.isJunk) {
      return 'junk';
    }
    // Gmail's "All Mail" carries the RFC 6154 \All special-use flag. It holds a
    // copy of every message in every other folder, so we tag it with the JMAP
    // "all" role (RFC 8621) to give both protocols one signal to skip it during
    // automatic sync and avoid downloading everything twice (#691).
    if (mb.hasFlag(imap.MailboxFlag.all)) {
      return 'all';
    }
    // Gmail's "Starred" (and Dovecot's virtual "Flagged") carries the RFC
    // 6154 \Flagged special-use flag: a copy of every starred message. Not
    // synced; the app lists the starred mail of the other folders instead.
    if (mb.hasFlag(imap.MailboxFlag.flagged)) {
      return 'flagged';
    }

    return null;
  }

  /// Name-based fallback for servers that do not support special-use flags.
  static String? _imapNameRole(imap.Mailbox mb) {
    final name = mb.name.toLowerCase();
    if (name == 'inbox') {
      return 'inbox';
    }
    if (name == 'archive') {
      return 'archive';
    }
    if (name == 'drafts' || name == 'draft') {
      return 'drafts';
    }
    if (name == 'trash' ||
        name == 'deleted items' ||
        name == 'deleted messages' ||
        name == 'bin') {
      return 'trash';
    }
    if (name == 'sent' || name == 'sent items' || name == 'sent messages') {
      return 'sent';
    }
    if (name == 'junk' || name == 'junk mail' || name == 'spam') {
      return 'junk';
    }

    return null;
  }

  /// After a folder listing that started at [readSeq]: the acked ops it
  /// settles as a whole (creates found by a read, deletes), and the
  /// counterpart stand-in folders it did not find.
  /// A listing that was not [trusted] ([_prune]: it had a reason to doubt
  /// it, whatever it removed) drops no stand-in either.
  Future<void> _afterListing(
    String accountId,
    int readSeq, {
    bool trusted = true,
  }) async {
    await _writer.settleReadConfirmed(accountId, readSeq);
    await _writer.settleAckedDeletes(accountId, readSeq);
    if (!trusted) return;
    await _writer.dropOrphanedCounterpartFolders(
      accountId,
      listedSeq: readSeq,
    );
  }

  /// IMAP folders another client renamed or moved (SYNC-REDESIGN.md §8,
  /// phase 5b; #1315): a rename elsewhere lists as a folder gone plus a new
  /// one. A cached folder the listing (its paths [allListed], started at
  /// [readSeq]; each listed folder's STATUS in [statusOf]) no longer has
  /// (one with a delete queued only by its MAILBOXID, and only when the
  /// delete never reached the server, #1340: [_deleteFollows]; found by the
  /// other rules, or after the delete was sent before, or moved along with
  /// its parent, the delete fails visibly, [_failDeleteNotFollowed]),
  /// is taken for renamed to a new folder of
  /// [listed] (the listed folders less the paths an own rename or move
  /// being sent puts a folder at), when that match is unique both ways (one
  /// new folder for it, no other folder matching that one), and
  /// - on a server that gives folder ids (RFC 8474 `OBJECTID`), when the
  ///   cached folder has one (`srv_mailbox_id`, stored by an earlier
  ///   listing): the listed folder has the same `MAILBOXID`, wherever it
  ///   went (a rename and a move at once too) and whatever it holds (an
  ///   empty folder too, under a new UIDVALIDITY too). A folder whose id
  ///   differs is never taken for it by its contents. A cached folder still
  ///   listed at its path but under another id is "replaced" there: it
  ///   follows its id the same way (two folders that swapped names), and a
  ///   replaced folder whose id is listed nowhere is removed when another
  ///   one follows its id onto its path (deleted, another renamed onto its
  ///   name), or when it has a delete queued (the delete counts as done);
  ///   otherwise it stays, and [MailboxStateWriter.writeServer] re-matches
  ///   its mail (`mailbox.id_changed`);
  /// - else (no ids, or a folder no listing read the id of yet), the new
  ///   folder shares its leaf (a move) or its parent (a rename) with it,
  ///   gives no id or one no other vanished folder has, and
  ///   - has its UIDVALIDITY (from its sync checkpoint; STATUS of the new
  ///     one; RFC 3501 servers keep it across RENAME), and holds the
  ///     Message-IDs cached for it when there are any; or, as that fails on
  ///     servers that give a renamed folder a new one (Stalwart),
  ///   - holds every Message-ID cached for it (at most [_renameProbeIds] of
  ///     them, searched with `UID SEARCH HEADER Message-ID`) and exactly as
  ///     many messages as are cached: an empty folder cannot be recognised
  ///     this way.
  /// The cached folder (its row id stays), its subfolders, its mail and the
  /// queued changes naming it follow ([MailboxStateWriter.serverPathChanged],
  /// [MailboxStateWriter.serverPathsChanged]; App Log warn
  /// `mailbox.renamed_elsewhere`, saying which rule matched). The checkpoint
  /// follows too: a new UIDVALIDITY is then a UIDVALIDITY change of the
  /// folder, whose mail is re-matched by Message-ID (#1314). Anything else
  /// is left to the prune: the changes queued for the folder fail, listed.
  ///
  /// The removals of replaced folders need every listed folder's id: when
  /// a STATUS failed or gave none (ids refused on the way), a folder whose
  /// id seems listed nowhere may be at that path, so nothing is removed,
  /// a replaced folder keeps its stored id ([hold], written without one),
  /// and the listing is not trusted ([doubt], for [_prune]: the #1312
  /// marks and checks decide about the folders it left out).
  ///
  /// Returns the paths of the folders it [moved], the paths whose listed id
  /// is not stored ([hold]), and why the listing is in doubt, or null.
  Future<({Set<String> moved, Set<String> hold, String? doubt})>
      _followRenamesElsewhere(
    imap.ImapClient client,
    String accountId,
    List<imap.Mailbox> listed,
    int readSeq, {
    required Set<String> allListed,
    required Map<String, _ListedStatus> statusOf,
  }) async {
    // Ids refused on the way: this listing goes by the old rules.
    final byId = _idsUsable(client);
    final rows = await (_db.select(_db.mailboxes)
          ..where((t) => t.accountId.equals(accountId)))
        .get();
    final listedPaths = {for (final mb in listed) mb.path};
    String? listedIdAt(String path) =>
        listedPaths.contains(path) ? statusOf[path]?.status?.mailboxId : null;
    // Every listed folder answered with its id: an id found nowhere is gone.
    // A folder that cannot be selected (`\Noselect`, `\NonExistent`: a
    // shared-folders root, a placeholder parent) holds no mail and may
    // answer no STATUS; it does not count.
    final idsComplete = byId &&
        listed
            .where((mb) => !_unselectable(mb))
            .every((mb) => listedIdAt(mb.path) != null);
    // The cached folders whose path the server gives another folder now.
    final replaced = <MailboxRow>[];
    if (byId) {
      for (final r in rows) {
        final id = r.srvMailboxId;
        final now = listedIdAt(r.path);
        if (id == null || now == null || now == id) continue;
        if (r.isLocal || r.srvSeq > readSeq) continue;
        if (await _writer.mayBeMoving(r.id)) continue;
        replaced.add(r);
      }
    }
    final vanished = await _writer.prunable(accountId, allListed, readSeq);
    const none = (moved: <String>{}, hold: <String>{}, doubt: null);
    if (vanished.isEmpty && replaced.isEmpty) {
      // Nothing replaced: the marks of earlier listings are cleared, so a
      // row replaced again later waits from the start.
      await _ageReplaced(accountId, const []);
      return none;
    }
    final cached = {for (final r in rows) r.path};
    final fresh = [
      for (final mb in listed)
        if (!cached.contains(mb.path)) mb.path,
    ];
    final validityOf = <String, int>{};
    for (final v in vanished) {
      final raw = await _loadSyncState(accountId, 'IMAP:${v.path}');
      if (raw == null) continue;
      try {
        final validity =
            (jsonDecode(raw) as Map<String, dynamic>)['uidValidity'];
        if (validity is int && validity != 0) validityOf[v.path] = validity;
      } catch (_) {}
    }
    final freshStatus = {
      for (final path in fresh)
        if (statusOf[path]?.status case final status?) path: status,
    };
    // The paths a folder may have been renamed to, by id: the new ones
    // and the ones another folder took.
    final idTargets = {
      for (final path in [...fresh, for (final r in replaced) r.path])
        if (listedIdAt(path) case final id?) path: id,
    };
    String? idOf(MailboxRow row) => byId ? row.srvMailboxId : null;
    // A new folder whose id a vanished folder has is that one's alone.
    final claimed = {
      for (final v in [...vanished, ...replaced])
        if (idOf(v) case final id?) id,
    };
    final separator = imapSeparatorOf(listed);
    String parentOf(String path) {
      final cut = path.lastIndexOf(separator);
      return cut < 0 ? '' : path.substring(0, cut);
    }

    String leafOf(String path) {
      final cut = path.lastIndexOf(separator);
      return cut < 0 ? path : path.substring(cut + separator.length);
    }

    // Every folder's matches first, so a match is taken only when it is
    // unique both ways: one new folder for the gone one, and no other
    // folder matching that new one.
    final matchesOf = <String, _RenameMatch>{};
    final removeFirst = <MailboxRow>[];
    for (final r in replaced) {
      final id = r.srvMailboxId!;
      final to = [
        for (final MapEntry(key: path, value: other) in idTargets.entries)
          if (other == id) path,
      ];
      // Its delete counts as done, as for a vanished folder, unless it
      // follows the folder's id (#1340), or the id is listed elsewhere for
      // a delete sent before (fails visibly, before the row goes): the
      // folder at its path is another one, never deleted for it.
      final delete = await _queuedDeleteOf(r.id);
      if (delete != null && (to.isEmpty || !_deleteMayFollow(delete))) {
        if (to.isNotEmpty) {
          await _failDeleteNotFollowed(
            accountId,
            delete,
            from: r.path,
            to: to,
            reason: _NotFollowed.sentBefore,
          );
        }
        if (idsComplete) removeFirst.add(r);
        continue;
      }
      matchesOf[r.path] = (to: to, how: 'MAILBOXID', row: r, id: id);
    }
    for (final v in vanished) {
      // A folder the user deleted (queued) is followed by its MAILBOXID
      // only, and only by a delete that never reached the server (#1340).
      // One sent before whose id is listed elsewhere did not delete it:
      // it fails visibly; otherwise its delete counts as done by the prune
      // ([MailboxStateWriter.failOpsOfRemoved]).
      final delete = await _queuedDeleteOf(v.id);
      final from = v.path;
      final id = idOf(v);
      if (delete != null && !_deleteMayFollow(delete)) {
        final elsewhere = [
          for (final MapEntry(key: path, value: other) in idTargets.entries)
            if (id != null && other == id) path,
        ];
        if (elsewhere.isNotEmpty) {
          await _failDeleteNotFollowed(
            accountId,
            delete,
            from: from,
            to: elsewhere,
            reason: _NotFollowed.sentBefore,
          );
        }
        continue;
      }
      if (id != null) {
        final same = [
          for (final MapEntry(key: path, value: other) in idTargets.entries)
            if (other == id) path,
        ];
        if (same.isNotEmpty) {
          // The server's own folder id: no guess by name or contents.
          matchesOf[from] = (to: same, how: 'MAILBOXID', row: v, id: id);
          continue;
        }
      }
      // A deleted folder that has an id goes by it alone: not found by it
      // (or ids refused in this listing), it is not guessed by contents.
      if (delete != null && v.srvMailboxId != null) continue;
      final candidates = [
        for (final MapEntry(key: path, value: status) in freshStatus.entries)
          if ((leafOf(from) == leafOf(path) ||
                  parentOf(from) == parentOf(path)) &&
              // Ids that differ (or that name another gone folder): not
              // this folder, whatever it holds.
              (status.mailboxId == null ||
                  (id == null && !claimed.contains(status.mailboxId))))
            path,
      ];
      if (candidates.isEmpty) continue;
      final ids = await _cachedMessageIds(accountId, from);
      final validity = validityOf[from];
      if (validity != null &&
          validityOf.values.where((x) => x == validity).length == 1) {
        final byValidity = [
          for (final path in candidates)
            if (freshStatus[path]!.uidValidity == validity) path,
        ];
        if (byValidity.isNotEmpty) {
          // UIDVALIDITY is not unique across folders: the mail cached for
          // it confirms the match when there is any.
          matchesOf[from] = (
            to: [
              for (final path in byValidity)
                if (ids.isEmpty || await _holdsAll(client, path, ids)) path,
            ],
            how: 'UIDVALIDITY',
            row: v,
            id: null,
          );
          continue;
        }
      }
      if (ids.isEmpty) continue;
      // Exactly the folder's mail: as many messages as it has cached (not a
      // folder another client filled with copies and more).
      final count = await _cachedMessageCount(accountId, from);
      matchesOf[from] = (
        to: [
          for (final path in candidates)
            if (freshStatus[path]!.messages == count &&
                await _holdsAll(client, path, ids))
              path,
        ],
        how: 'Message-ID',
        row: v,
        id: null,
      );
    }
    // A folder the user deleted that only its contents point to is never
    // followed (a wrong guess would delete another folder): its delete
    // fails visibly, naming where the folder may be now (#1340).
    for (final from in [...matchesOf.keys]) {
      final match = matchesOf[from]!;
      if (match.how == 'MAILBOXID') continue;
      final delete = await _queuedDeleteOf(match.row.id);
      if (delete == null) continue;
      matchesOf.remove(from);
      if (match.to.isEmpty) continue;
      await _failDeleteNotFollowed(
        accountId,
        delete,
        from: from,
        to: match.to,
        reason: _NotFollowed.contents,
      );
    }
    // The unique matches, parents first: their subfolders move with them.
    final ordered = matchesOf.keys.toList()
      ..sort((a, b) => a.length.compareTo(b.length));
    final taken = <String>[];
    for (final from in ordered) {
      final to = matchesOf[from]!.to;
      if (to.length != 1) continue;
      final rivals = matchesOf.entries
          .where((e) => e.key != from && e.value.to.contains(to.single));
      if (rivals.isEmpty) taken.add(from);
    }
    final byIdMoves = [
      for (final from in taken)
        if (matchesOf[from]!.how == 'MAILBOXID') from,
    ];
    // A replaced folder whose id is listed nowhere, onto whose path another
    // folder follows its id: gone (deleted elsewhere, another renamed onto
    // its name).
    final movingIds = {for (final from in byIdMoves) matchesOf[from]!.row.id};
    for (final r in replaced) {
      if (!idsComplete) break;
      if (movingIds.contains(r.id) || removeFirst.contains(r)) continue;
      if (byIdMoves.any((from) => matchesOf[from]!.to.single == r.path)) {
        removeFirst.add(r);
      }
    }
    for (final r in removeFirst) {
      log('Mailbox "${r.path}" is another folder on the server now — '
          'removing local cache');
      await removeLocalMailbox(_db, accountId, r.path, appLogger: _appLogger);
    }
    final before = {for (final r in rows) r.id: r.path};
    // The rows whose delete a follow by their own id took along.
    final followedDeletes = <String>{};
    // A move onto a path a folder holds that is not moving waits for a
    // later listing ([MailboxStateWriter.serverPathsChanged]).
    final blocked = byIdMoves.isEmpty
        ? const <String>{}
        : await _writer.serverPathsChanged(accountId, [
            for (final from in byIdMoves)
              (matchesOf[from]!.row.id, matchesOf[from]!.to.single),
          ]);
    // A subfolder that went where its parent went is no rename of its own.
    bool carried(String from, String target) => taken.any(
          (p) =>
              p != from &&
              from.startsWith('$p$separator') &&
              target == '${matchesOf[p]!.to.single}${from.substring(p.length)}',
        );
    for (final from in taken) {
      final (:to, :how, :row, :id) = matchesOf[from]!;
      final target = to.single;
      if (how != 'MAILBOXID') {
        // Where the folder is now: a parent's rename may have taken it
        // along, to the target, or onto a listed folder it is not.
        final current = await _writer.rowById(row.id);
        if (current == null || current.path == target) continue;
        if (current.path != from && allListed.contains(current.path)) continue;
        if (await _writer.rowByPath(accountId, target) != null) continue;
        await _writer.serverPathChanged(accountId, current.path, target);
      } else if ((await _writer.rowById(row.id))?.path != target) {
        continue;
      }
      if (how == 'MAILBOXID' &&
          await _deleteFollows(accountId, row, from: from, to: target)) {
        followedDeletes.add(row.id);
      }
      if (carried(from, target)) continue;
      final recognisedBy = how == 'MAILBOXID'
          ? 'its server folder id (MAILBOXID $id), whatever its UIDVALIDITY '
              'and contents'
          : 'its $how';
      unawaited(
        _appLogger?.warn(
          'mailbox.renamed_elsewhere',
          'The folder "$from" is "$target" on the server now (renamed or '
              'moved by another client, recognised by $recognisedBy); its '
              'mail and the changes queued for it follow',
          accountId: accountId,
          mailboxPath: target,
          data: {
            'from': from,
            'to': target,
            'by': how,
            if (id != null) 'mailboxId': id,
          },
        ),
      );
    }
    final after = await (_db.select(_db.mailboxes)
          ..where((t) => t.accountId.equals(accountId)))
        .get();
    // A folder the user deleted that moved without its own id match (a
    // subfolder its parent's follow took along): its delete is not taken
    // along (#1340).
    for (final r in after) {
      final old = before[r.id];
      if (old == null || old == r.path || followedDeletes.contains(r.id)) {
        continue;
      }
      final delete = await _queuedDeleteOf(r.id);
      if (delete == null) continue;
      await _failDeleteNotFollowed(
        accountId,
        delete,
        from: old,
        to: [r.path],
        reason: _NotFollowed.carried,
      );
    }
    // A replaced folder whose id is listed nowhere while ids are missing:
    // held (its id kept) until it has been so for [_pruneMinAge] and
    // [_pruneMinListings] listings, as the #1312 marks; then the new id is
    // taken ([MailboxStateWriter.writeServer]: `mailbox.id_changed`), so a
    // STATUS that always fails cannot keep a listing in doubt for good.
    final unsettled = [
      for (final r in after)
        if (byId && !idsComplete)
          if (r.srvMailboxId case final id?)
            if (listedIdAt(r.path) case final now? when now != id) r,
    ];
    final aged = await _ageReplaced(accountId, unsettled);
    // Ids missing (a STATUS failed, or ids were refused on the way) while
    // a cached folder with an id is gone or replaced: it may be at a path
    // whose id did not come.
    final unsure = supportsMailboxIds(client.serverInfo) &&
        !idsComplete &&
        (unsettled.any((r) => !aged.contains(r.id)) ||
            vanished.any((v) => v.srvMailboxId != null));
    return (
      moved: {
        for (final r in after)
          if (before[r.id] case final old? when old != r.path) r.path,
      },
      hold: {
        for (final r in unsettled)
          if (!aged.contains(r.id)) r.path,
      },
      doubt: blocked.isNotEmpty
          ? 'a folder renamed elsewhere waits for a path'
          : unsure
              ? 'folder ids incomplete'
              : null,
    );
  }

  /// Whether a new folder of a listing in doubt ([listed], its STATUS) is
  /// stored anyway: its id is known and no cached folder has it, so it is
  /// no cached folder whose id did not come.
  bool _storableInDoubt(
    _ListedStatus listed,
    Set<String> cachedIds,
    imap.ImapClient client,
  ) {
    final id = listed.status?.mailboxId;
    return _idsUsable(client) && id != null && !cachedIds.contains(id);
  }

  /// `sync_states` key (per account) of the cached folders a listing found
  /// replaced at their path while folder ids were missing (#1315): row id,
  /// since when, and by how many listings ([_ageReplaced]).
  static const _pendingReplaceKey = 'Mailbox:PendingReplace';

  /// Records that the rows [unsettled] were replaced at their paths in one
  /// more listing (marks of other rows are dropped) and returns the ids of
  /// those replaced for at least [_pruneMinAge] and [_pruneMinListings]
  /// listings.
  Future<Set<String>> _ageReplaced(
    String accountId,
    List<MailboxRow> unsettled,
  ) async {
    final raw = await _loadSyncState(accountId, _pendingReplaceKey);
    var marks = <String, _Missing>{};
    if (raw != null) {
      try {
        marks = {
          for (final MapEntry(:key, :value)
              in (jsonDecode(raw) as Map<String, dynamic>).entries)
            key: _missingFromJson(value as Map<String, dynamic>),
        };
      } catch (_) {}
    }
    final now = _now();
    final next = <String, _Missing>{
      for (final r in unsettled)
        r.id: switch (marks[r.id]) {
          final m? => (since: m.since, listings: m.listings + 1),
          null => (since: now, listings: 1),
        },
    };
    if (next.isEmpty) {
      if (raw != null) await _forgetSyncState(accountId, _pendingReplaceKey);
      return const {};
    }
    await _saveSyncState(
      accountId,
      _pendingReplaceKey,
      jsonEncode({
        for (final MapEntry(:key, :value) in next.entries)
          key: {
            'since': value.since.toUtc().toIso8601String(),
            'listings': value.listings,
          },
      }),
    );
    return {
      for (final MapEntry(:key, :value) in next.entries)
        if (now.difference(value.since) >= _pruneMinAge &&
            value.listings >= _pruneMinListings)
          key,
    };
  }

  /// A folder that cannot be selected: `\Noselect` or `\NonExistent`.
  static bool _unselectable(imap.Mailbox mb) =>
      mb.isNotSelectable || mb.hasFlag(imap.MailboxFlag.nonExistent);

  /// Whether [client]'s server gives folder ids and none was refused on
  /// this connection ([_status]).
  bool _idsUsable(imap.ImapClient client) =>
      supportsMailboxIds(client.serverInfo) &&
      !(_mailboxIdsRefused[client] ?? false);

  /// `STATUS` of [box] for [flags], with the folder's `MAILBOXID` when the
  /// server gives folder ids ([supportsMailboxIds]; #1315). A server that
  /// advertises them but refuses the item while a plain `STATUS` of the
  /// folder works is asked without it on this connection from then on.
  Future<ImapFolderStatus> _status(
    imap.ImapClient client,
    imap.Mailbox box,
    List<imap.StatusFlags> flags,
  ) async {
    Future<ImapFolderStatus> plain() async {
      final status = await client.statusMailbox(box, flags);
      return (
        messages: status.messagesExists,
        unseen: status.messagesUnseen,
        uidValidity: status.uidValidity,
        mailboxId: null,
      );
    }

    if (!supportsMailboxIds(client.serverInfo) ||
        (_mailboxIdsRefused[client] ?? false)) {
      return plain();
    }
    try {
      return await _statusWithMailboxId(client, box, flags);
    } catch (e) {
      if (!client.isConnected) rethrow;
      // The folder's own failure (gone, say) fails the plain one too.
      final status = await plain();
      _mailboxIdsRefused[client] = true;
      log('STATUS with MAILBOXID refused for ${box.path}: $e');
      unawaited(
        _appLogger?.warn(
          'mailbox.mailbox_ids_refused',
          'The server advertises folder ids (OBJECTID) but did not give the '
              'MAILBOXID of "${box.path}" while a plain STATUS works: this '
              'listing goes on without folder ids',
          mailboxPath: box.path,
          error: e,
        ),
      );
      return status;
    }
  }

  /// The delete of mailbox [mailboxId] queued, being sent or stuck, or null.
  Future<PendingChangeRow?> _queuedDeleteOf(String mailboxId) =>
      (_db.select(_db.pendingChanges)
            ..where(
              (t) =>
                  t.resourceType.equals(mailboxResourceType) &
                  t.resourceId.equals(mailboxId) &
                  t.changeType.equals(deleteMailboxOp) &
                  t.state.isIn(const ['pending', 'inflight', 'stuck']),
            )
            ..limit(1))
          .getSingleOrNull();

  /// Whether queued delete [op] may follow its folder to where a listing
  /// finds it by its MAILBOXID (#1340): it never reached the server (not
  /// being sent, not sent before without an answer). One that may have is
  /// never sent to another path: the folder there may be one another
  /// client made after our DELETE.
  static bool _deleteMayFollow(PendingChangeRow op) =>
      op.attempts == 0 && const ['pending', 'stuck'].contains(op.state);

  /// The listing followed [row], a folder the user deleted, by its
  /// MAILBOXID from [from] to [to] (#1340): its queued delete goes along
  /// (keyed by the row id) and is sent there by the next flush, which
  /// still refuses it if the folder got mail the delete was not confirmed
  /// for. The delete's mark says the listing followed it by its id
  /// ([mailboxOpGoneAtById]; marked gone at [from] unless a flush marked
  /// it already): the flush follows a delete only so. App Log warn
  /// `mailbox.delete_follows`. Returns whether [row] has such a delete.
  Future<bool> _deleteFollows(
    String accountId,
    MailboxRow row, {
    required String from,
    required String to,
  }) async {
    final delete = await _queuedDeleteOf(row.id);
    if (delete == null || !_deleteMayFollow(delete)) return false;
    if (MailboxStateWriter.goneAtOf(delete) == null) {
      await _writer.markGoneAt(delete.id, from);
    }
    await _writer.updateGoneAt(
      delete.id,
      (stored) => {...?stored, mailboxOpGoneAtById: true},
    );
    unawaited(
      _appLogger?.warn(
        'mailbox.delete_follows',
        'The folder "$from", which you deleted, was renamed or moved to '
            '"$to" by another client (recognised by its folder id): the '
            'delete follows it there, unless it got mail since',
        accountId: accountId,
        mailboxPath: to,
        data: {'changeId': delete.id, 'from': from, 'to': to},
      ),
    );
    return true;
  }

  /// Queued delete [delete] of the folder [from] that the listing found
  /// elsewhere, at one of [to], but does not follow (#1340), for [reason]:
  /// - [_NotFollowed.contents]: by its UIDVALIDITY or mail only, without
  ///   a folder id (a wrong guess would delete another folder);
  /// - [_NotFollowed.sentBefore]: by its id, but the delete was sent
  ///   before without an answer (folder ids are never reused, so that try
  ///   did not delete it; a delete that may have reached the server is
  ///   never sent to another path);
  /// - [_NotFollowed.carried]: moved along with its parent folder, not by
  ///   its own id.
  /// Never counted as done either (the folder is, or may be, there): it
  /// fails visibly, naming the paths, so the user can delete the folder
  /// there or discard the delete. App Log warn
  /// `mailbox.delete_not_followed`.
  Future<void> _failDeleteNotFollowed(
    String accountId,
    PendingChangeRow delete, {
    required String from,
    required List<String> to,
    required _NotFollowed reason,
  }) async {
    // Being sent: its flush settles it.
    if (delete.state == 'inflight') return;
    final stored = await _writer.updateGoneAt(delete.id, (_) => null);
    if (stored == null) return;
    final named = to.map((p) => '"$p"').join(' or ');
    final why = switch (reason) {
      _NotFollowed.contents =>
        'the folder was renamed elsewhere to $named, it seems (by its mail; '
            'the server gives no folder id to be sure)',
      _NotFollowed.sentBefore =>
        'the folder was renamed elsewhere to $named (its folder id says so), '
            'and an earlier try of this delete did not delete it',
      _NotFollowed.carried =>
        'the folder was moved to $named with its parent folder by another '
            'client, not recognised by a folder id of its own',
    };
    final text = '$why: not deleted there; delete it there again if it '
        'should go';
    if (await _writer.fail(stored, text, claimed: false) == null) return;
    unawaited(
      _appLogger?.warn(
        'mailbox.delete_not_followed',
        'The folder "$from", which you deleted, is not at that path on the '
            'server: $why. The delete is not sent there: it is kept as '
            'failed on the Pending Changes screen',
        accountId: accountId,
        mailboxPath: from,
        data: {
          'changeId': delete.id,
          'from': from,
          'to': to,
          'reason': reason.name,
        },
      ),
    );
  }

  /// How many mails are cached for the server folder [path] of [accountId].
  Future<int> _cachedMessageCount(String accountId, String path) async =>
      (await _db.customSelect(
        'SELECT COUNT(*) AS n FROM emails WHERE account_id = ?1 '
        'AND srv_mailbox_path = ?2 AND srv_gone = 0 AND is_local = 0',
        variables: [Variable.withString(accountId), Variable.withString(path)],
      ).getSingle())
          .read<int>('n');

  /// How many cached Message-IDs a rename check looks for at most.
  static const _renameProbeIds = 50;

  /// The Message-IDs cached for the server folder [path] of [accountId]
  /// (at most [_renameProbeIds]); empty when it has none or a mail without
  /// one.
  Future<List<String>> _cachedMessageIds(
    String accountId,
    String path,
  ) async {
    final rows = await _db.customSelect(
      'SELECT message_id FROM emails WHERE account_id = ?1 '
      'AND srv_mailbox_path = ?2 AND srv_gone = 0 AND is_local = 0 '
      'ORDER BY id LIMIT ?3',
      variables: [
        Variable.withString(accountId),
        Variable.withString(path),
        Variable.withInt(_renameProbeIds),
      ],
    ).get();
    final ids = [for (final r in rows) r.readNullable<String>('message_id')];
    if (ids.any((id) => id == null || id.isEmpty)) return const [];
    return ids.cast<String>();
  }

  /// Whether the server folder [path] holds a message with each of [ids].
  Future<bool> _holdsAll(
    imap.ImapClient client,
    String path,
    List<String> ids,
  ) async {
    try {
      await client.selectUnicodeMailboxByPath(path);
      for (final id in ids) {
        var found = false;
        for (final criteria in messageIdSearchCriteria(id)) {
          final result =
              await client.uidSearchMessages(searchCriteria: criteria);
          if (result.matchingSequence?.isNotEmpty ?? false) {
            found = true;
            break;
          }
        }
        if (!found) return false;
      }
      return true;
    } catch (e) {
      if (!client.isConnected) rethrow;
      return false;
    }
  }

  /// Force resync, the mark of a mark-and-sweep (SYNC-REDESIGN.md §6): no
  /// mailbox row is deleted (they keep their ids, and the ops naming them
  /// stay valid). The JMAP listing state is forgotten, so the next listing
  /// is a complete `Mailbox/get`; that listing, like every IMAP `LIST`,
  /// writes each folder it lists and prunes the cached ones it does not
  /// ([_prune]: [MailboxStateWriter.prunable] keeps a folder created
  /// offline or one a later read or ack wrote).
  @override
  Future<void> clearForResync(String accountId) => (_db.delete(_db.syncStates)
        ..where(
          (t) =>
              t.accountId.equals(accountId) & t.resourceType.equals('Mailbox'),
        ))
      .go();

  /// Removes any locally cached mailbox for [accountId] whose `path` is not
  /// in [keepPaths] (paths the server still advertises), with the related
  /// emails, threads and sync checkpoints ([removeLocalMailbox]); the
  /// queued changes naming it fail and stay listed. A listing that started
  /// at [readSeq] removes nothing created offline, nor a folder a later
  /// read or ack wrote (just created or renamed): [MailboxStateWriter.prunable].
  ///
  /// A listing that may be a server or connection glitch is not trusted
  /// (#1312, [_untrustedReason]): it is empty, leaves out the inbox or a
  /// folder with a role, or leaves out at least 2 cached server folders
  /// that are more than half of them. The folders it left out are kept and
  /// marked in `sync_states` ([pendingPruneKey]: since when, and by how many
  /// listings). A marked folder that a later untrusted listing leaves out
  /// again is asked about on its own ([check]: IMAP `STATUS`, JMAP
  /// `Mailbox/get` of its id): removed when the server says it is gone
  /// (`NONEXISTENT`, `notFound`); kept when it is there; when the answer
  /// says neither, removed only once it has been missing for at least
  /// [_pruneMinAge] and [_pruneMinListings] listings, so a glitch that
  /// outlasts a sync interval does not confirm itself. The IMAP INBOX is
  /// never removed (RFC 3501: every account has one). A listing that lists
  /// a marked folder again clears its mark (App Log info
  /// `mailbox.listing_untrusted_cleared`); App Log warn
  /// `mailbox.listing_untrusted` gives the counts of an untrusted one.
  ///
  /// Returns whether the listing was [trusted] (no reason to doubt it) and
  /// whether it is [settled] (no folder it left out is kept).
  Future<({bool trusted, bool settled})> _prune(
    String accountId,
    Set<String> keepPaths,
    int readSeq, {
    required bool jmap,
    required Future<_FolderCheck> Function(String path) check,
    String? doubt,
  }) async {
    final candidates = await _writer.prunable(accountId, keepPaths, readSeq);
    final reason = candidates.isNotEmpty && doubt != null
        ? doubt
        : await _untrustedReason(accountId, keepPaths, candidates);
    bool neverRemoved(MailboxRow r) => !jmap && r.path.toUpperCase() == 'INBOX';
    // The server is asked (network) before the marks are read and written
    // in one transaction: only about folders an earlier listing marked.
    final checks = <String, _FolderCheck>{};
    if (reason != null) {
      final marked = await _loadPendingPrune(accountId);
      for (final r in candidates) {
        if (!marked.containsKey(r.path) || neverRemoved(r)) continue;
        checks[r.path] = await check(r.path);
      }
    }
    final now = _now();
    final remove = <MailboxRow>[];
    final held = <MailboxRow>[];
    final confirmed = <String>[];
    final aged = <String>[];
    final present = <String>[];
    final cleared = <String>[];
    // One transaction: a concurrent listing (the folder diagnostics screen)
    // reads the marks this one wrote, never a half.
    await _db.transaction(() async {
      final marks = await _loadPendingPrune(accountId);
      final next = <String, _Missing>{};
      for (final r in candidates) {
        final mark = marks[r.path];
        final missing = mark == null
            ? (since: now, listings: 1)
            : (since: mark.since, listings: mark.listings + 1);
        if (reason == null && !neverRemoved(r)) {
          remove.add(r);
          continue;
        }
        if (mark != null && !neverRemoved(r)) {
          final verdict = checks[r.path] ?? _FolderCheck.unknown;
          if (verdict == _FolderCheck.gone) {
            confirmed.add(r.path);
            remove.add(r);
            continue;
          }
          if (verdict == _FolderCheck.present) present.add(r.path);
          if (verdict == _FolderCheck.unknown &&
              now.difference(missing.since) >= _pruneMinAge &&
              missing.listings >= _pruneMinListings) {
            aged.add(r.path);
            remove.add(r);
            continue;
          }
        }
        next[r.path] = missing;
        held.add(r);
      }
      for (final path in marks.keys) {
        if (keepPaths.contains(path)) cleared.add(path);
      }
      await _savePendingPrune(accountId, next);
    });
    if (reason != null) {
      unawaited(
        _appLogger?.warn(
          'mailbox.listing_untrusted',
          'The server listed ${keepPaths.length} folder(s) and left out '
              '${candidates.length} cached one(s) ($reason): this may be a '
              'glitch, so ${held.length} of them are kept until the server '
              'confirms they are gone; ${remove.length} are removed '
              '(${confirmed.length} confirmed gone, ${aged.length} missing '
              'for ${_pruneMinAge.inMinutes} min and $_pruneMinListings '
              'listings)',
          accountId: accountId,
          data: {
            'reason': reason,
            'listed': keepPaths.length,
            'missing': candidates.length,
            'kept': held.length,
            'removed': remove.length,
            'confirmedGone': confirmed.length,
            'removedAfterWaiting': aged.length,
            'stillThere': present.length,
            'keptPaths': [for (final r in held.take(50)) r.path],
          },
        ),
      );
    }
    if (cleared.isNotEmpty) {
      unawaited(
        _appLogger?.info(
          'mailbox.listing_untrusted_cleared',
          'The server lists ${cleared.length} folder(s) again that an '
              'earlier listing left out; they were kept and are no longer '
              'marked',
          accountId: accountId,
          data: {'paths': cleared.take(50).toList()},
        ),
      );
    }
    for (final row in remove) {
      log('Mailbox "${row.path}" deleted on server — removing local cache');
      await removeLocalMailbox(
        _db,
        accountId,
        row.path,
        appLogger: _appLogger,
      );
    }
    return (trusted: reason == null, settled: held.isEmpty);
  }

  /// How long a folder an untrusted listing left out is kept at least when
  /// the server's answer about it is not definite ([_prune]).
  static const _pruneMinAge = Duration(hours: 1);

  /// How many listings (the first that left it out included) must leave out
  /// a folder before it is removed without a definite answer ([_prune]).
  static const _pruneMinListings = 3;

  /// Why a listing ([keepPaths]) that leaves out the cached folders
  /// [missing] is not trusted, or null when it is.
  Future<String?> _untrustedReason(
    String accountId,
    Set<String> keepPaths,
    List<MailboxRow> missing,
  ) async {
    if (missing.isEmpty) return null;
    if (keepPaths.isEmpty) return 'empty listing';
    if (missing.any(_isInbox)) return 'inbox missing';
    if (missing.any((r) => r.role?.isNotEmpty ?? false)) {
      return 'role folder missing';
    }
    if (missing.length < 2) return null;
    final cached = (await (_db.select(_db.mailboxes)
              ..where(
                (t) => t.accountId.equals(accountId) & t.isLocal.equals(false),
              ))
            .get())
        .length;
    if (missing.length * 2 > cached) return 'most folders missing';
    return null;
  }

  /// The account's inbox: role `inbox`, or the IMAP INBOX.
  static bool _isInbox(MailboxRow row) =>
      row.role == 'inbox' || row.path.toUpperCase() == 'INBOX';

  /// [_prune]'s question about the IMAP folder [path] a listing left out:
  /// `STATUS` of it answers (there), or fails with `NONEXISTENT` or an error
  /// a LIST confirms ([confirmImapMailboxGone]: gone); anything else says
  /// nothing.
  Future<_FolderCheck> _imapFolderCheck(
    imap.ImapClient client,
    String path,
    String separator,
  ) async {
    try {
      await client.statusMailbox(
        imap.Mailbox(
          encodedName: path,
          encodedPath: encodeImapMailboxPath(path, separator),
          pathSeparator: separator,
          flags: [],
        ),
        [imap.StatusFlags.messages],
      );
      return _FolderCheck.present;
    } catch (e) {
      if (await confirmImapMailboxGone(client, path, e)) {
        return _FolderCheck.gone;
      }
      return _FolderCheck.unknown;
    }
  }

  /// [_prune]'s question about the JMAP mailbox [id] a listing left out:
  /// `Mailbox/get` of it lists it (there) or names it in `notFound` (gone).
  Future<_FolderCheck> _jmapFolderCheck(JmapClient jmap, String id) async {
    try {
      final responses = await jmap.call([
        [
          'Mailbox/get',
          {
            'accountId': jmap.accountId,
            'ids': [id],
            'properties': ['id'],
          },
          '0',
        ],
      ]);
      final result = _responseArgs(responses, 0, 'Mailbox/get');
      final list = result['list'];
      if (list is List &&
          list.any((m) => m is Map<String, dynamic> && m['id'] == id)) {
        return _FolderCheck.present;
      }
      final notFound = result['notFound'];
      if (notFound is List && notFound.contains(id)) return _FolderCheck.gone;
      return _FolderCheck.unknown;
    } catch (_) {
      return _FolderCheck.unknown;
    }
  }

  @override
  Future<model.Mailbox> createMailboxWithRole(
    String accountId,
    String name,
    String role, {
    String? parentDisplayPath,
  }) =>
      _createMailbox(accountId, name, role, parentDisplayPath);

  @override
  Future<model.Mailbox> createMailbox(
    String accountId,
    String name, {
    String? parentDisplayPath,
  }) =>
      _createMailbox(accountId, name, null, parentDisplayPath);

  /// Creates the folder locally at once and queues its creation on the
  /// server (`create_mailbox`, SYNC-REDESIGN.md §7), offline too: the
  /// folder shows right away, mail can be moved into it (those moves wait
  /// for the create), and the next flush creates it. A server refusal (a
  /// name clash) becomes a failed change on the Pending Changes screen.
  Future<model.Mailbox> _createMailbox(
    String accountId,
    String name,
    String? role,
    String? parentDisplayPath,
  ) async {
    // Validate before any lookup, so a bad name is never queued.
    final segments = splitFolderName(name);
    final parent = await _findParent(accountId, parentDisplayPath);
    final row = await _writer.createLocal(
      accountId: accountId,
      segments: segments,
      role: role,
      parent: parent,
    );
    unawaited(
      _appLogger?.info(
        'mailbox.create',
        'Created folder "${segments.join('/')}"; queued for the server',
        accountId: accountId,
        mailboxPath: row.path,
        data: {'name': name, if (role != null) 'role': role},
      ),
    );
    _queuedCtrl.add(accountId);
    return _toModel(row);
  }

  /// Splits a user-typed folder [name] on `/` into its hierarchy segments, so
  /// `Projects/2026` means "2026 inside Projects" on every protocol — IMAP
  /// joins the segments with the server's hierarchy delimiter, JMAP creates
  /// one mailbox per segment chained by `parentId`.
  ///
  /// Throws [ArgumentError] for an empty name or an empty segment
  /// (`a//b`, a leading or trailing `/`).
  static List<String> splitFolderName(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(name, 'name', 'Folder name must not be empty');
    }
    final segments = trimmed.split('/').map((s) => s.trim()).toList();
    if (segments.any((s) => s.isEmpty)) {
      throw ArgumentError.value(
        name,
        'name',
        'Folder name must not contain an empty part '
            '(no leading, trailing or double "/")',
      );
    }
    return segments;
  }

  /// Looks up the local mailbox row whose `displayPath` matches
  /// [parentDisplayPath]. Throws when a non-null displayPath does not resolve —
  /// creating a child under a parent that isn't in the local cache would leave
  /// the new mailbox unreachable in the UI's tree.
  Future<MailboxRow?> _findParent(
    String accountId,
    String? parentDisplayPath,
  ) async {
    if (parentDisplayPath == null || parentDisplayPath.isEmpty) return null;
    // Only a folder that shows: not one being deleted.
    final row = (await _shownRows(accountId))
        .where((r) => r.displayPath == parentDisplayPath)
        .firstOrNull;
    if (row == null) {
      throw Exception(
        'Parent mailbox "$parentDisplayPath" not found in local cache',
      );
    }
    return row;
  }

  // ── rename / delete / move ──────────────────────────────────────────────

  /// Renames the folder locally at once and queues the rename on the
  /// server (`rename_mailbox`), offline too: the new name shows right away.
  @override
  Future<model.Mailbox> renameMailbox(
    String accountId,
    String mailboxPath,
    String newName,
  ) async {
    final trimmed = newName.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(newName, 'newName', 'Name must not be empty');
    }
    if (trimmed.contains('/')) {
      throw ArgumentError.value(
        newName,
        'newName',
        'Name must not contain "/"',
      );
    }
    final row = await _requireRow(accountId, mailboxPath);
    if (row.name == trimmed) return _toModel(row);
    final renamed = await _writer.enqueueRename(row, trimmed);
    unawaited(
      _appLogger?.info(
        'mailbox.rename',
        'Renamed folder "${row.name}" to "$trimmed"; queued for the server',
        accountId: accountId,
        mailboxPath: row.path,
        data: {'from': row.name, 'to': trimmed},
      ),
    );
    _queuedCtrl.add(accountId);
    return _toModel(renamed);
  }

  /// Deletes the folder locally at once and queues the delete on the
  /// server (`delete_mailbox`, SYNC-REDESIGN.md §7, phase 5b), offline too:
  /// the folder is hidden right away; the flush deletes it once the mail
  /// changes queued before it are sent, and only then its cache goes. A
  /// refusal (mail on the server without [removeEmails], subfolders)
  /// becomes a failed change and the folder shows again.
  @override
  Future<void> deleteMailbox(
    String accountId,
    String mailboxPath, {
    bool removeEmails = false,
  }) async {
    final row = await _requireRow(accountId, mailboxPath);
    if (row.isLocal) {
      // Created offline and not on the server yet: giving up its creation
      // is all a delete needs (the changes waiting for it fail).
      await _discardLocal(row);
      return;
    }
    if (await _hasShownSubfolders(row)) {
      throw Exception(
        'The folder "${row.name}" has subfolders; delete them first',
      );
    }
    final op = await _writer.enqueueDelete(
      row,
      removeEmails: removeEmails,
      confirmedMessages:
          removeEmails ? await _confirmedMessages(accountId, row) : null,
    );
    unawaited(
      _appLogger?.info(
        'mailbox.delete',
        'Deleted folder "${row.displayPath}"'
            '${removeEmails ? ' with its mail' : ''}; queued for the server',
        accountId: accountId,
        mailboxPath: row.path,
        data: {'changeId': op, 'removeEmails': removeEmails},
      ),
    );
    _queuedCtrl.add(accountId);
  }

  /// Network-only (OFFLINE-FIRST.md rule 5): the mail is moved on the
  /// server directly, then the emptied folder's delete is queued as a user's
  /// delete is. The local copies of the moved mail go with that delete;
  /// the next sync of [intoPath] fetches them there.
  @override
  Future<int> mergeMailboxInto(
    String accountId,
    String fromPath,
    String intoPath,
  ) async {
    final from = await _requireRow(accountId, fromPath);
    final into = await _requireRow(accountId, intoPath);
    if (from.id == into.id) {
      throw ArgumentError('Cannot merge a folder into itself');
    }
    if (from.isLocal || into.isLocal) {
      throw const MergeBlockedException(
        'A folder is not on the server yet; sync first, then merge',
      );
    }
    // Rule 3: moving a mail out from under its queued change would make the
    // change fail or land on the wrong copy. A failed change counts too: the
    // user can still retry it.
    final blocking = await _unsettledChangesTouching(from);
    if (blocking > 0) {
      throw MergeBlockedException(
        '$blocking change(s) of "${from.displayPath}" are not on the server '
        'yet; sync (and retry or discard failed changes) first, then merge',
      );
    }
    final account = (await _accounts.getAccount(accountId))!;
    final password = await _accounts.getPassword(accountId);
    final moved = switch (account.type) {
      account_model.AccountType.imap =>
        await _mergeImap(account, password, from.path, into.path),
      account_model.AccountType.jmap =>
        await _mergeJmap(account, password, from.path, into.path),
    };
    unawaited(
      _appLogger?.info(
        'mailbox.merge',
        'Moved $moved mail(s) from "${from.displayPath}" into '
            '"${into.displayPath}" on the server; deleting the folder',
        accountId: accountId,
        mailboxPath: from.path,
        data: {'moved': moved, 'into': into.path},
      ),
    );
    // Without removeEmails: should mail have arrived in the folder since the
    // move, the server refuses the delete instead of losing that mail.
    await deleteMailbox(accountId, fromPath);
    return moved;
  }

  Future<int> _mergeImap(
    account_model.Account account,
    String password,
    String from,
    String into,
  ) async {
    final client = await _imapConnect(
      account,
      _effectiveUsername(account),
      password,
    );
    try {
      return await imapMoveAllMail(
        client,
        from: from,
        into: into,
        separator: await _writer.imapSeparator(account.id),
      );
    } finally {
      await closeImapClient(client);
    }
  }

  Future<int> _mergeJmap(
    account_model.Account account,
    String password,
    String from,
    String into,
  ) async {
    final jmapUrl = account.jmapUrl;
    if (jmapUrl == null || jmapUrl.isEmpty) {
      throw Exception('JMAP account ${account.id} has no jmapUrl');
    }
    final jmap = await JmapClient.connect(
      httpClient: _httpClient,
      jmapUrl: Uri.parse(jmapUrl),
      username: _effectiveUsername(account),
      password: password,
    );
    return jmapMoveAllMail(jmap, from: from, into: into);
  }

  /// The changes of [row]'s account not settled on the server (any state
  /// but acked, failed included) that touch the folder: its own folder ops,
  /// changes of a mail in it (locally or on the server), and moves into or
  /// out of it. Not a failed delete of the folder itself (the server
  /// refused it, e.g. mail arrived during an earlier merge): the delete this
  /// merge queues replaces it ([MailboxStateWriter.enqueueDelete]).
  Future<int> _unsettledChangesTouching(MailboxRow row) async {
    final result = await _db.customSelect(
      'SELECT COUNT(*) AS n FROM pending_changes p '
      "WHERE p.account_id = ?1 AND p.state <> 'acked' "
      "AND NOT (p.resource_id = ?3 AND p.state = 'failed' "
      'AND p.change_type = ?4) AND ('
      'p.resource_id = ?3 '
      'OR p.resource_id IN (SELECT id FROM emails WHERE account_id = ?1 '
      'AND (mailbox_path = ?2 OR srv_mailbox_path = ?2)) '
      'OR (json_valid(p.payload) AND ?2 IN ('
      r"json_extract(p.payload, '$.dest'), json_extract(p.payload, '$.src'), "
      r"json_extract(p.payload, '$.mailboxPath'))))",
      variables: [
        Variable.withString(row.accountId),
        Variable.withString(row.path),
        Variable.withString(row.id),
        Variable.withString(deleteMailboxOp),
      ],
      readsFrom: {_db.pendingChanges, _db.emails},
    ).getSingle();
    return result.read<int>('n');
  }

  @override
  Stream<DateTime?> watchDuplicateSentPromptAfter(String accountId) =>
      (_db.select(_db.accounts)..where((t) => t.id.equals(accountId)))
          .watchSingleOrNull()
          .map((row) => row?.duplicateSentPromptAfter)
          .distinct();

  @override
  Future<void> setDuplicateSentPromptAfter(
    String accountId,
    DateTime? at,
  ) async {
    final ids = [accountId, ...await counterpartAccountIds(accountId)];
    await (_db.update(_db.accounts)..where((t) => t.id.isIn(ids)))
        .write(AccountsCompanion(duplicateSentPromptAfter: Value(at)));
  }

  @override
  Future<List<String>> counterpartAccountIds(String accountId) async {
    final self = await _accounts.getAccount(accountId);
    if (self == null) return const [];
    final all = await _accounts.observeAccounts().first;
    return [
      for (final other in AccountComparison.counterpartsOf(self, all)) other.id,
    ];
  }

  /// How many mails the user saw in [row] when agreeing to delete them with
  /// it: the server's count, plus the mails shown there by a move into it
  /// not on the server yet. More on the server at the flush refuses the
  /// delete.
  Future<int> _confirmedMessages(String accountId, MailboxRow row) async {
    final movedIn = await _db.customSelect(
      'SELECT COUNT(*) AS n FROM emails WHERE account_id = ?1 '
      'AND mailbox_path = ?2 '
      'AND (srv_mailbox_path IS NULL OR srv_mailbox_path <> ?2)',
      variables: [
        Variable.withString(accountId),
        Variable.withString(row.path),
      ],
    ).getSingle();
    return row.totalCount + movedIn.read<int>('n');
  }

  /// Whether a folder that shows has [row] as its parent: on JMAP by the
  /// effective `parentId`, on IMAP by the display path and the account's
  /// hierarchy separator.
  Future<bool> _hasShownSubfolders(MailboxRow row) async {
    final jmap = (await _accounts.getAccount(row.accountId))?.type ==
        account_model.AccountType.jmap;
    final separator = await _writer.imapSeparator(row.accountId);
    for (final r in await _shownRows(row.accountId)) {
      if (r.id == row.id) continue;
      final child = jmap
          ? effectiveMailboxParent(
                parentId: r.parentId,
                localParent: r.localParent,
              ) ==
              row.path
          : r.displayPath.startsWith('${row.displayPath}$separator');
      if (child) return true;
    }
    return false;
  }

  /// The mailboxes of [accountId] that show (not hidden, not a failed
  /// create).
  Future<List<MailboxRow>> _shownRows(String accountId) async => [
        for (final r in await _db.customSelect(
          'SELECT m.* FROM mailboxes m WHERE m.account_id = ?1 '
          'AND ${mailboxShownSql('m')}',
          variables: [Variable.withString(accountId)],
          readsFrom: {_db.mailboxes, _db.pendingChanges},
        ).get())
          _db.mailboxes.map(r.data),
      ];

  /// Discards the queued create of local [row] (and with it the row).
  Future<void> _discardLocal(MailboxRow row) async {
    final creates = await (_db.select(_db.pendingChanges)
          ..where(
            (t) =>
                t.resourceType.equals(mailboxResourceType) &
                t.resourceId.equals(row.id) &
                t.changeType.equals(createMailboxOp),
          ))
        .get();
    for (final op in creates) {
      if (op.state == 'inflight') {
        throw Exception(
          'The folder "${row.name}" is being created on the server right '
          'now; try again in a moment',
        );
      }
      _writer.logDependents(op, await _writer.discard(op));
    }
  }

  /// Moves the folder locally at once and queues the move on the server
  /// (`move_mailbox`, phase 5b), offline too: it shows below its new
  /// parent right away, with its subfolders. A folder or parent created
  /// offline is moved once it is on the server (the move waits for it).
  @override
  Future<model.Mailbox> moveMailbox(
    String accountId,
    String mailboxPath, {
    required String? newParentDisplayPath,
  }) async {
    final row = await _requireRow(accountId, mailboxPath);
    final newParent = await _findParent(accountId, newParentDisplayPath);
    if (newParent != null && newParent.id == row.id) {
      throw Exception('Cannot move a folder into itself');
    }
    final separator = (await _accounts.getAccount(accountId))?.type ==
            account_model.AccountType.jmap
        ? '/'
        : await _writer.imapSeparator(accountId);
    if (newParent != null &&
        newParent.displayPath.startsWith('${row.displayPath}$separator')) {
      throw Exception('Cannot move a folder into one of its descendants');
    }
    final (row: moved, op: op) =
        await _writer.enqueueMove(row, newParent?.path);
    unawaited(
      _appLogger?.info(
        'mailbox.move',
        'Moved folder "${row.displayPath}" to '
            '"${newParent?.displayPath ?? '(top level)'}"'
            '${op == null ? ' (back where the server has it)' : ''}; '
            'queued for the server',
        accountId: accountId,
        mailboxPath: row.path,
        data: {'changeId': op, 'parent': newParent?.path},
      ),
    );
    _queuedCtrl.add(accountId);
    return _toModel(moved);
  }

  @override
  Future<bool> undoFolderChange(String accountId, String mailboxId) async {
    final row = await _writer.rowById(mailboxId);
    if (row == null || row.accountId != accountId) return false;
    final undo = await _writer.undoLatest(row);
    unawaited(
      _appLogger?.info(
        'mailbox.undo',
        switch (undo) {
          MailboxUndo.nothing => 'Nothing to undo for folder "${row.name}"',
          MailboxUndo.cancelled =>
            'Undid the folder change of "${row.name}" before it was sent',
          MailboxUndo.reversed =>
            'Moving folder "${row.name}" back; queued for the server',
          MailboxUndo.tooLate => 'Could not undo deleting folder '
              '"${row.name}": the delete may have reached the server',
          MailboxUndo.sending => 'Could not undo deleting folder '
              '"${row.name}": the delete is being sent right now; if the '
              'server refuses it, the folder shows again',
        },
        accountId: accountId,
        mailboxPath: row.path,
      ),
    );
    if (undo == MailboxUndo.reversed) _queuedCtrl.add(accountId);
    return undo != MailboxUndo.tooLate && undo != MailboxUndo.sending;
  }

  Future<MailboxRow> _requireRow(String accountId, String mailboxPath) async {
    final row = await (_db.select(_db.mailboxes)
          ..where(
            (t) => t.accountId.equals(accountId) & t.path.equals(mailboxPath),
          )
          ..limit(1))
        .getSingleOrNull();
    if (row == null) {
      throw Exception('Mailbox "$mailboxPath" not found in local cache');
    }
    return row;
  }
}

const folderHasMailText =
    'the folder is not empty on the server any more — reload the folder '
    'list and confirm deleting its mail';

/// A readable sentence for a `Mailbox/set` SetError (RFC 8620 §5.3,
/// RFC 8621 §2.5), keeping the raw type in brackets for bug reports.
String jmapMailboxSetErrorText(Map<String, dynamic> err) {
  final type = err['type'];
  final reason = switch (type) {
    'mailboxHasChild' => 'the folder still has subfolders on the server',
    'mailboxHasEmail' => folderHasMailText,
    'notFound' => 'the folder no longer exists on the server',
    'forbidden' => 'the server does not allow changing this folder',
    'alreadyExists' => 'a folder with this name already exists',
    'invalidProperties' => 'the server rejected the new name or place',
    _ => err['description'] as String? ?? 'the server refused',
  };
  // The server's own words, when it gave some the sentence does not hold.
  final description = err['description'];
  final detail =
      description is String && description != reason ? ': $description' : '';
  return '$reason ($type$detail)';
}

/// The enough_mail [imap.Mailbox] for the folder at [path], for RENAME and
/// DELETE, with the server's hierarchy [separator]. The stored `path` is the
/// decoded Unicode form, but enough_mail writes `encodedPath` verbatim, so
/// it is re-encoded to modified UTF-7 first (#633).
imap.Mailbox imapMailboxFor(String path, String separator) {
  final encodedPath = encodeImapMailboxPath(path, separator);
  final leafIndex = encodedPath.lastIndexOf(separator);
  return imap.Mailbox(
    encodedName:
        leafIndex == -1 ? encodedPath : encodedPath.substring(leafIndex + 1),
    encodedPath: encodedPath,
    flags: <imap.MailboxFlag>[],
    pathSeparator: separator,
  );
}

/// The IMAP hierarchy separator of a LIST answer [listed]: the one the
/// server gives its folders; `/` when it gives none. The one source of the
/// separator: sync records it ([MailboxStateWriter.recordImapSeparator]),
/// and subfolder paths, display paths, renames and the folder flush all go
/// by it.
String imapSeparatorOf(List<imap.Mailbox> listed) {
  for (final m in listed) {
    if (m.pathSeparator.isNotEmpty) return m.pathSeparator;
  }
  return '/';
}

/// The name of the top-level folder the app keeps its own data in
/// (ENCRYPTED-OBJECTS.md §3), and of its subfolders.
const appDataRootName = 'SharedInbox';
const appDataChildNames = ['Keys', 'Data'];

/// The app data folders among the IMAP paths [listed]: `SharedInbox` and
/// its `Keys` and `Data` subfolders, joined with the server's hierarchy
/// [separator] (#1364), at the top level or under the personal NAMESPACE
/// [prefix] (e.g. `INBOX.`, #1370). By full path only: a `Work/SharedInbox`
/// or an unknown `SharedInbox/Foo` is an ordinary folder.
Set<String> imapAppDataFolderPaths(
  Iterable<String> listed,
  String separator, {
  String prefix = '',
}) {
  final wanted = {
    for (final p in {'', prefix}) ...{
      '$p$appDataRootName',
      for (final child in appDataChildNames)
        '$p$appDataRootName$separator$child',
    },
  };
  return {
    for (final path in listed)
      if (wanted.contains(path)) path,
  };
}

/// The JMAP mailbox ids of the app data folders among the cached [rows]:
/// the top-level mailbox `SharedInbox` without a role, and its direct
/// children `Keys` and `Data` (#1364). By the server's names and parent
/// chain, never a name alone; a folder created offline is not one yet.
Set<String> jmapAppDataFolderIds(Iterable<MailboxRow> rows) {
  final roots = {
    for (final r in rows)
      if (!r.isLocal &&
          r.parentId == null &&
          r.role == null &&
          r.srvName == appDataRootName)
        r.path,
  };
  return {
    ...roots,
    for (final r in rows)
      if (!r.isLocal &&
          roots.contains(r.parentId) &&
          appDataChildNames.contains(r.srvName))
        r.path,
  };
}

/// [imapSeparatorOf] the server's LIST over [client].
Future<String> imapPathSeparator(imap.ImapClient client) async =>
    imapSeparatorOf(await client.listMailboxes());

/// Deletes the local cache rows that belong to a single mailbox that no
/// longer exists on the server.
///
/// Removes the row in `mailboxes`, every `threads` row, the IMAP
/// per-mailbox checkpoint in `sync_states`. Queued `pending_changes` whose
/// JSON payload references the path as `mailboxPath`, `src` or `dest` are
/// not deleted but marked failed (they can no longer apply, and must not
/// protect anything from sync), so the user sees them on the Pending Changes
/// screen; each is logged to [appLogger] as a warning. The mails the server
/// had in the folder are marked gone and deleted unless a change is still
/// in flight or acked for them ([EmailStateWriter.markFolderGone]); a mail
/// the user moved into the folder shows in its source again, where the
/// server still has it (its failed move no longer folds, #1239).
/// Idempotent — safe to call when nothing matches.
Future<void> removeLocalMailbox(
  AppDatabase db,
  String accountId,
  String path, {
  AppLogger? appLogger,
  bool deletedByUser = false,
}) async {
  final folders = MailboxStateWriter(db, appLogger: appLogger);
  final cachedFolder = await folders.rowByPath(accountId, path);
  // A folder created offline has no server copy that could be gone: a
  // SELECT or listing that misses it says nothing about it.
  if (cachedFolder?.isLocal ?? false) {
    log('Not removing "$path": created offline, not on the server yet');
    return;
  }
  final why = deletedByUser ? 'folder deleted' : 'folder removed on the server';
  final failed = <PendingChangeRow>[];
  var kept = <String>{};
  var removed = 0;
  final writer = EmailStateWriter(db, appLogger: appLogger);
  await db.transaction(() async {
    await (db.delete(db.threads)
          ..where(
            (t) => t.accountId.equals(accountId) & t.mailboxPath.equals(path),
          ))
        .go();
    await (db.delete(db.syncStates)
          ..where(
            (t) =>
                t.accountId.equals(accountId) &
                t.resourceType.equals('IMAP:$path'),
          ))
        .go();

    // pending_changes payloads are protocol-specific JSON; fail any queued
    // row referring to the gone path so the queue doesn't keep retrying.
    final pending = await (db.select(db.pendingChanges)
          ..where(
            (t) =>
                t.accountId.equals(accountId) &
                t.state.isIn(const ['pending', 'stuck', 'parked']),
          ))
        .get();
    for (final row in pending) {
      Map<String, dynamic> payload;
      try {
        payload = jsonDecode(row.payload) as Map<String, dynamic>;
      } catch (_) {
        continue;
      }
      final refs = [payload['mailboxPath'], payload['src'], payload['dest']];
      if (!refs.contains(path)) continue;
      await (db.update(db.pendingChanges)..where((t) => t.id.equals(row.id)))
          .write(
        PendingChangesCompanion(
          state: const Value('failed'),
          lastError: Value(why),
        ),
      );
      failed.add(row);
    }
    // The folder's own queued changes (a rename) can no longer apply
    // either, nor what waits for them.
    failed.addAll(await folders.failOpsOfRemoved(accountId, path, why));
    // A failed change no longer folds: a mail it showed elsewhere shows the
    // server's folder and read/star/snooze state again.
    final shownElsewhere = await writer.refoldAll([
      for (final row in failed)
        if (row.resourceType != mailboxResourceType) row.resourceId,
    ]);
    // Their shadows on a counterpart account go with them.
    shownElsewhere.addAll((await writer.dropOrphanedShadows()).keys);
    (kept: kept, removed: removed) =
        await writer.markFolderGone(accountId, path);
    for (final row in await (db.select(db.emails)
          ..where((t) => t.id.isIn(shownElsewhere)))
        .get()) {
      await refreshThreadAggregate(
        db,
        accountId,
        row.mailboxPath,
        row.threadId ?? row.id,
      );
    }

    await folders.deleteRow(accountId, path);
  });
  if (!deletedByUser && (cachedFolder != null || removed > 0)) {
    // The folder and the mail cached for it vanish from the app: say so
    // (a SELECT error read as "no such folder", a listing without it, a
    // JMAP `destroyed`).
    unawaited(
      appLogger?.warn(
        'mailbox.removed_gone',
        'The folder "$path" is gone on the server (deleted there, maybe '
            'through another account of the same mailbox or another client): '
            'removed it and the $removed mail(s) cached for it',
        accountId: accountId,
        mailboxPath: path,
        data: {'removedEmails': removed, 'kept': kept.length},
      ),
    );
  }
  if (kept.isNotEmpty) {
    unawaited(
      appLogger?.warn(
        'email.server_gone_with_changes',
        'The folder "$path" was removed on the server: ${kept.length} '
            'mail(s) of it are kept, hidden, while a change of them is being '
            'sent or confirmed',
        accountId: accountId,
        mailboxPath: path,
        data: {'emailIds': kept.take(100).toList()},
      ),
    );
  }
  for (final row in failed) {
    unawaited(
      appLogger?.warn(
        'pending_change.folder_removed',
        'Could not apply a queued ${row.changeType} change — the folder '
            '"$path" ${deletedByUser ? 'was deleted' : 'was removed on the '
                'server'}; kept on the Pending Changes screen',
        accountId: accountId,
        emailId:
            row.resourceType == mailboxResourceType ? null : row.resourceId,
        data: {'changeType': row.changeType, 'mailboxPath': path},
      ),
    );
  }
}
