import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:sharedinbox/core/models/duplicate_sent.dart';
import 'package:sharedinbox/core/models/mailbox.dart';
import 'package:sharedinbox/core/repositories/app_log_repository.dart';
import 'package:sharedinbox/core/repositories/mailbox_repository.dart';
import 'package:sharedinbox/core/utils/format_utils.dart';
import 'package:sharedinbox/di.dart';
import 'package:sharedinbox/ui/theme/spacing.dart';
import 'package:sharedinbox/ui/widgets/app_snackbar.dart';

/// The message shown when the merge cannot reach the server.
const duplicateSentNeedsConnection =
    'Merging the Sent folders needs a connection to the mail server.';

/// Asks whether to merge a second Sent folder of [accountId] into the
/// server's Sent folder ([findDuplicateSentFolder]): "Merge", "Not now"
/// (asks again in 14 days) or "Don't ask again". Shows nothing when there
/// is no such folder or the user asked not to be asked now.
///
/// The merge is network-only (OFFLINE-FIRST.md rule 5): when it fails the
/// banner stays and says why. After a merge it syncs the account, so the
/// moved mail shows in the Sent folder soon. An answer, and a merge, count
/// for the account's counterparts too, so the user is asked once.
class DuplicateSentBanner extends ConsumerStatefulWidget {
  const DuplicateSentBanner({super.key, required this.accountId});

  final String accountId;

  @override
  ConsumerState<DuplicateSentBanner> createState() =>
      _DuplicateSentBannerState();
}

class _DuplicateSentBannerState extends ConsumerState<DuplicateSentBanner> {
  bool _merging = false;

  @override
  Widget build(BuildContext context) {
    final folders =
        ref.watch(duplicateSentPromptProvider(widget.accountId)).value;
    if (folders == null) return const SizedBox.shrink();
    final (:duplicate, :sent) = folders;
    final from = duplicate.displayPath;
    return MaterialBanner(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.lg,
        AppSpacing.sm,
        AppSpacing.sm,
        AppSpacing.sm,
      ),
      leading: const Icon(Icons.merge_type),
      content: Text(
        'This account has two Sent folders: "$from" '
        '(${_mailCount(duplicate)}) and the server\'s Sent folder '
        '"${sent.displayPath}". Merge "$from" into "${sent.displayPath}"?',
      ),
      actions: [
        TextButton(
          onPressed: _merging ? null : () => _merge(folders),
          child: _merging
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('Merge'),
        ),
        TextButton(
          onPressed:
              _merging ? null : () => _answer(DuplicateSentAnswer.notNow),
          child: const Text('Not now'),
        ),
        TextButton(
          onPressed: _merging ? null : () => _answer(DuplicateSentAnswer.never),
          child: const Text("Don't ask again"),
        ),
      ],
    );
  }

  Future<void> _answer(DuplicateSentAnswer answer) async {
    final now = ref.read(todayProvider)();
    await ref.read(mailboxRepositoryProvider).setDuplicateSentPromptAfter(
          widget.accountId,
          duplicateSentPromptAfter(answer, now),
        );
  }

  Future<void> _merge(DuplicateSentFolders folders) async {
    final (:duplicate, :sent) = folders;
    final messenger = context.appMessenger();
    // Read before the await: the user may leave the screen during the merge,
    // and a disposed ref cannot read any more; the sync must still start.
    final repo = ref.read(mailboxRepositoryProvider);
    final syncNow = ref.read(syncNowProvider);
    setState(() => _merging = true);
    try {
      final moved = await repo.mergeMailboxInto(
        widget.accountId,
        duplicate.path,
        sent.path,
      );
      syncNow(widget.accountId);
      messenger.show(
        'Moved $moved mail(s) into "${sent.displayPath}".',
        accountId: widget.accountId,
      );
      // A counterpart account (IMAP and JMAP of one login) lists the same
      // folders: its sync drops the merged one there too, so it does not
      // ask again once that sync is through. The merge is done: a failed
      // lookup here is no failed merge.
      unawaited(
        repo.counterpartAccountIds(widget.accountId).then(
              (ids) => ids.forEach(syncNow),
              onError: (Object _) {},
            ),
      );
    } catch (e) {
      messenger.show(
        _failureText(e),
        level: AppLogLevel.warn,
        error: e,
        accountId: widget.accountId,
        duration: const Duration(seconds: 6),
      );
    } finally {
      if (mounted) setState(() => _merging = false);
    }
  }
}

String _mailCount(Mailbox m) => switch (m.totalCount) {
      0 => 'empty',
      1 => '1 mail',
      final n => '$n mails',
    };

String _failureText(Object e) {
  if (e is MergeBlockedException) return e.message;
  // The same text match the outbox uses to tell an outage from a bug.
  if (queuedSendReason('$e') != null) return duplicateSentNeedsConnection;
  return 'Could not merge the folders: ${userErrorMessage(e)}';
}
