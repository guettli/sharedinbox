import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import 'package:sharedinbox/core/models/account.dart';
import 'package:sharedinbox/core/models/email.dart';
import 'package:sharedinbox/core/models/outbox_message.dart';
import 'package:sharedinbox/core/repositories/app_log_repository.dart';
import 'package:sharedinbox/core/repositories/draft_repository.dart';
import 'package:sharedinbox/core/repositories/email_repository.dart';
import 'package:sharedinbox/core/repositories/outbox_repository.dart';
import 'package:sharedinbox/core/utils/attachment_files.dart';
import 'package:sharedinbox/core/utils/format_utils.dart';
import 'package:sharedinbox/core/utils/recipient_check.dart';
import 'package:sharedinbox/di.dart';
import 'package:sharedinbox/ui/theme/spacing.dart';
import 'package:sharedinbox/ui/widgets/app_snackbar.dart';

/// Kicks the sync loop for [accountId] so the next flush attempt runs
/// immediately. Returns `true` when a loop was actually notified — see
/// [AccountSyncManager.syncNow]. Callback-shape so the queued-message tiles
/// stay decoupled from the concrete sync manager (and testable without one).
typedef SyncNowFn = bool Function(String accountId);

/// Sends the queued message [outboxRowId] for [accountId] now and returns the
/// concrete outcome, so the caller can report it via a SnackBar. Callback-shape
/// (sourced from [EmailRepository.sendNow]) so the queue tiles stay decoupled
/// from the repository and remain testable without a real one.
typedef SendNowFn = Future<SendNowResult> Function(
  String accountId, {
  int? outboxRowId,
});

/// Takes a queued message back for editing: see
/// [editQueuedMessage]. Callback-shape so the tiles stay testable.
typedef EditQueuedFn = Future<void> Function(OutboxMessage message);

/// [editQueuedMessage] wired to the app's repositories, for a queue screen.
EditQueuedFn editQueuedMessageFor(BuildContext context, WidgetRef ref) =>
    (message) => editQueuedMessage(
          context,
          message: message,
          outbox: ref.read(outboxRepositoryProvider),
          drafts: ref.read(draftRepositoryProvider),
          emails: ref.read(emailRepositoryProvider),
        );

/// Moves the queued [message] out of the outbox into a saved draft and opens
/// Compose on it, with its account, recipients (Bcc too), subject, body,
/// reply threading and attachments. A permanent rejection (a mistyped
/// address) can never succeed on Retry, and Discard threw the whole text
/// away. Saving the draft first, attachments included, means nothing is
/// lost when the user leaves Compose.
///
/// Refused while the message is being sent right now, so it is never both
/// sent and turned into a draft.
Future<void> editQueuedMessage(
  BuildContext context, {
  required OutboxMessage message,
  required OutboxRepository outbox,
  required DraftRepository drafts,
  required EmailRepository emails,
}) async {
  // Captured before the async gap: taking the row out disposes its tile.
  final messenger = context.appMessenger();
  final router = GoRouter.of(context);
  final ({int draftId, EmailDraft draft})? taken;
  try {
    taken = await outbox.takeForEdit(message.id, (job) async {
      final draft = job.draft;
      final saved = await drafts.saveDraft(
        accountId: job.accountId,
        replyToEmailId: await _localParentId(emails, job),
        toText: formatRecipients(draft.to),
        ccText: formatRecipients(draft.cc),
        bccText: formatRecipients(draft.bcc),
        subjectText: draft.subject,
        bodyText: draft.body,
        // The draft copies the files; the outbox deletes its own copies once
        // the row is gone.
        attachments: [
          for (final path in draft.attachmentFilePaths)
            await describeAttachmentFile(path),
        ],
      );
      return (draftId: saved.id, draft: draft);
    });
  } on OutboxRowInFlightException {
    messenger.show(
      'This message is being sent right now — try again in a moment',
      level: AppLogLevel.warn,
      event: 'outbox.edit',
      accountId: message.accountId,
    );
    return;
  } catch (e, stack) {
    messenger.show(
      'Could not edit the message: ${userErrorMessage(e)}',
      level: AppLogLevel.error,
      event: 'outbox.edit',
      accountId: message.accountId,
      error: e,
      stack: stack,
    );
    return;
  }
  if (taken == null) {
    messenger.show(
      'This message is no longer in the queue',
      level: AppLogLevel.warn,
      event: 'outbox.edit',
      accountId: message.accountId,
    );
    return;
  }
  final draft = taken.draft;
  unawaited(
    router.push(
      '/compose',
      extra: {
        'accountId': message.accountId,
        'draftId': taken.draftId,
        if (draft.inReplyTo != null) 'inReplyTo': draft.inReplyTo,
        if (draft.references.isNotEmpty) 'references': draft.references,
      },
    ),
  );
}

