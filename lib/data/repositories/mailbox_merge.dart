import 'dart:math' show min;

import 'package:enough_mail/enough_mail.dart' as imap;

import 'package:sharedinbox/data/imap/mailbox_path_codec.dart';
import 'package:sharedinbox/data/jmap/jmap_client.dart';

/// The server side of `MailboxRepository.mergeMailboxInto`: moves every mail
/// of one folder into another, in batches. Network-only by nature (the mail
/// is not all cached, and the move has to happen where the server's
/// features see it), so it runs directly instead of through the queue.

/// Upper bound on the mails moved by one `UID MOVE` or one `Email/set`, as
/// the queued moves do (`_maxImapMoveBatch`, `_jmapGetBatchSize`): far
/// below any server's `maxObjectsInSet`, and short command lines.
const mergeMoveBatch = 50;

/// Moves every mail of the IMAP folder [from] into [into] (decoded paths,
/// [separator] the account's hierarchy separator, for the SELECT) with
/// `UID MOVE`. Returns
/// the number of mails moved.
Future<int> imapMoveAllMail(
  imap.ImapClient client, {
  required String from,
  required String into,
  required String separator,
}) async {
  await client.selectMailboxByPath(encodeImapMailboxPath(from, separator));
  final found = await client.uidSearchMessages(searchCriteria: 'ALL');
  final uids = found.matchingSequence?.toList() ?? const <int>[];
  final target = imapMoveTargetPath(client, into);
  for (var i = 0; i < uids.length; i += mergeMoveBatch) {
    await client.uidMove(
      imap.MessageSequence.fromIds(
        uids.sublist(i, min(i + mergeMoveBatch, uids.length)),
        isUid: true,
      ),
      targetMailboxPath: target,
    );
  }
  return uids.length;
}

/// Moves every mail of the JMAP mailbox [from] into [into] (mailbox ids):
/// `Email/query` for a batch of the mails still in [from], then one
/// `Email/set` that takes each out of [from] and puts it into [into] (a mail
/// that is in other mailboxes too stays there). Returns the number of mails
/// moved.
Future<int> jmapMoveAllMail(
  JmapClient jmap, {
  required String from,
  required String into,
}) async {
  final moved = <String>{};
  while (true) {
    // Always from position 0: the mails moved so far left the folder.
    final query = _args(
      await jmap.call([
        [
          'Email/query',
          {
            'accountId': jmap.accountId,
            'filter': {'inMailbox': from},
            'limit': mergeMoveBatch,
          },
          'q',
        ],
      ]),
      'Email/query',
    );
    final ids = (query['ids'] as List<dynamic>? ?? const []).cast<String>();
    if (ids.isEmpty) return moved.length;
    // A server that answers every update but keeps the mail in place would
    // loop here forever: stop at the first mail seen twice.
    if (ids.any(moved.contains)) {
      throw JmapException(
        'The server kept mail in the folder after moving it',
      );
    }
    final set = _args(
      await jmap.call([
        [
          'Email/set',
          {
            'accountId': jmap.accountId,
            'update': {
              for (final id in ids)
                id: {'mailboxIds/$from': null, 'mailboxIds/$into': true},
            },
          },
          's',
        ],
      ]),
      'Email/set',
    );
    final notUpdated = set['notUpdated'] as Map<String, dynamic>? ?? const {};
    if (notUpdated.isNotEmpty) {
      final first = notUpdated.values.first as Map<String, dynamic>?;
      final reason = '${first?['type']} ${first?['description'] ?? ''}';
      throw JmapException(
        'The server refused to move ${notUpdated.length} mail(s): '
        '${reason.trim()}',
      );
    }
    moved.addAll(ids);
  }
}

/// The arguments of the single response in [responses], which answers
/// [method]; a method error throws.
Map<String, dynamic> _args(List<dynamic> responses, String method) {
  final triple = responses.single as List<dynamic>;
  final args = triple[1] as Map<String, dynamic>;
  if (triple[0] == 'error') {
    throw JmapException('$method error: ${args['type']}');
  }
  return args;
}
