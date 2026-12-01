import 'package:sharedinbox/core/utils/mail_header_decode.dart';

/// `Email/get` property for the List-Unsubscribe header.
///
/// RFC 8621 §4.1.2 allows only the Raw and URLs forms for List-Unsubscribe.
/// We used to ask for `asText`; Stalwart 1.x enforces the allowed forms and
/// rejects the whole `Email/get` with `invalidArguments` (#1454), which
/// stalled sync for the mailbox. Raw is accepted everywhere and keeps the
/// header verbatim, as the IMAP path stores it.
const jmapListUnsubscribeProperty = 'header:List-Unsubscribe:asRaw';

final _folding = RegExp(r'\r?\n(?=[ \t])');

/// The List-Unsubscribe value of an `Email/get` object [m], unfolded and
/// trimmed, or null when the message has none.
String? jmapListUnsubscribe(Map<String, dynamic> m) {
  final raw = m[jmapListUnsubscribeProperty] as String?;
  if (raw == null) return null;
  final value = raw.replaceAll(_folding, '').trim();
  return value.isEmpty ? null : value;
}

/// `Email/get` property for the raw Subject header, re-decoded client-side
/// (see [jmapSubject]).
const jmapRawSubjectProperty = 'header:Subject:asRaw';

/// The Subject of an `Email/get` object [m].
///
/// Re-decoded from the raw header when the server sends it, so it gets the
/// same defensive RFC 2047 handling as the IMAP path (#418). Falls back to the
/// server-decoded `subject` property when the raw header is absent (mail with
/// no Subject at all, or servers that reject `header:*:asRaw`).
///
/// A Raw value starts right after the colon (RFC 8621 §4.1.2.1), so it keeps
/// the space that follows `Subject:`. Stalwart 0.14 trimmed it, 1.x does not:
/// without the trim every JMAP subject gained a leading space.
String? jmapSubject(Map<String, dynamic> m) {
  final fallback = m['subject'] as String?;
  final raw = m[jmapRawSubjectProperty] as String?;
  if (raw == null) return fallback;
  return decodeMailHeader(raw.trimLeft()) ?? fallback;
}