/// The local id of the message [job] replies to, so the saved draft stays a
/// reply when resumed later. Null for a new message or when the original is
/// not in the local database — editing must not fail over it.
Future<String?> _localParentId(EmailRepository emails, OutboxJob job) async {
  final inReplyTo = job.draft.inReplyTo;
  if (inReplyTo == null) return null;
  try {
    return (await emails.findEmailByMessageId(job.accountId, inReplyTo))?.id;
  } catch (_) {
    return null;
  }
}

final _dateFmt = DateFormat('MMM d, HH:mm');

const _subjectPreviewLength = 60;

/// The error part of a queued row's status line: a routine network failure
/// of a still pending row in plain words (the full text is behind "tap for
/// details"), anything else as recorded.
String? _errorSummary(OutboxMessage message) =>
    (message.isFailed ? null : queuedSendReason(message.lastError)) ??
    message.lastError;

/// One-line explanation of why a queued message is still waiting, for rows that
/// have not recorded an error yet. Without this a fresh or backing-off row
/// showed only its subject/recipient and looked stuck for no reason (#501).
/// Rows that already have a `lastError` render the richer error line instead.
String pendingOutboxStatus(OutboxMessage message, {DateTime? now}) {
  final next = message.nextAttemptAt;
  if (next != null && next.isAfter(now ?? DateTime.now())) {
    return 'Waiting to retry — next attempt ${_dateFmt.format(next.toLocal())}';
  }
  return 'Queued — will send on the next sync';
}

/// Lists messages queued in the offline send queue for [accountId].
/// Each row offers Retry (resets the backoff and kicks the account sync loop
/// so the next attempt runs immediately, then reports the outcome via a
/// SnackBar), Edit (failed rows only: takes it back into Compose, see
/// [editQueuedMessage]) and Discard (drops the message from the queue).
class OutboxScreen extends ConsumerWidget {
  const OutboxScreen({super.key, required this.accountId});

  final String accountId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final repo = ref.watch(outboxRepositoryProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('Outbox')),
      body: StreamBuilder<List<OutboxMessage>>(
        stream: repo.observeOutbox(accountId),
        builder: (ctx, snap) {
          if (!snap.hasData) {
            return const Center(child: CircularProgressIndicator());
          }
          final rows = snap.data!;
          if (rows.isEmpty) {
            return const Center(child: Text('Outbox is empty'));
          }
          return ListView.separated(
            itemCount: rows.length,
            separatorBuilder: (_, __) => const Divider(height: 1),
            itemBuilder: (ctx, i) => OutboxQueueTile(
              message: rows[i],
              repo: repo,
              sendNow: ref.read(emailRepositoryProvider).sendNow,
              onEdit: editQueuedMessageFor(context, ref),
            ),
          );
        },
      ),
    );
  }
}

/// A single queued-message row, shared by the per-account [OutboxScreen] and
/// the global Sent Queue. When [account] is supplied (only the global view
/// does) the row also shows the owning account/type and the queued-at date;
/// the per-account Outbox omits those. Sharing one tile keeps the two views —
/// and their Retry/Discard wiring — from drifting apart. Extracted so widget
/// tests can construct one without pumping a full [Scaffold] + Riverpod scope.
class OutboxQueueTile extends StatefulWidget {
  const OutboxQueueTile({
    super.key,
    required this.message,
    required this.repo,
    required this.sendNow,
    required this.onEdit,
    this.account,
    this.showAccountHeader = false,
  });

  final OutboxMessage message;
  final OutboxRepository repo;
  final SendNowFn sendNow;

  /// Takes the message back into Compose (row button and details dialog).
  final EditQueuedFn onEdit;

  /// Owning account, supplied by the global Sent Queue so the row can name the
  /// account the message belongs to. May be null there if the account was
  /// deleted while a message was still queued.
  final Account? account;

  /// Whether to render the account/type and queued-at lines (the global Sent
  /// Queue does; the per-account Outbox does not).
  final bool showAccountHeader;

  @override
  State<OutboxQueueTile> createState() => _OutboxQueueTileState();
}

class _OutboxQueueTileState extends State<OutboxQueueTile> {
  /// True while a Retry send is in flight, so the Retry button is disabled and
  /// the row shows a spinner rather than letting the user fire a second send.
  bool _retrying = false;

