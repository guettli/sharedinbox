import 'dart:async';

import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import 'package:sharedinbox/core/filter/filter_expression.dart';
import 'package:sharedinbox/core/models/email.dart';
import 'package:sharedinbox/core/utils/subject_normalize.dart';
import 'package:sharedinbox/ui/router.dart' show SieveEditPrefill;

/// The sender a thread is grouped by: the From of its first message. Null
/// when there is none or its address is blank — a blank `address :contains`
/// Sieve test would match every message.
EmailAddress? threadSender(EmailThread t) {
  if (t.participants.isEmpty) return null;
  final sender = t.participants.first;
  if (sender.email.trim().isEmpty) return null;
  return sender;
}

bool _sameFolder(EmailThread a, EmailThread b) =>
    a.accountId == b.accountId && a.mailboxPath == b.mailboxPath;

bool _sameSender(EmailThread a, EmailThread b) {
  final sa = threadSender(a);
  final sb = threadSender(b);
  if (sa == null || sb == null) return false;
  return sa.email.toLowerCase() == sb.email.toLowerCase();
}

bool _sameSubject(EmailThread a, EmailThread b) =>
    stripReplyPrefixes(a.subject).toLowerCase() ==
    stripReplyPrefixes(b.subject).toLowerCase();

/// Threads in [anchor]'s folder from the same sender, including [anchor].
/// Each thread appears once: search results can list several messages of one
/// conversation as rows sharing a `threadId`, and the selection is keyed by it.
List<EmailThread> threadsFromSameSender(
  EmailThread anchor,
  List<EmailThread> all,
) {
  if (threadSender(anchor) == null) return const [];
  final seen = <String>{};
  return all
      .where((t) => _sameFolder(anchor, t) && _sameSender(anchor, t))
      .where((t) => seen.add(t.threadId))
      .toList();
}

/// Threads in [anchor]'s folder from the same sender with the same subject
/// (ignoring `Re:`/`Fwd:` prefixes and case), including [anchor].
List<EmailThread> threadsFromSameSenderAndSubject(
  EmailThread anchor,
  List<EmailThread> all,
) {
  if (stripReplyPrefixes(anchor.subject).isEmpty) return const [];
  return threadsFromSameSender(anchor, all)
      .where((t) => _sameSubject(anchor, t))
      .toList();
}

/// The mail filter matching what [threadsFromSameSender] /
/// [threadsFromSameSenderAndSubject] group by. The sender is an exact
/// (case-insensitive) address match like the selection; the subject is
/// "contains" so incoming replies ("Re: …") still match.
FilterGroup similarThreadsFilter(EmailThread anchor, {required bool subject}) =>
    FilterGroup(
      operator: FilterOperator.and_,
      children: [
        FilterLeaf(
          field: FilterField.from_,
          comparison: FilterComparison.is_,
          value: threadSender(anchor)!.email,
        ),
        if (subject)
          FilterLeaf(
            field: FilterField.subject,
            comparison: FilterComparison.contains,
            value: stripReplyPrefixes(anchor.subject),
          ),
      ],
    );

String _filterName(EmailThread anchor, {required bool subject}) {
  final from = 'From ${threadSender(anchor)!.email}';
  if (!subject) return from;
  final s = stripReplyPrefixes(anchor.subject);
  final chars = s.characters;
  final short = chars.length > 40 ? '${chars.take(40)}…' : s;
  return '$from: $short';
}

/// Shown below the thread list while exactly one thread is selected (the
/// usual result of a long press). Offers to select every other conversation
/// in the same folder from the same sender — or the same sender and subject —
/// or to create a mail filter for them. A row is hidden when there is no
/// other matching conversation.
class SimilarThreadsBar extends StatelessWidget {
  const SimilarThreadsBar({
    super.key,
    required this.anchor,
    required this.threads,
    required this.hasMore,
    required this.onSelect,
  });

  /// The selected thread.
  final EmailThread anchor;

  /// All loaded threads of the list.
  final List<EmailThread> threads;

  /// Whether the list has unloaded pages, so counts are lower bounds.
  final bool hasMore;

  final void Function(List<EmailThread> threads) onSelect;

  @override
  Widget build(BuildContext context) {
    final bySender = threadsFromSameSender(anchor, threads);
    final bySubject = threadsFromSameSenderAndSubject(anchor, threads);
    // Both rows show even when they select the same conversations: their
    // filters differ (the subject one is narrower).
    final showSender = bySender.length > 1;
    final showSubject = bySubject.length > 1;
    if (!showSender && !showSubject) return const SizedBox.shrink();
    final sender = threadSender(anchor)!;
    return Material(
      key: const ValueKey('similar-threads-bar'),
      color: Theme.of(context).colorScheme.surfaceContainerHigh,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (showSender)
              _row(
                context,
                key: 'sender',
                label: 'From ${sender.email}',
                matches: bySender,
                subject: false,
              ),
            if (showSubject)
              _row(
                context,
                key: 'subject',
                label: 'From ${sender.email}, same subject',
                matches: bySubject,
                subject: true,
              ),
          ],
        ),
      ),
    );
  }

  Widget _row(
    BuildContext context, {
    required String key,
    required String label,
    required List<EmailThread> matches,
    required bool subject,
  }) {
    // Selection and batch actions work on whole conversations, so count those.
    final n = matches.length;
    final count =
        '$n${hasMore ? '+' : ''} ${n == 1 ? 'conversation' : 'conversations'}';
    return Row(
      key: ValueKey('similar-threads-$key'),
      children: [
        Expanded(
          child: Text(
            '$label · $count',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
        TextButton(
          onPressed: () => onSelect(matches),
          child: const Text('Select'),
        ),
        TextButton(
          onPressed: () => unawaited(_createFilter(context, subject: subject)),
          child: const Text('Filter'),
        ),
      ],
    );
  }

  Future<void> _createFilter(
    BuildContext context, {
    required bool subject,
  }) async {
    final router = GoRouter.of(context);
    final local = await showModalBottomSheet<bool>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.dns),
              title: const Text('Create remote email filter'),
              onTap: () => Navigator.pop(ctx, false),
            ),
            ListTile(
              leading: const Icon(Icons.phone_android),
              title: const Text('Create local email filter'),
              onTap: () => Navigator.pop(ctx, true),
            ),
          ],
        ),
      ),
    );
    if (local == null) return;
    final path = local ? 'sieve/local/edit' : 'sieve/edit';
    unawaited(
      router.push(
        '/accounts/${anchor.accountId}/$path',
        extra: SieveEditPrefill(
          filter: similarThreadsFilter(anchor, subject: subject),
          name: _filterName(anchor, subject: subject),
        ),
      ),
    );
  }
}
