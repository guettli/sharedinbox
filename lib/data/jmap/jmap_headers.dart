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