  Future<void> _handleRetry() async {
    final message = widget.message;
    // Capture the messenger before the async gap: a successful send removes
    // this row from the stream and disposes the tile, after which `context`
    // is no longer safe to touch.
    final messenger = context.appMessenger();
    setState(() => _retrying = true);
    try {
      // Reset the backoff so the row is eligible, then send it now and report
      // the concrete outcome — the explicit ask in #755. `sendNow` reads the
      // password itself and runs the same guarded flush the background loop
      // uses, so this can never double-send.
      await widget.repo.retry(message.id);
      final result =
          await widget.sendNow(message.accountId, outboxRowId: message.id);
      final (text, level) = _describeRetryResult(result);
      messenger.show(
        text,
        level: level,
        event: 'outbox.retry',
        accountId: message.accountId,
      );
    } catch (e, stack) {
      // sendNow reads the password itself, so it can throw before it even
      // reaches the network (e.g. no stored password). Retry must still tell
      // the user what happened rather than fail silently — the whole point of
      // #755 ("nothing happens, no useful info").
      messenger.show(
        'Send failed: ${userErrorMessage(e)}',
        level: AppLogLevel.error,
        event: 'outbox.retry',
        accountId: message.accountId,
        error: e,
        stack: stack,
      );
    } finally {
      if (mounted) setState(() => _retrying = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final message = widget.message;
    final rawSubject =
        message.subject.isEmpty ? '(no subject)' : message.subject;
    final subject = rawSubject.length > _subjectPreviewLength
        ? '${rawSubject.substring(0, _subjectPreviewLength)}…'
        : rawSubject;
    final receiver = message.to.isNotEmpty
        ? message.to.join(', ')
        : message.cc.isNotEmpty
            ? message.cc.join(', ')
            : message.bcc.isNotEmpty
                ? 'Bcc: ${message.bcc.join(', ')}'
                : '(no recipient)';
    final account = widget.account;
    final accountLabel = (account?.displayName.isNotEmpty ?? false)
        ? account!.displayName
        : (account?.email ?? message.accountId);
    final accountType = (account?.type ?? AccountType.imap).name.toUpperCase();

    return ListTile(
      leading: Icon(
        message.isFailed ? Icons.error : Icons.outbox,
        color: message.isFailed ? theme.colorScheme.error : null,
      ),
      title: Text(subject, overflow: TextOverflow.ellipsis),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.showAccountHeader)
            Text(
              '$accountLabel • $accountType',
              overflow: TextOverflow.ellipsis,
            ),
          Text('To: $receiver', overflow: TextOverflow.ellipsis),
          if (widget.showAccountHeader)
            Text(
              _dateFmt.format(message.createdAt.toLocal()),
              style: theme.textTheme.bodySmall,
            ),
          OutboxStatusLine(
            message: message,
            onErrorTap: () => showOutboxErrorDetails(
              context,
              message,
              onEdit: message.isFailed
                  ? () => unawaited(widget.onEdit(message))
                  : null,
            ),
          ),
        ],
      ),
      trailing: QueueRowActions(
        retrying: _retrying,
        onRetry: _retrying ? null : _handleRetry,
        // Only failed rows: a pending one is still being retried, and taking
        // it back after a partly delivered attempt could send it twice.
        showEdit: message.isFailed,
        // Not while Retry is sending it: that send is already under way.
        onEdit: _retrying ? null : () => unawaited(widget.onEdit(message)),
        onDiscard: () => unawaited(widget.repo.discard(message.id)),
      ),
    );
  }
}

/// Maps a [SendNowResult] to the SnackBar text and log level shown after a
/// Retry. Kept next to the tile so the wording stays with its only caller.
(String, AppLogLevel) _describeRetryResult(SendNowResult result) {
  switch (result.outcome) {
    case SendNowOutcome.sent:
      final warning = result.warning;
      return warning == null
          ? ('Message sent', AppLogLevel.info)
          : ('Message sent. $warning', AppLogLevel.warn);
    case SendNowOutcome.transientFailed:
      final reason = queuedSendReason(result.message);
      return (
        reason == null
            ? 'Send failed, will retry: ${result.message}'
            : 'Not sent yet. $reason',
        AppLogLevel.warn,
      );
    case SendNowOutcome.permanentlyFailed:
      return ('Send failed: ${result.message}', AppLogLevel.error);
    case SendNowOutcome.queued:
      return (
        result.message == null
            ? 'Still queued — will send on the next sync'
            : 'Still queued: '
                '${queuedSendReason(result.message) ?? result.message}',
        AppLogLevel.warn,
      );
  }
}

/// The single status line shown under a queued message. When the row has a
/// recorded error it renders the tappable error summary (opening the details
/// dialog via [onErrorTap]); otherwise it renders a plain "why is this still
/// waiting?" line (#501). Shared by the per-account Outbox and the global Sent
/// Queue so the two never drift and the block isn't copy-pasted.
class OutboxStatusLine extends StatelessWidget {
  const OutboxStatusLine({
    super.key,
    required this.message,
    required this.onErrorTap,
  });

