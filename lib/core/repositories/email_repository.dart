import 'package:sharedinbox/core/filter/filter_expression.dart';
import 'package:sharedinbox/core/models/email.dart';
import 'package:sharedinbox/core/models/pending_change.dart';

export 'package:sharedinbox/core/sieve/sieve_parser.dart'
    show SieveParseException;

/// Zone key a caller of [EmailRepository.deleteEmails] may set to a
/// `Map<String, String>` of email-id → the mailbox path that email was
/// selected from. `deleteEmails` then refuses to hard-delete any row that has
/// since moved out of that mailbox — the signature of an accidental second
/// delete of a selection the first call already moved to Trash (#1010). A
/// deliberate delete-from-Trash sets Trash here, which matches the row, so it
/// still hard-deletes. Passed by zone (not a parameter) so the interface — and
/// its generated mocks — stay unchanged; absent/unset means no check.
final deleteExpectedMailboxZoneKey = Object();

/// Page size of every local search (simple, folder, advanced). A search
/// returns at most `limit` results; the UI starts at one page and grows the
/// limit by one page per "Load more".
const searchPageSize = 100;

abstract class EmailRepository {
  Stream<List<Email>> observeEmails(
    String accountId,
    String mailboxPath, {
    int limit = 50,
  });

  /// Groups emails by threadId and returns one [EmailThread] per thread,
  /// sorted by the latest message date descending.
  Stream<List<EmailThread>> observeThreads(
    String accountId,
    String mailboxPath, {
    int limit = 50,
  });

  /// Returns threads from the INBOX mailbox of every account, sorted by latest
  /// message date descending. Inbox mailboxes are identified by role = 'inbox'.
  Stream<List<EmailThread>> observeAllInboxThreads({int limit = 50});

  /// The starred threads of [accountId] across its folders, in the order of
  /// [observeThreads]: what the server's "Starred" folder holds, read from
  /// the local database instead of syncing that folder
  /// (`isLocalStarredView`). Leaves out Trash, Junk and the folders that
  /// only duplicate others (as Gmail's Starred does), and lists a
  /// conversation found in several folders once.
  Stream<List<EmailThread>> observeStarredThreads(
    String accountId, {
    int limit = 50,
  });

  /// Returns all emails belonging to [threadId] in [mailboxPath].
  Stream<List<Email>> observeEmailsInThread(
    String accountId,
    String mailboxPath,
    String threadId,
  );

  /// Returns every email belonging to [threadId] across all folders of
  /// [accountId] (oldest first), so a conversation spanning Inbox, Sent and
  /// Archive is gathered as one thread (#754).
  Stream<List<Email>> observeThreadAcrossFolders(
    String accountId,
    String threadId,
  );

  Future<Email?> getEmail(String emailId);

  /// Returns the body for [emailId], using the local cache when fresh.
  ///
  /// When [forceRefresh] is true, the cache is bypassed and a network fetch
  /// is performed. The result is then written back to the cache.
  Future<EmailBody> getEmailBody(String emailId, {bool forceRefresh = false});
  Future<SyncEmailsResult> syncEmails(String accountId, String mailboxPath);

  /// What the last successful IMAP sync of [mailboxPath] saw when it selected
  /// the mailbox, or null when it has not been synced over IMAP yet (or the
  /// account is JMAP).
  Future<ImapMailboxState?> lastImapMailboxState(
    String accountId,
    String mailboxPath,
  );
  Future<void> setFlag(String emailId, {bool? seen, bool? flagged});
  Future<void> markAllAsRead(String accountId, String mailboxPath);
  Future<void> moveEmail(String emailId, String destMailboxPath);

  /// Deletes the email. Returns the path of the mailbox it was moved to
  /// (e.g. Trash) if it was a soft-delete, or null if it was hard-deleted.
  Future<String?> deleteEmail(String emailId);

  /// Deletes every email in [emailIds] like [deleteEmail], but as one bulk
  /// operation: all local DB work runs in a single transaction and the sync
  /// loop is kicked once, so deleting many messages stays fast (#917).
  /// Returns the mailbox the last message was moved to (e.g. Trash), or null
  /// if it was hard-deleted.
  Future<String?> deleteEmails(List<String> emailIds);

