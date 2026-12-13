// ignore_for_file: implementation_imports
import 'package:enough_mail/enough_mail.dart';
import 'package:enough_mail/src/private/imap/command.dart';
import 'package:enough_mail/src/private/imap/imap_response.dart';
import 'package:enough_mail/src/private/imap/response_parser.dart';
import 'package:sharedinbox/data/imap/imap_errors.dart';

/// The capability of a server that takes `CREATE … (USE (…))` (RFC 6154 §3).
const createSpecialUseCapability = 'CREATE-SPECIAL-USE';

/// The RFC 6154 special-use attribute of the app's folder [role], or null
/// for a role that has none (e.g. `snoozed`).
String? imapSpecialUseOf(String? role) => switch (role) {
      'archive' => r'\Archive',
      'drafts' => r'\Drafts',
      'junk' => r'\Junk',
      'sent' => r'\Sent',
      'trash' => r'\Trash',
      _ => null,
    };

/// `CREATE` of the folder at [path] (as `imapTargetPath` gives it) over
/// [client]. A folder of a [role] with a special-use attribute goes with
/// `(USE (\Archive))` & co. (RFC 6154 §3, §5.2) when the server advertises
/// [createSpecialUseCapability], so the server and every other client know
/// it as that folder, not only this app by its name. enough_mail has no
/// such form: the raw command goes out. A server that refuses it (`NO`,
/// `BAD`: e.g. another folder has that attribute) gets the plain `CREATE`.
Future<void> createImapFolder(
  ImapClient client,
  String path, {
  String? role,
}) async {
  final use = imapSpecialUseOf(role);
  if (use != null && client.serverInfo.supports(createSpecialUseCapability)) {
    try {
      await client.sendCommand<bool>(
        Command(
          'CREATE ${_quotedWirePath(client, path)} (USE ($use))',
          writeTimeout: client.defaultWriteTimeout,
          responseTimeout: client.defaultResponseTimeout,
        ),
        _OkParser(),
      );
      return;
    } catch (e) {
      if (!client.isConnected || isImapConnectionLost(e)) rethrow;
    }
  }
  await client.createMailbox(path);
}

/// [path] as enough_mail's `createMailbox` writes it, always quoted: with
/// UTF8=ACCEPT as given (`imapTargetPath` encoded all of it), else with the
/// leaf encoded to modified UTF-7.
String _quotedWirePath(ImapClient client, String path) {
  final wire = client.serverInfo.supportsUtf8
      ? path
      : Mailbox.encode(path, client.serverInfo.pathSeparator ?? '/');
  final escaped = wire.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
  return '"$escaped"';
}

class _OkParser extends ResponseParser<bool> {
  @override
  bool parse(ImapResponse imapResponse, Response<bool> response) =>
      response.isOkStatus;
}