  final OutboxMessage message;
  final VoidCallback onErrorTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (message.lastError == null) {
      return Padding(
        padding: const EdgeInsets.only(top: AppSpacing.xs),
        child: Text(
          pendingOutboxStatus(message),
          style: theme.textTheme.bodySmall,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.xs),
      child: InkWell(
        onTap: onErrorTap,
        child: Text(
          '${message.isFailed ? 'Failed' : 'Pending'}'
          ' (attempts: ${message.attempts}): '
          '${_errorSummary(message)} '
          '(tap for details)',
          style: TextStyle(color: theme.colorScheme.error),
          // The plain reason is a sentence; keep "(tap for details)" visible
          // on a phone.
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
        ),
      ),
    );
  }
}

/// The trailing Row of Retry/Discard IconButtons used by every queue-row
/// tile (Outbox, Sent Queue, Pending Changes). Extracted so the three
/// screens share the same tooltips, icons, and layout without copy-paste.
class QueueRowActions extends StatelessWidget {
  const QueueRowActions({
    super.key,
    required this.onRetry,
    required this.onDiscard,
    this.onEdit,
    this.showEdit = false,
    this.retrying = false,
  });

  /// Tapped to take the row back for editing. Null disables the button.
  final VoidCallback? onEdit;

  /// Whether the row offers Edit at all — queued messages do, pending
  /// changes (Pending Changes screen) do not.
  final bool showEdit;

  /// Tapped to retry the row. Null disables the button — e.g. while a retry is
  /// already in flight.
  final VoidCallback? onRetry;
  final VoidCallback onDiscard;

  /// When true the Retry affordance is replaced by a small spinner so the user
  /// can see the send is under way.
  final bool retrying;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (retrying)
          const Padding(
            padding: EdgeInsets.all(AppSpacing.sm),
            child: SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          )
        else
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Retry now',
            onPressed: onRetry,
          ),
        if (showEdit)
          IconButton(
            icon: const Icon(Icons.edit_outlined),
            tooltip: 'Edit',
            onPressed: onEdit,
          ),
        IconButton(
          icon: const Icon(Icons.delete_outline),
          tooltip: 'Discard',
          onPressed: onDiscard,
        ),
      ],
    );
  }
}

/// Runs [retry] (usually resetting a queue row on the DB), then kicks the
/// sync loop for [accountId] via [syncNow] and reports the outcome via a
/// [SnackBar] on the enclosing [Scaffold]. Extracted so both the outbound
/// send queue (per-account Outbox / global Sent Queue) and the pending
/// mutation queue (Pending Changes) use identical retry semantics.
///
/// [runningMessage] is shown when the sync loop was actually kicked;
/// [notRunningMessage] is shown when the loop is not currently active (e.g.
/// bad credentials, account paused).
Future<void> retryQueueRow({
  required BuildContext context,
  required String accountId,
  required Future<void> Function() retry,
  required SyncNowFn syncNow,
  required String runningMessage,
  required String notRunningMessage,
}) async {
  // Capture the messenger BEFORE the async gap so a mid-await rebuild (queue
  // row disappears once the flush succeeds) does not invalidate the context
  // we're about to show the snackbar from.
  final messenger = context.appMessenger();
  await retry();
  final kicked = syncNow(accountId);
  messenger.show(
    kicked ? runningMessage : notRunningMessage,
    event: 'outbox.retry',
    accountId: accountId,
    duration: const Duration(seconds: 3),
  );
}

/// Shows the full last-error text alongside a "View in application log"
/// button. Extracted so the same dialog can be launched from both the
/// per-account Outbox screen and the global Sent Queue screen.
///
/// [onEdit], when given, adds an Edit button that closes the dialog and
/// takes the message back into Compose.
Future<void> showOutboxErrorDetails(
  BuildContext context,
  OutboxMessage message, {
  VoidCallback? onEdit,
}) {
  final theme = Theme.of(context);
  return showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(message.isFailed ? 'Send failed' : 'Send pending retry'),
      content: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Attempts: ${message.attempts}',
              style: theme.textTheme.bodyMedium,
            ),
            if (message.nextAttemptAt != null) ...[
              const SizedBox(height: AppSpacing.xs),
              Text(
                'Next attempt: '
                '${_dateFmt.format(message.nextAttemptAt!.toLocal())}',
                style: theme.textTheme.bodyMedium,
              ),
            ],
            const SizedBox(height: AppSpacing.sm),
            SelectableText(
              message.lastError ?? '(no error recorded)',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
          ],
        ),
      ),
      actions: [
        if (onEdit != null)
          TextButton(
            onPressed: () {
              Navigator.of(ctx).pop();
              onEdit();
            },
            child: const Text('Edit'),
          ),
        TextButton(
          onPressed: () {
            Navigator.of(ctx).pop();
            unawaited(
              context.push(
                '/accounts/app-log?accountId='
                '${Uri.encodeComponent(message.accountId)}',
              ),
            );
          },
          child: const Text('View in application log'),
        ),
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(),
          child: const Text('Close'),
        ),
      ],
    ),
  );
}