  /// Sends [draft] synchronously, past the outbox. Throws on network/protocol
  /// failure, and nothing is retried. UI code must use [enqueueSend] (then
  /// [sendNow]) instead, so a send made offline is not lost (#1240); this is
  /// kept for tests and backend tools.
  Future<void> sendEmail(String accountId, EmailDraft draft);

  /// Persists [draft] in the offline send queue. Always returns immediately —
  /// transmission happens on the next sync cycle (see [flushOutbox]).
  /// Returns the new outbox row id.
  Future<int> enqueueSend(String accountId, EmailDraft draft);

  /// Drains queued outbox messages for [accountId] via the appropriate
  /// protocol. Called from [AccountSyncManager] on every sync cycle.
  /// Returns the number of messages successfully transmitted.
  ///
  /// Does not wait for a flush already running for the account (a send
  /// hanging on a dead SMTP link would hold the sync cycle, #1331): it then
  /// returns 0 and the outbox flushes once more after that flush ended.
  Future<int> flushOutbox(String accountId, String password);

  /// Immediately attempts to send the queued outbox messages for [accountId]
  /// and reports the concrete outcome, so a user action (composing a message,
  /// or hitting Retry) gets real feedback instead of a fire-and-forget kick of
  /// the background loop (#755).
  ///
  /// Reads the account password itself and runs the same flush the background
  /// sync loop uses, guarded by a per-account lock so a UI-initiated send can
  /// never race the loop into delivering the same message twice. When
  /// [outboxRowId] is supplied the returned [SendNowResult] describes that
  /// row's fate; otherwise it reports whether anything was sent.
  Future<SendNowResult> sendNow(String accountId, {int? outboxRowId});

  /// Downloads [attachment] bytes from the server (or local cache) and returns
  /// the local file-system path.  Subsequent calls for the same attachment
  /// return the cached path without a network round-trip.
  Future<String> downloadAttachment(String emailId, EmailAttachment attachment);

  /// Fetches the original RFC 2822 message from the server as a raw string.
  /// Always performs a live network request — the raw message is not cached.
  Future<String> fetchRawRfc822(String emailId);

  /// Returns emails in [mailboxPath] whose subject or body contain [query].
  ///
  /// At most [limit] results, flagged first then newest first. A result list
  /// of exactly [limit] entries means more matches may exist: the UI grows
  /// [limit] by [searchPageSize] for "Load more", like the folder list.
  Future<List<Email>> searchEmails(
    String accountId,
    String mailboxPath,
    String query, {
    int limit = searchPageSize,
  });

  /// Searches the local DB across all mailboxes of [accountId] (or all accounts
  /// if null) by subject, preview, body, and notes. Fast, works offline.
  ///
  /// Paged by [limit] like [searchEmails].
  Future<List<Email>> searchEmailsGlobal(
    String? accountId,
    String query, {
    int limit = searchPageSize,
  });

  /// Searches the local DB using a structured [FilterGroup]. Fast, works offline.
  ///
  /// Paged by [limit] like [searchEmails].
  Future<List<Email>> searchEmailsStructured(
    String? accountId,
    FilterGroup filter, {
    int limit = searchPageSize,
  });

  /// Returns all locally cached emails in any mailbox of [accountId] (or all
  /// accounts if null) whose from, to, or cc fields contain [address].
  ///
  /// When [limit] is non-null, returns at most that many (flagged first, then
  /// newest first); null returns every match.
  Future<List<Email>> getEmailsByAddress(
    String? accountId,
    String address, {
    int? limit,
  });

  /// Returns unique email addresses from the local cache whose email or display
  /// name contains [query]. Results are deduplicated and capped at [limit].
  Future<List<EmailAddress>> searchAddresses(
    String? accountId,
    String query, {
    int limit = 10,
  });

  /// Sends any queued local mutations for [accountId] to the server.
  /// Returns the number of changes successfully applied.
  Future<int> flushPendingChanges(String accountId, String password);

  /// Emits the list of pending mutations that have failed at least once for
  /// [accountId]: given up on ([FailedMutation.failed]) or still retrying.
  /// Updates live whenever the queue changes.
  Stream<List<FailedMutation>> observeFailedMutations(String accountId);

