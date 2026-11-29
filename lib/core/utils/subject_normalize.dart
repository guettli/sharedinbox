/// Strips reply/forward prefixes and ticket-like tokens from [subject] so that
/// near-duplicate spam messages share an identical key.
///
/// Repeatedly removes leading `Re:`, `Fwd:`/`Fw:`, `AW:`, `WG:` prefixes
/// (case-insensitive, common European variants), drops `#1234`-style
/// ticket numbers and bracketed/parenthesised tokens, collapses any
/// remaining whitespace and lowercases the result.
///
/// Returns the empty string when [subject] is null or contains nothing
/// meaningful after stripping.
String normalizedSubject(String? subject) {
  if (subject == null) return '';
  var s = subject.trim();
  if (s.isEmpty) return '';

  s = stripReplyPrefixes(s);

  // Drop ticket-style tokens that change per occurrence but not per "kind".
  s = s.replaceAll(RegExp(r'#\d+'), ' ');
  s = s.replaceAll(RegExp(r'\[[^\]]*\]'), ' ');
  s = s.replaceAll(RegExp(r'\([^)]*\)'), ' ');

  // Collapse any whitespace (incl. non-breaking) to single spaces.
  s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
  return s.toLowerCase();
}

final _replyPrefix =
    RegExp(r'^\s*(re|fwd?|aw|wg)\s*:\s*', caseSensitive: false);

/// Removes leading reply/forward prefixes (`Re:`, `Fwd:`, `Fw:`, `AW:`, `WG:`),
/// possibly stacked like "Re: Fwd: …", and trims the rest. Unlike
/// [normalizedSubject] it keeps case and ticket tokens, so the result can be
/// used verbatim as a "subject contains" filter value.
String stripReplyPrefixes(String? subject) {
  if (subject == null) return '';
  var s = subject.trim();
  while (true) {
    final match = _replyPrefix.firstMatch(s);
    if (match == null) return s.trim();
    s = s.substring(match.end);
  }
}
