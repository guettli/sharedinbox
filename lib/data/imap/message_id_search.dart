import 'package:enough_mail/enough_mail.dart' as imap;
import 'package:sharedinbox/core/utils/message_id_utils.dart';

/// The `UID SEARCH` criteria that find a message by [messageId], tried in
/// order: some servers (e.g. Exchange) only match the exact header token,
/// so a bare id is also tried in its angle-bracketed form (and vice versa).
/// RFC 3501 SEARCH HEADER takes an astring for the value; quoting is safe
/// for typical Message-ID syntax (no embedded quotes or backslashes).
List<String> messageIdSearchCriteria(String messageId) {
  final bare = messageId.startsWith('<') && messageId.endsWith('>')
      ? messageId.substring(1, messageId.length - 1)
      : messageId;
  return [
    for (final candidate in {messageId, bare, '<$bare>'})
      'HEADER Message-ID ${_quote(candidate)}',
  ];
}

String _quote(String value) =>
    '"${value.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"';

/// UIDs in the selected folder whose Message-ID is [messageId].
///
/// Tries `UID SEARCH HEADER Message-ID` first. An empty answer is only
/// trusted when header search demonstrably works on this server
/// ([_headerSearchWorks]): a server that does not index headers answers
/// every such search with nothing (Stalwart 1.x unless `x:Search`
/// `indexEmailFields` includes `headers`), and callers would take that for
/// "the mail is gone" — e.g. drop a queued move. Then the folder's
/// Message-ID headers are read instead.
///
/// Errors (incl. a server refusing HEADER search) reach the caller.
Future<List<int>> uidsByMessageId(
  imap.ImapClient client,
  String messageId,
) async {
  for (final criteria in messageIdSearchCriteria(messageId)) {
    final hits = await _search(client, criteria);
    if (hits.isNotEmpty) return hits;
  }
  final target = normaliseMessageId(messageId);
  if (target == null) return const [];
  return _confirmNone(
    client,
    'Message-ID',
    (value) => normaliseMessageId(value) == target,
  );
}

/// UIDs in the selected folder with header [name] (e.g. an `X-` header of
/// the app's own) set to [value]; like [uidsByMessageId], an empty search
/// is checked against the headers when header search does not work.
Future<List<int>> uidsByHeader(
  imap.ImapClient client,
  String name,
  String value,
) async {
  final hits = await _search(client, 'HEADER $name ${_quote(value)}');
  if (hits.isNotEmpty) return hits;
  return _confirmNone(client, name, (v) => v.trim() == value);
}

/// Per connection: header search found the newest message by its
/// Message-ID once, so an empty answer on it can be trusted. Only "works"
/// is remembered: a failed probe can also be an index that lags behind a
/// mail just appended, which a later probe gets right.
final _headerSearchVerified = Expando<bool>('headerSearchVerified');

/// How many of the newest messages the probe looks at for one with a
/// Message-ID.
const _probeMessages = 5;

/// UIDs per `UID FETCH` of the header scan.
const _scanChunk = 500;

Future<List<int>> _search(imap.ImapClient client, String criteria) async {
  final result = await client.uidSearchMessages(searchCriteria: criteria);
  return result.matchingSequence?.toList() ?? const <int>[];
}

/// The UIDs whose header [name] [matches], after a search for them found
/// none: none when the folder is empty or header search works, otherwise
/// whatever reading the headers finds.
Future<List<int>> _confirmNone(
  imap.ImapClient client,
  String name,
  bool Function(String value) matches,
) async {
  final all = await _search(client, 'ALL');
  if (all.isEmpty) return const [];
  if (await _headerSearchWorks(client, all)) return const [];
  final found = <int>[];
  for (var i = 0; i < all.length; i += _scanChunk) {
    final chunk = all.sublist(i, (i + _scanChunk).clamp(0, all.length));
    final fetched = await client.uidFetchMessages(
      imap.MessageSequence.fromIds(chunk, isUid: true),
      '(UID BODY.PEEK[HEADER.FIELDS (${name.toUpperCase()})])',
    );
    for (final msg in fetched.messages) {
      final uid = msg.uid;
      final value = msg.getHeaderValue(name);
      if (uid == null || value == null || !matches(value)) continue;
      found.add(uid);
    }
  }
  return found..sort();
}

/// Whether `SEARCH HEADER Message-ID` finds one of the newest messages of
/// the selected folder ([uids]: all of its UIDs) by its own Message-ID.
/// False when none of them has a Message-ID: unknown counts as not working,
/// which costs a scan but never loses a mail.
Future<bool> _headerSearchWorks(imap.ImapClient client, List<int> uids) async {
  if (_headerSearchVerified[client] == true) return true;
  final newest = ([...uids]..sort()).reversed.take(_probeMessages).toList();
  final fetched = await client.uidFetchMessages(
    imap.MessageSequence.fromIds(newest, isUid: true),
    '(UID BODY.PEEK[HEADER.FIELDS (MESSAGE-ID)])',
  );
  for (final msg in fetched.messages) {
    final uid = msg.uid;
    final id = normaliseMessageId(msg.getHeaderValue('Message-ID'));
    if (uid == null || id == null) continue;
    for (final criteria in messageIdSearchCriteria(id)) {
      if (!(await _search(client, criteria)).contains(uid)) continue;
      _headerSearchVerified[client] = true;
      return true;
    }
    return false;
  }
  return false;
}