  /// Emits every outbound queue row (failed or not-yet-tried) for [accountId],
  /// oldest first. Powers the per-account Pending Changes screen.
  Stream<List<PendingChange>> observePendingChanges(String accountId);

  /// Emits every outbound queue row across all accounts, oldest first. Backs
  /// the global Pending Changes screen and the drawer badge.
  Stream<List<PendingChange>> observeAllPendingChanges();

  /// Permanently removes the pending mutation with [id] from the queue. A
  /// change still queued or stuck is first undone locally like a failure
  /// (the mail's later moves and deletes fail with it); a change being sent
  /// is left to its flush.
  Future<void> discardMutation(int id);

  /// Queues mutation [id] again as a fresh change at the end of the queue
  /// (attempts and error cleared), so the next sync cycle retries it after
  /// any change queued since.
  Future<void> retryMutation(int id);

  /// Tries to remove a pending change for [emailId] of [changeType] from the
  /// queue. Returns true if a pending change was found and removed.
  Future<bool> cancelPendingChange(String emailId, String changeType);

  /// Runs [apply] and returns its result with the queued changes it created,
  /// as ids (in queue order) per email id. Undo stores them to cancel exactly
  /// those changes later ([cancelOps]).
  Future<(T, Map<String, List<int>>)> captureOps<T>(Future<T> Function() apply);

  /// Cancels the queued changes [ids] that nothing was sent for yet (not
  /// claimed by a flush, no attempt), latest first, as [cancelPendingChange]
  /// does. Returns the ids it cancelled; an id that is gone (applied,
  /// superseded, discarded) or may have reached the server is not.
  Future<Set<int>> cancelOps(Iterable<int> ids);

  /// Snoozes the email until [until]. It will be moved to a "Snoozed" mailbox.
  Future<void> snoozeEmail(String emailId, DateTime until);

  /// Checks for expired snoozes and moves them back to their original mailbox.
  /// Returns the number of emails woken up.
  Future<int> wakeUpEmails(String accountId);

  /// Whether [mailboxPath] is [accountId]'s Snoozed folder.
  Future<bool> isSnoozedMailbox(String accountId, String mailboxPath);

  /// Puts a snooze back on [emailId] locally only, without queuing anything.
  /// For an Undo whose move out of the Snoozed folder was cancelled before it
  /// reached the server: the server never lost the snooze, but the optimistic
  /// move cleared it from the local row.
  Future<void> restoreLocalSnooze(
    String emailId, {
    required DateTime until,
    String? fromMailboxPath,
  });

  /// Restores previously deleted/moved emails to the local database.
  /// Used for the "Undo" feature when the original rows were hard-deleted (IMAP).
  Future<void> restoreEmails(List<Email> emails);

  /// Finds an email in [accountId]'s mailboxes by its RFC 2822 Message-ID header.
  /// Returns null if not found. Used during undo to locate an email after its
  /// IMAP UID changed (e.g. after a server-applied move assigned a new UID).
  /// When several rows share the Message-ID (e.g. the Sent copy of a self-sent
  /// mail), the one in [preferMailboxPath] wins.
  Future<Email?> findEmailByMessageId(
    String accountId,
    String messageId, {
    String? preferMailboxPath,
  });

  /// Applies locally stored active Sieve rules to INBOX emails that have not
  /// been processed yet. Records each processed email in LocalSieveApplied so
  /// the same email is never filtered twice (across restarts or re-syncs).
  /// Returns the number of emails where a rule matched and an action was taken.
  Future<int> applySieveRules(String accountId);

  /// Counts how many INBOX messages of [accountId] would be matched by the
  /// given [scriptContent] if it were run now. A message counts as matched
  /// whenever any rule's test fires, even when the resulting actions are a
  /// pure `keep` (no visible effect). Ignores LocalSieveApplied so a previously
  /// filtered message is still counted.
  ///
  /// Throws `SieveParseException` when [scriptContent] cannot be parsed.
  Future<int> previewSieveRuleMatches(String accountId, String scriptContent);

  /// Runs [scriptContent] against every INBOX message of [accountId] (regardless
  /// of LocalSieveApplied state) and enqueues the resulting moves/deletes/flag
  /// changes. Each processed message that has a Message-ID is recorded in
  /// LocalSieveApplied; mail without one is filtered but not recorded.
  /// Returns the number of matched messages.
  ///
  /// Throws `SieveParseException` when [scriptContent] cannot be parsed.
  Future<int> applySieveScriptToInbox(String accountId, String scriptContent);

  /// Emits the accountId whenever a new change is enqueued locally.
  /// Used by AccountSyncManager to trigger an immediate flush.
  Stream<String> get onChangesQueued;

  /// Returns a stream that emits once for each JMAP push event (RFC 8887
  /// `StateChange`) received from the server's EventSource URL.
  ///
  /// Completes immediately — emitting nothing — if the account does not
  /// support push (IMAP accounts, or JMAP servers without an eventSourceUrl).
  /// Callers should fall back to polling when the stream ends.
  Stream<void> watchJmapPush(String accountId, String password);

  /// Compares local UIDs/IDs against the server's "ground truth" for [mailboxPath].
  /// Returns a [ReliabilityResult] containing any discrepancies found.
  Future<ReliabilityResult> verifySyncReliability(
    String accountId,
    String mailboxPath,
  );

  /// Gathers an on-demand diagnostic snapshot for a single folder, lining up
  /// the cached folder count, the local cache and the server's live view so a
  /// discrepancy (e.g. a folder that shows 0 yet contains mail, #511) is
  /// explained rather than silent. A failed server check is reported via
  /// [MailboxDiagnostics.error] instead of throwing.
  Future<MailboxDiagnostics> diagnoseMailbox(
    String accountId,
    String mailboxPath,
  );

  /// Removes orphaned thread rows in [mailboxPath] — thread rows backed by no
  /// email currently in the folder, which the folder view otherwise shows as
  /// phantom conversations (#523). Returns the number of rows removed.
  Future<int> sweepOrphanThreads(String accountId, String mailboxPath);

  /// Force resync of [accountId], mark-and-sweep (#1236): resets the
  /// sync checkpoints so the next sync of each folder refetches it
  /// completely and then removes the cached mail it did not find (a mail
  /// with a queued change stays until the change settles). Deletes no row
  /// up front, so ids, bodies, attachments and queued changes are kept.
  Future<void> clearForResync(String accountId);

  /// The last step of an account's force resync, after the folder list was
  /// read again: removes the cached mail recorded in a folder the account
  /// no longer has, which no folder's refetch reaches (a mail with a queued
  /// change stays until the change settles).
  Future<void> sweepRowsOutsideFolders(String accountId);

  /// Removes the cached mail of [accountId]'s Starred folders (role
  /// `flagged`), which are not synced (`isDuplicateOfOtherFolders`): the
  /// copies an older version stored there would only go stale. A mail with
  /// a queued change stays until the change settles.
  Future<void> sweepStarredFolderRows(String accountId);

  /// Like [clearForResync] but scoped to a single mailbox: resets that
  /// mailbox's checkpoint so its next sync refetches and sweeps it.
  /// Other mailboxes are untouched.
  Future<void> clearMailboxForResync(String accountId, String mailboxPath);
}

/// Outcome of an [EmailRepository.sendNow] call for the targeted outbox row.
enum SendNowOutcome {
  /// The message was transmitted and removed from the queue.
  sent,

  /// The send failed with a retriable error; the row stays queued and backs
  /// off for a later automatic retry.
  transientFailed,

  /// The send failed permanently (e.g. a 5xx SMTP rejection); the row is
  /// marked failed and will not be retried automatically.
  permanentlyFailed,

  /// No send was attempted for the row (e.g. it was not yet eligible, or a
  /// concurrent flush handled it) and it remains queued.
  queued,
}

/// The result of an [EmailRepository.sendNow] call: the [outcome] plus, on
/// failure, a human-readable [message] explaining why, suitable for a SnackBar.
class SendNowResult {
  const SendNowResult(this.outcome, {this.message, this.warning});

  final SendNowOutcome outcome;
  final String? message;

  /// For [SendNowOutcome.sent]: what went wrong although the message went out,
  /// e.g. "Not delivered to carol@example.com: 5.1.2 Mailbox does not exist."
  /// when the server refused some recipients after accepting the submission.
  final String? warning;
}
