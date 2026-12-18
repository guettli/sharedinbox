import 'dart:async';
import 'dart:convert';
import 'dart:developer' show log;
import 'dart:io';
import 'dart:math' show min;

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sharedinbox/core/db_schema_version.dart';
import 'package:sharedinbox/core/repositories/notification_rule_repository.dart'
    show notifiedImapLocationKey;
import 'package:sharedinbox/core/storage/db_encryption.dart';
import 'package:sharedinbox/core/storage/db_open_result.dart';
import 'package:sharedinbox/core/storage/secure_storage.dart';
import 'package:sharedinbox/core/utils/message_id_utils.dart';
import 'package:sharedinbox/data/db/busy_retry.dart';
import 'package:sharedinbox/data/db/db_encryption_migration.dart';
import 'package:sharedinbox/data/db/keyword_fold.dart';
import 'package:sharedinbox/data/storage/flutter_secure_storage_impl.dart';
import 'package:sqlite3/sqlite3.dart' show Database, SqliteException, sqlite3;

part 'database.g.dart';

// ── Tables ────────────────────────────────────────────────────────────────────

class Accounts extends Table {
  TextColumn get id => text()();
  TextColumn get displayName => text()();
  TextColumn get email => text()();
  TextColumn get imapHost => text()();
  IntColumn get imapPort => integer()();
  BoolColumn get imapSsl => boolean()();
  TextColumn get smtpHost => text()();
  IntColumn get smtpPort => integer()();
  BoolColumn get smtpSsl => boolean()();
  // Added in schema v2:
  TextColumn get accountType => text().withDefault(const Constant('imap'))();
  TextColumn get jmapUrl => text().nullable()();
  // Added in schema v3:
  TextColumn get username => text().withDefault(const Constant(''))();
  // Added in schema v13:
  BoolColumn get verbose => boolean().withDefault(const Constant(false))();
  // Added in schema v15: ManageSieve (RFC 5804) settings for IMAP accounts.
  TextColumn get manageSieveHost => text().withDefault(const Constant(''))();
  IntColumn get manageSievePort =>
      integer().withDefault(const Constant(4190))();
  BoolColumn get manageSieveSsl =>
      boolean().withDefault(const Constant(true))();
  // Added in schema v16: tri-state probe result.
  // null  = not probed yet (treat as available; show UI)
  // true  = probe succeeded; show ManageSieve UI
  // false = probe failed; hide ManageSieve UI (server doesn't support it)
  BoolColumn get manageSieveAvailable => boolean().nullable()();
  // Added in schema v54: per-account plain-text signature. Nullable (not
  // defaulted) so that a data migration reading the accounts dataclass at an
  // earlier version — before this column exists — maps the absent value to
  // null instead of tripping the generated mapper's null-check. Read back as
  // '' via [AccountRepositoryImpl].
  TextColumn get signature => text().nullable()();
  // Added in schema v56: master switch for per-account new-mail notifications.
  // Nullable (read back as false) for the same migration-safety reason as
  // [signature] above — a data migration that maps the Accounts dataclass at an
  // earlier schema version must see an absent column as null, not trip the
  // generated mapper's null-check.
  BoolColumn get notificationsEnabled => boolean().nullable()();
  // Added in schema v88: when the user confirmed on this device that the
  // account's legacy plaintext notes move into encrypted entries (#1375).
  // Local only, never synced; null = not confirmed.
  DateTimeColumn get legacyNotesMigrationConfirmedAt => dateTime().nullable()();
  // Added in schema v91: from when the prompt to merge a second Sent folder
  // into the server's one may show again (core/models/duplicate_sent.dart).
  // null = ask; "Not now" stores now + 14 days, "Don't ask again" a date the
  // prompt never reaches. Local only, never synced. Nullable for the same
  // migration-safety reason as [signature].
  DateTimeColumn get duplicateSentPromptAfter => dateTime().nullable()();

  @override
  Set<Column> get primaryKey => {id};
}

@DataClassName('MailboxRow')
class Mailboxes extends Table {
  TextColumn get id => text()();
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  // Opaque server-side identifier used as a foreign key by [Emails],
  // [Threads] and outbound protocol requests. For IMAP this equals the
  // hierarchical folder path (e.g. "INBOX/Work"); for JMAP it is the
  // server-assigned mailbox ID (e.g. "a").
  TextColumn get path => text()();
  TextColumn get name => text()();
  IntColumn get unreadCount => integer().withDefault(const Constant(0))();
  IntColumn get totalCount => integer().withDefault(const Constant(0))();
  // Added in schema v74: the read sequence (SYNC-REDESIGN.md §4.1) taken
  // right before the server read that stored [unreadCount] (IMAP STATUS,
  // JMAP Mailbox/get). The unread count shown is the server's plus the
  // effect of the changes it does not reflect yet: the ones not acked, and
  // the ones acked after this sequence (§7).
  IntColumn get unreadSeq => integer().withDefault(const Constant(0))();
  // Added in schema v8: JMAP role (e.g. "inbox", "sent", "trash").
  TextColumn get role => text().nullable()();
  // Added in schema v47: hierarchical, human-readable path used by the UI
  // and by Sieve `fileinto`. Equal to [path] for IMAP; for JMAP built from
  // the `parentId` chain of names joined with `/`.
  TextColumn get displayPath => text().withDefault(const Constant(''))();
  // Added in schema v47: parent mailbox server ID (JMAP). Null for a root
  // or for IMAP.
  TextColumn get parentId => text().nullable()();
  // Added in schema v75: the mailbox overlay (SYNC-REDESIGN.md §7, phase 5).
  // [name] is the effective name, `COALESCE(local_name, srv_name)`; only
  // the mailbox state writer writes these. [srvName] is the name the
  // server last gave (null while the mailbox has no server copy);
  // [localName] the fold of the mailbox's queued `create_mailbox` /
  // `rename_mailbox` ops (null: none). [isLocal]: created offline, no
  // server copy yet; [path] is then a stand-in (the guessed IMAP path, or
  // `~new:…` on JMAP) that the create's ack replaces by the server's.
  // [srvSeq]: the read sequence (§4.1) of the read or ack that last wrote
  // [srvName], so an older read cannot put a confirmed rename back.
  TextColumn get srvName => text().nullable()();
  TextColumn get localName => text().nullable()();
  BoolColumn get isLocal => boolean().withDefault(const Constant(false))();
  IntColumn get srvSeq => integer().withDefault(const Constant(0))();
  // Added in schema v76 (phase 5b): folder move and delete as ops.
  // [localHidden]: the fold of a queued `delete_mailbox` op; a hidden
  // mailbox shows nowhere (lists, counts, pickers, sync). [localParent]:
  // the fold of the latest queued `move_mailbox` op, the new parent's
  // `path` (`''` for the top level; null: none). [parentId] stays the
  // parent the server gave (JMAP; a create's parent until its ack); the
  // parent a folder shows below is [localParent] when set, else
  // [parentId] (`effectiveMailboxParent`).
  BoolColumn get localHidden => boolean().withDefault(const Constant(false))();
  TextColumn get localParent => text().nullable()();
  // Added in schema v79 (#1315): the server's id of an IMAP folder, RFC
  // 8474 `MAILBOXID` (`OBJECTID` capability), which a RENAME keeps. A
  // folder listing stores it (STATUS); a folder another client renamed or
  // moved is followed by it. Null: the server gives none, or no listing
  // read it yet. Unused on JMAP (there [path] is the id).
  TextColumn get srvMailboxId => text().nullable()();

  @override
  Set<Column> get primaryKey => {id};
}

class Emails extends Table {
  TextColumn get id => text()();
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  TextColumn get mailboxPath => text()();
  IntColumn get uid => integer()();
  TextColumn get subject => text().nullable()();
  DateTimeColumn get sentAt => dateTime().nullable()();
  DateTimeColumn get receivedAt => dateTime()();
  // JSON-encoded List<{name,email}>
  TextColumn get fromJson => text().withDefault(const Constant('[]'))();
  TextColumn get toAddresses => text().withDefault(const Constant('[]'))();
  TextColumn get ccJson => text().withDefault(const Constant('[]'))();
  // Added in schema v59: RFC 5322 Reply-To addresses (#919).
  TextColumn get replyToJson => text().withDefault(const Constant('[]'))();
  // Added in schema v61: Bcc addresses, known for mail you sent (#1097).
  TextColumn get bccJson => text().withDefault(const Constant('[]'))();
  // Added in schema v64: the message size in bytes (IMAP RFC822.SIZE, JMAP
  // Email `size`), for the Advanced Search size condition. Null for rows
  // cached before v64 until a sync or reconcile pass fills it in.
  IntColumn get sizeBytes => integer().nullable()();
  TextColumn get preview => text().nullable()();
  BoolColumn get isSeen => boolean().withDefault(const Constant(false))();
  BoolColumn get isFlagged => boolean().withDefault(const Constant(false))();
  BoolColumn get hasAttachment =>
      boolean().withDefault(const Constant(false))();
  // Added in schema v14: email threading.
  TextColumn get threadId => text().nullable()();
  TextColumn get messageId => text().nullable()();
  TextColumn get inReplyTo => text().nullable()();
  // Space-separated list of Message-IDs (RFC 2822 References header).
  TextColumn get references => text().nullable()();

  // Added in schema v22:
  DateTimeColumn get snoozedUntil => dateTime().nullable()();
  TextColumn get snoozedFromMailboxPath => text().nullable()();

  // Added in schema v23: RFC 2369 List-Unsubscribe header value.
  TextColumn get listUnsubscribeHeader => text().nullable()();

  // Added in schema v52: a local "virtual" copy of a self-sent message, shown
  // in the inbox immediately for note-taking; the real message fills it in
  // place once it arrives via sync (#545). Local rows have uid 0 and no
  // server counterpart, so sync's deletion reconciliation must skip them,
  // and their changes are parked until the server copy is matched (v74).
  BoolColumn get isLocal => boolean().withDefault(const Constant(false))();

  // Added in schema v71: a local row ([isLocal]) that is the Sent-folder copy
  // of a message we sent (#918), not the self-send note in the inbox (#545).
  // Until v71 the row id said so; ids are opaque now.
  BoolColumn get isVirtualSentCopy =>
      boolean().withDefault(const Constant(false))();

  // Added in schema v53: a server-assigned, mailbox-independent message
  // identifier that survives IMAP MOVE/COPY (RFC 8474 OBJECTID `EMAILID`, or
  // Gmail's `X-GM-MSGID`). Null when the server doesn't advertise either
  // extension — the `(accountId, mailboxPath, uid)` scheme in [id] remains the
  // baseline identity. Used to relink a locally cached row to its new UID after
  // a folder move instead of deleting and re-inserting it (#589).
  TextColumn get serverEmailId => text().nullable()();

  // Added in schema v70: where the server has this message, as last known
  // to sync (SYNC-REDESIGN.md §2, §6). Sync finds a row by these columns,
  // never by building or parsing [id], and never by [mailboxPath], which
  // already shows the destination of a queued move. Unique per account
  // (indexes `emails_srv_imap_location` / `emails_srv_jmap_id`). All null
  // for local "virtual" rows ([isLocal]), and on the rare row whose
  // location another row took over.
  //
  // IMAP: the folder and UID the server has the message under, and that
  // folder's UIDVALIDITY when the UID was learnt (null when unknown).
  TextColumn get srvMailboxPath => text().nullable()();
  IntColumn get srvUid => integer().nullable()();
  IntColumn get srvUidValidity => integer().nullable()();
  // JMAP: the server's Email id.
  TextColumn get srvJmapId => text().nullable()();

  // Added in schema v72: the `keywords` overlay (SYNC-REDESIGN.md §2). The
  // read/star/snooze state the app shows ([isSeen], [isFlagged],
  // [snoozedUntil]) is `COALESCE(local_<field>, srv_<field>)`: `srv_` is
  // what the server last said, written only by the server-write gate
  // (`EmailStateWriter`); `local_` is the user's pending intent, folded
  // from the row's queued changes (NULL: none). All three are written
  // together by the email state writer. A `local_snoozed_until` of 0 (the
  // epoch) means "not snoozed" (`snoozeCleared`).
  BoolColumn get srvIsSeen => boolean().withDefault(const Constant(false))();
  BoolColumn get srvIsFlagged => boolean().withDefault(const Constant(false))();
  DateTimeColumn get srvSnoozedUntil => dateTime().nullable()();
  BoolColumn get localIsSeen => boolean().nullable()();
  BoolColumn get localIsFlagged => boolean().nullable()();
  DateTimeColumn get localSnoozedUntil => dateTime().nullable()();
  // The read sequence (`sync_read_seq`) of the server read that last wrote
  // the `srv_` keyword columns; an older read no longer writes them
  // (SYNC-REDESIGN.md §4.2–§4.3).
  IntColumn get srvKeywordsSeq => integer().withDefault(const Constant(0))();

  // Added in schema v73: the `location` overlay (SYNC-REDESIGN.md §2,
  // phase 4a). The folder the app shows ([mailboxPath]) is the empty string
  // when the row is hidden ([localHidden], or [srvGone] with no pending
  // move), else `COALESCE(local_mailbox_path, srv_mailbox_path)`.
  // [srvMailboxPath] (v70) is the server's folder (IMAP path or JMAP mailbox
  // id; for a row without a server copy, its own folder); [localMailboxPath]
  // the destination of the row's pending move, snooze or unsnooze (NULL:
  // none); [localHidden] a pending delete for good; [srvGone] that the
  // server no longer has the mail. All are written by `EmailStateWriter`
  // together with [mailboxPath]. A row that is [srvGone] is deleted once it
  // has no pending, in-flight, stuck or acked change left.
  TextColumn get localMailboxPath => text().nullable()();
  BoolColumn get localHidden => boolean().withDefault(const Constant(false))();
  BoolColumn get srvGone => boolean().withDefault(const Constant(false))();
  // The read sequence of the server read (or ack) that last wrote the
  // location group ([srvMailboxPath], [srvGone]); an older read no longer
  // writes it (SYNC-REDESIGN.md §4.2–§4.3).
  IntColumn get srvLocationSeq => integer().withDefault(const Constant(0))();

  // Added in schema v78: a row [srvGone] by the absence rule of its IMAP
  // folder that waits for another folder's sync to store its mail, so a
  // move by another client carries the row over (#1313, SYNC.md §6a,
  // "Foreign move, source synced first"). [foreignMoveWaitSeq] is the read
  // sequence of the enumeration that found it gone (a folder whose sync
  // started after it was searched after it), [foreignMoveWaitSince] when
  // that was (the wait's cap). Both null: not waiting. They mean something
  // only while [srvGone]; written by `EmailStateWriter`'s `markGone`.
  IntColumn get foreignMoveWaitSeq => integer().nullable()();
  DateTimeColumn get foreignMoveWaitSince => dateTime().nullable()();

  @override
  Set<Column> get primaryKey => {id};
}

class EmailBodies extends Table {
  TextColumn get emailId =>
      text().references(Emails, #id, onDelete: KeyAction.cascade)();
  TextColumn get textBody => text().nullable()();
  TextColumn get htmlBody => text().nullable()();
  // JSON-encoded List<{filename,contentType,size}>
  TextColumn get attachmentsJson => text().withDefault(const Constant('[]'))();
  // Added in schema v9: when the body was last fetched from the server.
  // Null for rows cached before this column was added (treated as expired).
  DateTimeColumn get cachedAt => dateTime().nullable()();
  // Added in schema v20: raw or parsed headers
  TextColumn get headersJson => text().nullable()();
  // Added in schema v28: serialised MimePart tree (JSON)
  TextColumn get mimeTreeJson => text().nullable()();
  // Added in schema v48: cached body size in characters (textBody + htmlBody
  // length). Populated on write; null for rows cached before v48.
  IntColumn get bodySize => integer().nullable()();

  @override
  Set<Column> get primaryKey => {emailId};
}

/// One row per attachment file that lives on the local file system under the
/// cache directory. Written by [EmailRepository.downloadAttachment] after
/// the bytes have been flushed to disk. Cascade-deleted with the parent email.
// Added in schema v48.
@DataClassName('AttachmentFileRow')
class AttachmentFiles extends Table {
  TextColumn get emailId =>
      text().references(Emails, #id, onDelete: KeyAction.cascade)();
  TextColumn get filename => text()();
  IntColumn get size => integer()();
  DateTimeColumn get downloadedAt => dateTime()();

  @override
  Set<Column> get primaryKey => {emailId, filename};
}

@DataClassName('ThreadRow')
class Threads extends Table {
  TextColumn get id => text()(); // the threadId
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  TextColumn get mailboxPath => text()();
  TextColumn get subject => text().nullable()();
  DateTimeColumn get latestDate => dateTime()();
  IntColumn get messageCount => integer().withDefault(const Constant(1))();
  BoolColumn get hasUnread => boolean().withDefault(const Constant(false))();
  BoolColumn get isFlagged => boolean().withDefault(const Constant(false))();
  // Added in schema v60: any message in the thread has an attachment.
  BoolColumn get hasAttachment =>
      boolean().withDefault(const Constant(false))();
  // JSON-encoded List<{name,email}>
  TextColumn get participantsJson => text().withDefault(const Constant('[]'))();
  TextColumn get preview => text().nullable()();
  TextColumn get latestEmailId => text()();
  TextColumn get emailIdsJson => text().withDefault(const Constant('[]'))();
  // Added in schema v63: IMAP UID of [latestEmailId], the tiebreaker for
  // threads whose latest message is from the same second (0 for JMAP and
  // local rows).
  IntColumn get latestUid => integer().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {accountId, mailboxPath, id};
}

/// Protocol-agnostic outbound change queue.
/// Local mutations are written here before being sent to the server,
/// enabling offline-first behaviour and durable retries.
@DataClassName('PendingChangeRow')
class PendingChanges extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  TextColumn get resourceType => text()();
  TextColumn get resourceId => text()();
  // "flag_seen" | "flag_flagged" | "add_keywords" | "move" | "delete"
  //   | "snooze" | "unsnooze" | "clear_snooze" (strip `snz:` keywords only)
  // Since v75, with [resourceType] "Mailbox" and [resourceId] a
  // `mailboxes.id`: "create_mailbox" | "rename_mailbox" (mailbox ops,
  // SYNC-REDESIGN.md §7).
  TextColumn get changeType => text()();
  // JSON payload, e.g. {"seen": true} or {"dest": "Archive"}
  TextColumn get payload => text()();
  DateTimeColumn get createdAt => dateTime()();
  IntColumn get attempts => integer().withDefault(const Constant(0))();
  TextColumn get lastError => text().nullable()();
  // "pending" (queued or retrying) | "inflight" (a flush claimed it and may
  // be sending it right now) | "failed" (gave up: retry limit reached or
  // the server refused it). A failed row is never flushed and protects no
  // local value from sync; it waits for Retry or Discard (SYNC.md §6).
  // Since v72 also "stuck" and "acked", since v74 "parked" (the mail has
  // no server copy yet: a virtual row, a JMAP mail without a known id; not
  // flushed until it has one) and "shadow" (see [origin]).
  TextColumn get state => text().withDefault(const Constant('pending'))();
  // While "inflight": until when the claim holds. A flush that finds an
  // expired lease (the app was killed mid-send) treats the change as maybe
  // sent: one attempt is charged and it is sent again (SYNC.md §6).
  DateTimeColumn get leaseUntil => dateTime().nullable()();
  // While "inflight": which flush holds the claim (random per flush). Every
  // outcome write checks it, so a flush that lost its claim (lease expired
  // and taken over) cannot overwrite the new one.
  TextColumn get claimToken => text().nullable()();
  // Added in schema v72. "acked": the server applied the change, and it
  // keeps folding into the row's `local_*` keyword columns until a server
  // read started after the ack ([ackSeq], a read sequence) agrees, or a
  // second one contradicts it (SYNC-REDESIGN.md §4.4–§4.5). Only changes
  // that write a keyword column are acked; the others are deleted when
  // applied, as before.
  IntColumn get ackSeq => integer().nullable()();
  // The read sequence of the first post-ack read that contradicted an
  // acked change; a later contradicting read drops it (`op.contradicted`).
  IntColumn get contradictedSeq => integer().nullable()();
  // Added in schema v74: who queued the change (SYNC-REDESIGN.md §3). Null
  // for the user's own (and the app's automatic) changes;
  // `counterpart:<id>` for a shadow change: the effect, on the twin row of
  // a counterpart account (the same server mailbox seen through the other
  // protocol), of the change `<id>` queued on the primary row. A shadow
  // (state "shadow") folds but is never flushed; it is acked with its
  // primary and dropped when its primary is cancelled, superseded, failed
  // or discarded (§6).
  TextColumn get origin => text().nullable()();
}

/// The read sequence (SYNC-REDESIGN.md §4.1): one persistent counter, taken
/// right before each server read (`UID FETCH`, `Email/get`, …) and at each
/// ack, so every repository instance and isolate orders reads against
/// local changes the same way. One row, `id = 1`.
@DataClassName('ReadSequenceRow')
class ReadSequence extends Table {
  @override
  String get tableName => 'sync_read_seq';

  IntColumn get id => integer()();
  IntColumn get seq => integer().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {id};
}

/// Sync checkpoint per (account, resource type).
/// Stores the server-side state token used for incremental sync.
/// For JMAP: the opaque `state` string from Mailbox/get or Email/get.
/// For IMAP: a JSON object with last-synced UID / MODSEQ per mailbox.
@DataClassName('SyncStateRow')
class SyncStates extends Table {
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  TextColumn get resourceType => text()();
  TextColumn get state => text()();
  DateTimeColumn get syncedAt => dateTime()();

  @override
  Set<Column> get primaryKey => {accountId, resourceType};
}

/// Lightweight audit trail for each sync cycle.
/// Useful for debugging and surfacing "last synced" timestamps in the UI.
@DataClassName('SyncLogRow')
class SyncLogs extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  // "ok" | "error" | "offline" (server not reachable, not for long yet)
  TextColumn get result => text()();
  TextColumn get errorMessage => text().nullable()();
  // "imap" | "jmap"
  TextColumn get protocol => text().withDefault(const Constant(''))();
  IntColumn get itemsSynced => integer().withDefault(const Constant(0))();
  IntColumn get mailboxesSynced => integer().withDefault(const Constant(0))();
  IntColumn get pendingFlushed => integer().withDefault(const Constant(0))();
  IntColumn get emailsSkipped => integer().withDefault(const Constant(0))();
  IntColumn get bytesTransferred => integer().withDefault(const Constant(0))();
  DateTimeColumn get startedAt => dateTime()();
  DateTimeColumn get finishedAt => dateTime()();
  // Added in schema v13: raw protocol log when account.verbose == true.
  TextColumn get protocolLog => text().nullable()();
  // Added in schema v33: stack trace and permanent flag for error entries.
  TextColumn get errorStackTrace => text().nullable()();
  BoolColumn get isPermanent => boolean().withDefault(const Constant(false))();
}

/// Per-mailbox breakdown for a single sync cycle.
/// Each row is a child of one SyncLogs row.
@DataClassName('SyncLogMailboxRow')
class SyncLogMailboxes extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get syncLogId =>
      integer().references(SyncLogs, #id, onDelete: KeyAction.cascade)();
  TextColumn get mailboxPath => text()();
  IntColumn get fetched => integer().withDefault(const Constant(0))();
  IntColumn get skipped => integer().withDefault(const Constant(0))();
  IntColumn get bytesTransferred => integer().withDefault(const Constant(0))();
  // Added in schema v30: how long this mailbox took to sync, in milliseconds.
  IntColumn get durationMs => integer().nullable()();
  // Added in schema v44: human-readable mailbox name for display.
  // For JMAP accounts mailboxPath holds the opaque server id (e.g. "a"),
  // so this holds the label (e.g. "Inbox"). Nullable so pre-v44 rows still
  // load — the UI falls back to mailboxPath when this is null.
  TextColumn get mailboxName => text().nullable()();
  // Added in schema v90: the folder's hierarchical path (e.g.
  // "[Gmail]/Drafts"), so two folders with the same leaf name tell apart in
  // the report. Null for older rows — the UI falls back to mailboxName.
  TextColumn get mailboxDisplayPath => text().nullable()();
  // Added in schema v90: why this folder failed in the cycle; null when it
  // synced. A failed folder used to be missing from the per-folder table.
  TextColumn get errorMessage => text().nullable()();
}

/// Stores the result of the periodic "ground truth" verification.
@DataClassName('SyncHealthRow')
class SyncHealth extends Table {
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  DateTimeColumn get lastVerifiedAt => dateTime()();
  BoolColumn get isHealthy => boolean()();
  // JSON summary of discrepancies (missingLocally, missingOnServer, etc.)
  TextColumn get discrepancySummary => text().nullable()();
  // Human-readable reason the last verification failed to complete (e.g. a
  // JMAP/IMAP connection or auth error). Null when the check ran to completion.
  TextColumn get lastError => text().nullable()();

  @override
  Set<Column> get primaryKey => {accountId};
}

/// Auto-saved compose drafts — persisted across app restarts.
class Drafts extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get accountId => text().nullable()();

  /// Set for replies/reply-alls; null for new messages.
  TextColumn get replyToEmailId => text().nullable()();
  TextColumn get toText => text().withDefault(const Constant(''))();
  TextColumn get ccText => text().withDefault(const Constant(''))();
  // Added in schema v65: Bcc recipients typed in compose (#1126).
  TextColumn get bccText => text().withDefault(const Constant(''))();
  TextColumn get subjectText => text().withDefault(const Constant(''))();
  TextColumn get bodyText => text().withDefault(const Constant(''))();
  DateTimeColumn get updatedAt => dateTime()();
  // Added in schema v24: IMAP UID string ("mailbox:uid") on the server.
  TextColumn get imapServerId => text().nullable()();
  // Added in schema v42: JMAP Email id on the server.
  TextColumn get jmapServerId => text().nullable()();
  // Added in schema v42: local edits not yet pushed to the server.
  BoolColumn get dirty => boolean().withDefault(const Constant(true))();
  // Added in schema v66: JSON list of the draft's attachment files (#955),
  // see `encodeDraftAttachments`.
  TextColumn get attachmentsJson => text().withDefault(const Constant('[]'))();
}

/// Tombstones for drafts that were deleted locally but still need to be
/// removed from the server on the next sync cycle.
// Added in schema v42.
@DataClassName('DraftTombstoneRow')
class DraftTombstones extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  // IMAP UID string or JMAP Email id on the server.
  TextColumn get serverId => text()();
  DateTimeColumn get createdAt => dateTime()();
}

/// Ephemeral public/private key pair generated for secure account sharing.
/// Expires after 20 minutes; used to decrypt an incoming encrypted-accounts QR.
@DataClassName('ShareKeyRow')
class ShareKeys extends Table {
  /// Random 16-byte key ID, hex-encoded.  Identifies which key pair the sender
  /// used so the receiver can look it up even if multiple pairs exist.
  TextColumn get id => text()();

  /// Base64-encoded X25519 public key (32 bytes).
  TextColumn get publicKey => text()();

  /// Base64-encoded X25519 private key (32 bytes).
  TextColumn get privateKey => text()();
  DateTimeColumn get expiresAt => dateTime()();

  @override
  Set<Column> get primaryKey => {id};
}

@DataClassName('SearchHistoryRow')
class SearchHistoryEntries extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get query => text()();
  DateTimeColumn get searchedAt => dateTime()();
}

@DataClassName('LocalSieveScriptRow')
class LocalSieveScripts extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  TextColumn get name => text()();
  TextColumn get content => text().withDefault(const Constant(''))();
  BoolColumn get isActive => boolean().withDefault(const Constant(false))();
}

@DataClassName('UndoActionRow')
class UndoActions extends Table {
  TextColumn get id => text()();
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  // JSON-encoded UndoAction
  TextColumn get dataJson => text()();
  DateTimeColumn get createdAt => dateTime()();

  @override
  Set<Column> get primaryKey => {id};
}

/// Records which emails have already had local Sieve rules applied.
/// Keyed by (accountId, messageId) so the same email is never processed twice,
/// even across restarts or re-syncs.
@DataClassName('LocalSieveAppliedRow')
class LocalSieveApplied extends Table {
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  // RFC 2822 Message-ID header value — stable across folder moves.
  TextColumn get messageId => text()();
  DateTimeColumn get appliedAt => dateTime()();

  @override
  Set<Column> get primaryKey => {accountId, messageId};
}

/// Per-account "pop up for these mails" rules. Mail on an account fires a
/// notification when it matches ANY of that account's rules (OR-combined). The
/// filter is stored as JSON ([FilterGroup]) in [expressionJson].
// Added in schema v56.
@DataClassName('NotificationRuleRow')
class NotificationRules extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  // Optional human label; null means the UI renders a summary of the filter.
  TextColumn get name => text().nullable()();
  // JSON-encoded FilterGroup (see lib/core/filter/filter_json.dart).
  TextColumn get expressionJson => text()();
  DateTimeColumn get createdAt => dateTime()();
}

/// Bookkeeping so each new message pops up at most once. A row means the
/// message has already been considered for a notification (matched or not). No
/// foreign key on [emailId] so the record survives a force-resync that deletes
/// and re-inserts the same message.
// Added in schema v56.
@DataClassName('NotifiedEmailRow')
class NotifiedEmails extends Table {
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  TextColumn get emailId => text()();
  DateTimeColumn get notifiedAt => dateTime()();

  @override
  Set<Column> get primaryKey => {accountId, emailId};
}

/// The folders the app keeps its own data in (ENCRYPTED-OBJECTS.md §3,
/// #1364): `SharedInbox` and its `Keys` and `Data` subfolders, as a folder
/// listing found them on the server. They show nowhere (lists, pickers,
/// counts, search) and their mail is never synced. Recorded by path, never
/// matched by a folder's name alone.
// Added in schema v81.
@DataClassName('AppDataFolderRow')
class AppDataFolders extends Table {
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  // `Mailbox.path`: the IMAP path, or the JMAP mailbox id.
  TextColumn get path => text()();

  @override
  Set<Column> get primaryKey => {accountId, path};
}

/// One mail of the encrypted-object store (ENCRYPTED-OBJECTS.md §3, 5.1,
/// #1370): a version of a document in `SharedInbox/Data`, or a raw mail of
/// `SharedInbox/Keys`. [payload] is the outer RFC 5322 mail as stored on the
/// server — ciphertext; plaintext only lives in projections.
// Added in schema v82.
@DataClassName('MailObjectRow')
class MailObjects extends Table {
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  // `keys` or `data`.
  TextColumn get folder => text()();
  // The version's Message-ID (with angle brackets), chosen before upload.
  TextColumn get messageId => text()();
  // `X-SharedInbox-Item` (base64url); null for `keys` rows.
  TextColumn get itemHmac => text().nullable()();
  // The head, filled once a key could open the mail.
  TextColumn get itemId => text().nullable()();
  TextColumn get versionId => text().nullable()();
  // JSON list of versionIds.
  TextColumn get parents => text().nullable()();
  TextColumn get kind => text().nullable()();
  TextColumn get collectionId => text().nullable()();
  // The IMAP UID (as a string); null until the server confirmed the mail.
  TextColumn get serverId => text().nullable()();
  IntColumn get sizeBytes => integer().withDefault(const Constant(0))();
  // Written (or to be re-uploaded) locally, not confirmed by the server yet.
  BoolColumn get pendingUpload =>
      boolean().withDefault(const Constant(false))();
  // Superseded: its server copy goes in a foreground sync, then the row.
  BoolColumn get pendingDelete =>
      boolean().withDefault(const Constant(false))();
  // For each head of an item in conflict: the versionId of the head shown.
  TextColumn get conflictOf => text().nullable()();
  // Null: the body (over 256 KiB) was not fetched yet, or a confirmed blob
  // was evicted from the cache.
  BlobColumn get payload => blob().nullable()();
  // A log segment or pack replaced by a pack: the pack's Message-ID. Hidden
  // from readers; its server copy goes only once the pack is confirmed.
  // Added in schema v84 (#1372).
  TextColumn get coveredBy => text().nullable()();

  @override
  Set<Column> get primaryKey => {accountId, messageId};
}

/// The server's UIDs of the encrypted-object folders as the last pull saw
/// them (ENCRYPTED-OBJECTS.md 5.5): finds a version by Message-ID on a
/// server without `SEARCH HEADER`, and tells which mails vanished.
// Added in schema v82.
@DataClassName('MailObjectUidRow')
class MailObjectUids extends Table {
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  TextColumn get folder => text()();
  IntColumn get uidValidity => integer()();
  IntColumn get uid => integer()();
  TextColumn get messageId => text()();
  TextColumn get itemHmac => text().nullable()();
  IntColumn get sizeBytes => integer().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {accountId, folder, uid};
}

/// The rollback guard of an item (ENCRYPTED-OBJECTS.md 5.4): JSON
/// `{deviceId: max HLC seen}`. Outlives the versions it saw.
// Added in schema v82.
@DataClassName('MailObjectClockRow')
class MailObjectClocks extends Table {
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  TextColumn get itemHmac => text()();
  TextColumn get vvJson => text()();

  @override
  Set<Column> get primaryKey => {accountId, itemHmac};
}

/// This install's deviceId per account and its high-water marks
/// (ENCRYPTED-OBJECTS.md 5.3); the DB side of `DeviceIdentityResolver`.
// Added in schema v82.
@DataClassName('MailObjectDeviceRow')
class MailObjectDevices extends Table {
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  TextColumn get deviceId => text()();
  TextColumn get hlcHigh => text().nullable()();
  IntColumn get seqHigh => integer().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {accountId};
}

/// The events of the log segments and packs opened here
/// (ENCRYPTED-OBJECTS.md 5.4 item 2): deduped by `(deviceId, seq)` through
/// the key; an event outlives its segment.
// Added in schema v84 (#1372).
@DataClassName('MailObjectLogEventRow')
class MailObjectLogEvents extends Table {
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  // The log name, e.g. `review` for `review-seg` / `review-pack`.
  TextColumn get log => text()();
  TextColumn get deviceId => text()();
  IntColumn get seq => integer()();
  // The encoded HLC `h` of the event.
  TextColumn get hlc => text()();
  // The whole event as JSON.
  TextColumn get eventJson => text()();
  // The Message-ID of the segment or pack it was first read from.
  TextColumn get sourceMessageId => text()();

  @override
  Set<Column> get primaryKey => {accountId, log, deviceId, seq};
}

/// The decrypted blob cache (ENCRYPTED-OBJECTS.md 5.4 item 3): plaintext of
/// blobs read here, evicted oldest [lastUsedAt] first.
// Added in schema v84 (#1372).
@DataClassName('MailObjectBlobRow')
class MailObjectBlobs extends Table {
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  TextColumn get itemId => text()();
  TextColumn get contentType => text()();
  BlobColumn get bytes => blob()();
  // Decrypted bytes, counted against the cache budget.
  IntColumn get sizeBytes => integer()();
  DateTimeColumn get lastUsedAt => dateTime()();

  @override
  Set<Column> get primaryKey => {accountId, itemId};
}

/// The values of the device-state docs opened here (ENCRYPTED-OBJECTS.md
/// 5.4 item 4): one row per key and device; the effective value of a key is
/// the one with the highest [hlc].
// Added in schema v84 (#1372).
@DataClassName('MailObjectDeviceStateRow')
class MailObjectDeviceStates extends Table {
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  TextColumn get key => text()();
  TextColumn get deviceId => text()();
  TextColumn get hlc => text()();
  // The value as JSON; null = unset.
  TextColumn get valueJson => text().nullable()();

  @override
  Set<Column> get primaryKey => {accountId, key, deviceId};
}

/// The projection of the `entry` documents (ENCRYPTED-OBJECTS.md §6,
/// #1373): what lists and search read. Written only by the store's merge
/// (`EntryProjector`), never by the UI; no sync columns.
// Added in schema v85.
@DataClassName('EntryRow')
class Entries extends Table {
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  TextColumn get itemId => text()();
  TextColumn get itemHmac => text()();
  TextColumn get title => text().nullable()();
  TextColumn get body => text()();
  // JSON list of strings.
  TextColumn get tagsJson => text().withDefault(const Constant('[]'))();
  // `YYYY-MM-DD`.
  TextColumn get date => text().nullable()();
  // JSON `{due?, priority?, done, doneAt?}`.
  TextColumn get taskJson => text().nullable()();
  // JSON list of Message-IDs.
  TextColumn get linksJson => text().withDefault(const Constant('[]'))();
  // The encoded HLC of the version shown.
  TextColumn get versionId => text()();
  // Its wall clock, ms since the epoch.
  IntColumn get updatedAt => integer()();
  BoolColumn get hasConflict => boolean().withDefault(const Constant(false))();
  // Added in schema v88: the `createdAt` field, ms since the epoch (e.g.
  // the date of a migrated note, #1375); lists sort by
  // `COALESCE(created_at, updated_at)`.
  IntColumn get createdAt => integer().nullable()();

  @override
  Set<Column> get primaryKey => {accountId, itemId};
}

/// The `links` of the [Entries], one row per Message-ID (#1375): how the
/// mail detail screen and the note search find the entries of a mail.
/// Written only by `EntryProjector`, with the entry. Added in schema v88.
@DataClassName('EntryLinkRow')
class EntryLinks extends Table {
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  TextColumn get itemHmac => text()();
  // An RFC 2822 Message-ID.
  TextColumn get messageId => text()();

  @override
  Set<Column> get primaryKey => {accountId, itemHmac, messageId};
}

/// The decks of the encrypted personal data (#1379): the projection of the
/// `deck` docs, one per deck collection. Written only by the store's merge
/// (`DeckProjector`). Added in schema v86.
@DataClassName('DeckRow')
class Decks extends Table {
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  // The deck: its collection id.
  TextColumn get collectionId => text()();
  TextColumn get itemHmac => text()();
  TextColumn get name => text()();
  // The encoded HLC of the version shown.
  TextColumn get versionId => text()();
  // Its wall clock, ms since the epoch.
  IntColumn get updatedAt => integer()();
  BoolColumn get hasConflict => boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {accountId, collectionId};
}

/// Every version of a card the merge shows (#1379): one row per card per
/// source item, a member of a `card-batch` or a `card` doc. A projector call
/// replaces all rows of its source item. Added in schema v86.
@DataClassName('CardSourceRow')
class CardSources extends Table {
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  TextColumn get cardId => text()();
  TextColumn get sourceItemHmac => text()();
  // The deck.
  TextColumn get collectionId => text()();
  // `batch` or `doc` (CardSourceKind).
  TextColumn get sourceKind => text()();
  // The encoded HLC of the member or doc version.
  TextColumn get h => text()();
  // A `card` tombstone.
  BoolColumn get deleted => boolean().withDefault(const Constant(false))();
  TextColumn get front => text().withDefault(const Constant(''))();
  TextColumn get back => text().withDefault(const Constant(''))();
  // JSON list of strings.
  TextColumn get tagsJson => text().withDefault(const Constant('[]'))();
  BoolColumn get hasConflict => boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {accountId, cardId, sourceItemHmac};
}

/// The cards (#1379): per cardId the [CardSources] row with the highest `h`.
/// A winning tombstone stays (`deleted`), so a batch arriving later with a
/// lower `h` cannot bring a deleted card back. Added in schema v86.
@DataClassName('CardRow')
class Cards extends Table {
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  TextColumn get cardId => text()();
  // The deck.
  TextColumn get collectionId => text()();
  // Where the version shown comes from: the item an edit rewrites.
  TextColumn get sourceItemHmac => text()();
  TextColumn get sourceKind => text()();
  TextColumn get h => text()();
  BoolColumn get deleted => boolean().withDefault(const Constant(false))();
  TextColumn get front => text().withDefault(const Constant(''))();
  TextColumn get back => text().withDefault(const Constant(''))();
  TextColumn get tagsJson => text().withDefault(const Constant('[]'))();
  BoolColumn get hasConflict => boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {accountId, cardId};
}

/// Every review and undo event seen here (ENCRYPTED-OBJECTS.md §7, #1380),
/// own and remote, deduped by `(deviceId, seq)` through the key. A rating
/// is one insert with [segmentItemId] null: pending, not in a segment yet.
/// Written by `ReviewRepositoryImpl` (own) and `ReviewLogProjector` (from
/// the segments). Added in schema v89.
@DataClassName('ReviewLogRow')
class ReviewLog extends Table {
  @override
  String get tableName => 'review_log';

  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  TextColumn get deviceId => text()();
  IntColumn get seq => integer()();
  // Null for an undo.
  TextColumn get cardId => text().nullable()();
  // `review` or `undo`.
  TextColumn get op => text()();
  // The encoded HLC of the event.
  TextColumn get h => text()();
  // Review: wall clock (ms since the epoch), rating 1–4 and duration.
  IntColumn get t => integer().nullable()();
  IntColumn get rating => integer().nullable()();
  IntColumn get durationMs => integer().nullable()();
  // Undo: the event it cancels.
  TextColumn get refDeviceId => text().nullable()();
  IntColumn get refSeq => integer().nullable()();
  // The itemId of the segment it is in; null = own and not uploaded yet.
  TextColumn get segmentItemId => text().nullable()();

  @override
  Set<Column> get primaryKey => {accountId, deviceId, seq};
}

/// The schedule of each reviewed card (#1380): derived by replaying its
/// [ReviewLog] events, never synced. A card without a counted review has no
/// row. Added in schema v89.
@DataClassName('CardScheduleRow')
class CardSchedules extends Table {
  @override
  String get tableName => 'card_schedule';

  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  TextColumn get cardId => text()();
  // `CardState.name`.
  TextColumn get state => text()();
  IntColumn get step => integer().nullable()();
  RealColumn get stability => real().nullable()();
  RealColumn get difficulty => real().nullable()();
  IntColumn get dueMs => integer()();
  IntColumn get lastReviewMs => integer().nullable()();
  IntColumn get reps => integer()();
  IntColumn get lapses => integer()();
  // The effective params it was computed with (`paramsKeyOf`).
  TextColumn get paramsKey => text()();

  @override
  Set<Column> get primaryKey => {accountId, cardId};
}

/// Senders for whom remote images are loaded automatically.
/// Per-device/per-user — not tied to any email account.
@DataClassName('ImageTrustedSenderRow')
class ImageTrustedSenders extends Table {
  TextColumn get senderEmail => text()();
  DateTimeColumn get addedAt => dateTime()();

  @override
  Set<Column> get primaryKey => {senderEmail};
}

/// Per-email notes stored server-side (IMAP Notes folder / JMAP Notes mailbox).
/// Keyed by the RFC 2822 Message-ID header so notes survive folder moves.
// Added in schema v39.
@DataClassName('EmailNoteRow')
class EmailNotes extends Table {
  // UUID matching the X-SharedInbox-Note-Id custom header on the server.
  TextColumn get id => text()();
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  // X-SharedInbox-Note-For value — stable across IMAP folder moves.
  TextColumn get messageId => text()();
  TextColumn get noteText => text()();
  // IMAP UID (as string) or JMAP email ID of the note message on the server.
  TextColumn get serverId => text()();
  DateTimeColumn get createdAt => dateTime()();
  // Offline-first (v67): added locally, not yet on the server. The note
  // repository pushes it; sync never prunes such a row.
  BoolColumn get pendingUpload =>
      boolean().withDefault(const Constant(false))();
  // Offline-first (v67): deleted locally, server copy not removed yet. Hidden
  // from the UI and search; the row is dropped once the server copy is gone.
  BoolColumn get pendingDelete =>
      boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {id};
}

/// Records the first time the user ran each app version (identified by GIT_HASH).
/// Added in schema v40.
@DataClassName('InstalledVersionRow')
class InstalledVersions extends Table {
  TextColumn get gitHash => text()();
  DateTimeColumn get installedAt => dateTime()();

  @override
  Set<Column> get primaryKey => {gitHash};
}

/// Bug reports filed from this install that produced a GitHub issue.
/// Only the encrypted-mail submission path yields an [issueUrl]; confidential
/// reports (UUID only, no URL) are intentionally not recorded here.
/// Added in schema v58.
@DataClassName('BugReportRow')
class BugReports extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get issueUrl => text()();
  IntColumn get issueNumber => integer().nullable()();
  TextColumn get reportId => text().nullable()(); // server UUID
  DateTimeColumn get createdAt => dateTime()();
}

/// General-purpose application event log.
/// Distinct from [SyncLogs], which is a per-cycle sync audit trail.
/// Rows are tagged with optional context (screen / account / folder / mail /
/// syncLog) and a level (debug | info | warn | error). [dataJson] holds a JSON
/// object with any extra structured fields.
// Added in schema v45.
@DataClassName('AppLogRow')
class AppLogs extends Table {
  IntColumn get id => integer().autoIncrement()();
  DateTimeColumn get createdAt => dateTime()();
  // 'debug' | 'info' | 'warn' | 'error'
  TextColumn get level => text()();
  // Short event key, e.g. 'sync.cycle.complete', 'ui.screen.enter'.
  TextColumn get event => text()();
  // Human-readable one-liner.
  TextColumn get message => text()();
  // JSON object: extra structured fields, including serialised error+stack.
  TextColumn get dataJson => text().nullable()();
  // Optional context (any combination may be null).
  TextColumn get screen => text().nullable()();
  TextColumn get accountId => text()
      .nullable()
      .references(Accounts, #id, onDelete: KeyAction.setNull)();
  TextColumn get mailboxPath => text().nullable()();
  TextColumn get emailId =>
      text().nullable().references(Emails, #id, onDelete: KeyAction.setNull)();
  IntColumn get syncLogId => integer()
      .nullable()
      .references(SyncLogs, #id, onDelete: KeyAction.setNull)();
}

/// Offline send queue. One row per message that the user has hit "Send" on
/// while the network was unreachable (or whose send is otherwise pending).
/// Drained by [EmailRepository.flushOutbox] on every sync cycle.
///
/// The MIME bytes are pre-built at enqueue time so the queued message survives
/// changes to the [Drafts] / [Accounts] rows. JMAP attachment blobs cannot be
/// pre-uploaded (they expire and are session-scoped) so for JMAP we store
/// local file paths in [attachmentsJson] and re-upload at flush time.
// Added in schema v46.
@DataClassName('OutboxRow')
class Outbox extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get accountId =>
      text().references(Accounts, #id, onDelete: KeyAction.cascade)();
  // Original Drafts.id this message came from; nullable so an outbox row
  // outlives the draft.
  IntColumn get draftId => integer().nullable()();
  // RFC 822 bytes, base64-encoded. Used as the SMTP payload for IMAP accounts
  // and (after rebuild) as a fallback for the IMAP APPEND of the Sent copy.
  TextColumn get mimeBase64 => text()();
  // JSON envelope: {from, to, cc, subject, body} — used both for re-building
  // the JMAP Email/set payload at flush time and for the Outbox list UI.
  TextColumn get envelopeJson => text()();
  // JSON list of local file-system paths of attachments (re-uploaded as JMAP
  // blobs at flush time). Empty list = no attachments.
  TextColumn get attachmentsJson => text().withDefault(const Constant('[]'))();
  DateTimeColumn get createdAt => dateTime()();
  IntColumn get attempts => integer().withDefault(const Constant(0))();
  TextColumn get lastError => text().nullable()();
  // When the row becomes eligible for the next attempt. Null = retry now.
  DateTimeColumn get nextAttemptAt => dateTime().nullable()();
  // 'pending' (default, retried with backoff) | 'failed' (permanent error,
  // user must Retry or Discard manually).
  TextColumn get status => text().withDefault(const Constant('pending'))();
}

/// App-wide user preferences, stored as a singleton row (id always 1).
@DataClassName('UserPreferencesRow')
class UserPreferences extends Table {
  IntColumn get id => integer()();
  // 'bottom' (default) | 'top'
  TextColumn get menuPosition => text().withDefault(const Constant('bottom'))();
  // Added in schema v35: 'bottom' (default) | 'top'.
  // Unused since #1093 (the preference was removed); the column is kept to
  // avoid a migration. Nothing in the app reads or writes it (only the v35
  // migration still adds it).
  TextColumn get mailViewButtonPosition =>
      text().withDefault(const Constant('bottom'))();
  // Added in schema v36: 'nextMessage' (default) | 'showMailbox'
  TextColumn get afterMailViewAction =>
      text().withDefault(const Constant('nextMessage'))();
  // Added in schema v38: 'disabled' | 'wifiOnly' (default) | 'always'
  TextColumn get prefetchMode =>
      text().withDefault(const Constant('wifiOnly'))();
  // Added in schema v38: max cache size for offline email bodies, in megabytes.
  IntColumn get bodyCacheLimitMb =>
      integer().withDefault(const Constant(100))();
  // Added in schema v83: the "Personal data (beta)" switch (#1366). Unused
  // since the switch was removed; kept so no migration drops a column.
  BoolColumn get personalDataBeta =>
      boolean().withDefault(const Constant(false))();
  // Added in schema v87: the account new todos and entries go to (#1357);
  // null = the open account, else the first unlocked one.
  TextColumn get defaultItemsAccountId => text().nullable()();

  @override
  Set<Column> get primaryKey => {id};
}

// ── Database ──────────────────────────────────────────────────────────────────

@DriftDatabase(
  tables: [
    Accounts,
    Mailboxes,
    Emails,
    EmailBodies,
    Threads,
    Drafts,
    SyncStates,
    PendingChanges,
    ReadSequence,
    SyncLogs,
    SyncLogMailboxes,
    SyncHealth,
    UndoActions,
    SearchHistoryEntries,
    LocalSieveScripts,
    LocalSieveApplied,
    ShareKeys,
    UserPreferences,
    ImageTrustedSenders,
    EmailNotes,
    InstalledVersions,
    BugReports,
    DraftTombstones,
    AppLogs,
    Outbox,
    AttachmentFiles,
    NotificationRules,
    NotifiedEmails,
    AppDataFolders,
    MailObjects,
    MailObjectUids,
    MailObjectClocks,
    MailObjectDevices,
    MailObjectLogEvents,
    MailObjectBlobs,
    MailObjectDeviceStates,
    Entries,
    EntryLinks,
    Decks,
    CardSources,
    Cards,
    ReviewLog,
    CardSchedules,
  ],
)
class AppDatabase extends _$AppDatabase {
  AppDatabase([QueryExecutor? executor])
      : this._(BusyRetryInterceptor(), executor ?? _openConnection());

  AppDatabase._(this._busy, QueryExecutor executor)
      : super(executor.interceptWith(_busy)) {
    _busy.report = _reportBusy;
  }

  final BusyRetryInterceptor _busy;

  /// How long a write keeps trying while the other isolate holds the write
  /// lock (busy_retry.dart). Tests shorten it.
  BusyRetryPolicy get busyRetryPolicy => _busy.policy;
  set busyRetryPolicy(BusyRetryPolicy value) => _busy.policy = value;

  /// Marks the zone of a transaction body: a [transaction] called in it is
  /// nested (a savepoint) and already holds the write lock.
  static final _inTransaction = Object();

  /// The first statement of every write transaction. Drift starts one with
  /// a deferred `BEGIN`, which takes the write lock only at the first write;
  /// when the body read first, SQLite then fails it with SQLITE_BUSY at
  /// once, without busy_timeout, if the other isolate writes (or wrote since
  /// the read: SQLITE_BUSY_SNAPSHOT), after the body's work and its side
  /// effects. A write that matches nothing still takes the lock; as the
  /// first statement, a busy failure of it leaves nothing to undo, so the
  /// whole transaction can be retried.
  static const _takeWriteLock = 'DELETE FROM sync_states WHERE 0';

  /// A lock wait at least this long is logged even when it needed no retry.
  static const _slowLockWait = Duration(seconds: 2);

  /// Every write transaction takes SQLite's write lock first
  /// ([_takeWriteLock]) and, when the lock stays busy, is tried again as a
  /// whole with backoff ([retryOnBusy]): SQLITE_BUSY can only come before
  /// [action] ran, so [action] runs once. A busy error after the lock was
  /// taken is not retried. It gives up with `DatabaseBusyException` after
  /// [busyRetryPolicy]'s budget (SYNC.md "Two writers: SQLITE_BUSY").
  @override
  Future<T> transaction<T>(
    Future<T> Function() action, {
    bool requireNew = false,
  }) {
    if (Zone.current[_inTransaction] == true) {
      return super.transaction(action, requireNew: requireNew);
    }
    var locked = false;
    var attempts = 0;
    return retryOnBusy(
      () {
        locked = false;
        attempts++;
        return runZoned(
          () => super.transaction(
            () async {
              final watch = Stopwatch()..start();
              await customStatement(_takeWriteLock);
              locked = true;
              // A retried one is reported by retryOnBusy.
              if (attempts == 1 && watch.elapsed >= _slowLockWait) {
                _reportBusy(
                  BusyOutcome(
                    what: 'transaction',
                    attempts: 1,
                    waited: watch.elapsed,
                    failed: false,
                  ),
                );
              }
              return action();
            },
            requireNew: requireNew,
          ),
          zoneValues: {_inTransaction: true},
        );
      },
      what: 'transaction',
      retryable: (_) => !locked,
      policy: busyRetryPolicy,
      report: _reportBusy,
    );
  }

  /// A batch outside a transaction runs in one ([transaction]), so it takes
  /// the write lock first and is retried as a whole.
  @override
  Future<void> batch(FutureOr<void> Function(Batch batch) runInBatch) {
    if (Zone.current[_inTransaction] == true) return super.batch(runInBatch);
    return transaction(() => super.batch(runInBatch));
  }

  /// App Log warn `db.busy_retried` for a write that waited for the other
  /// isolate's write lock (retried, or one long wait), error
  /// `db.busy_failed` for one that gave up. Written straight to `app_logs`
  /// (the App Logger sits on top of this database), best effort.
  void _reportBusy(BusyOutcome o) {
    final ms = o.waited.inMilliseconds;
    final message = o.failed
        ? 'A database ${o.what} gave up after waiting $ms ms '
            '(${o.attempts} attempts) for the write lock, held by another '
            'connection (background sync)'
        : 'A database ${o.what} waited $ms ms (${o.attempts} attempts) for '
            'the write lock, held by another connection (background sync)';
    log('db: $message${o.error == null ? '' : ': ${o.error}'}');
    // In the root zone: called from a transaction's body (a long lock
    // wait), the insert would join that transaction and be lost on its
    // rollback; from here it waits for it and lands on its own.
    Zone.root.run(() => unawaited(_writeBusyLog(o, message)));
  }

  Future<void> _writeBusyLog(BusyOutcome o, String message) async {
    try {
      await into(appLogs).insert(
        AppLogsCompanion.insert(
          createdAt: DateTime.now(),
          level: o.failed ? 'error' : 'warn',
          event: o.failed ? 'db.busy_failed' : 'db.busy_retried',
          message: message,
          dataJson: Value(
            jsonEncode({
              'what': o.what,
              'attempts': o.attempts,
              'waitedMs': o.waited.inMilliseconds,
              if (o.error != null) 'error': o.error.toString(),
            }),
          ),
        ),
      );
    } catch (_) {
      // Best effort: the lock may still be busy.
    }
  }

  @override
  int get schemaVersion => dbSchemaVersion;

  Future<void> _createEmailFts() async {
    await customStatement('''
      CREATE VIRTUAL TABLE IF NOT EXISTS email_fts USING fts5(
        subject, preview, from_json,
        content='emails',
        content_rowid='rowid'
      )
    ''');
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS email_fts_ai
      AFTER INSERT ON emails BEGIN
        INSERT INTO email_fts(rowid, subject, preview, from_json)
        VALUES (new.rowid, new.subject, new.preview, new.from_json);
      END
    ''');
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS email_fts_au
      AFTER UPDATE OF subject, preview, from_json ON emails BEGIN
        INSERT INTO email_fts(email_fts, rowid, subject, preview, from_json)
        VALUES ('delete', old.rowid, old.subject, old.preview, old.from_json);
        INSERT INTO email_fts(rowid, subject, preview, from_json)
        VALUES (new.rowid, new.subject, new.preview, new.from_json);
      END
    ''');
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS email_fts_ad
      AFTER DELETE ON emails BEGIN
        INSERT INTO email_fts(email_fts, rowid, subject, preview, from_json)
        VALUES ('delete', old.rowid, old.subject, old.preview, old.from_json);
      END
    ''');
  }

  /// FTS5 shadow index over [EmailNotes.noteText]. Contentless mirror keyed
  /// on the email_notes rowid; join back via
  /// `email_notes_fts.rowid = email_notes.rowid`.
  Future<void> _createEmailNotesFts() async {
    await customStatement('''
      CREATE VIRTUAL TABLE IF NOT EXISTS email_notes_fts USING fts5(
        note_text,
        content='email_notes',
        content_rowid='rowid'
      )
    ''');
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS email_notes_fts_ai
      AFTER INSERT ON email_notes BEGIN
        INSERT INTO email_notes_fts(rowid, note_text)
        VALUES (new.rowid, new.note_text);
      END
    ''');
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS email_notes_fts_au
      AFTER UPDATE OF note_text ON email_notes BEGIN
        INSERT INTO email_notes_fts(email_notes_fts, rowid, note_text)
        VALUES ('delete', old.rowid, old.note_text);
        INSERT INTO email_notes_fts(rowid, note_text)
        VALUES (new.rowid, new.note_text);
      END
    ''');
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS email_notes_fts_ad
      AFTER DELETE ON email_notes BEGIN
        INSERT INTO email_notes_fts(email_notes_fts, rowid, note_text)
        VALUES ('delete', old.rowid, old.note_text);
      END
    ''');
  }

  /// FTS5 shadow index over [EmailBodies.textBody]. Contentless mirror keyed
  /// on the email_bodies rowid; join back via
  /// `email_body_fts.rowid = email_bodies.rowid`, then to `emails` on
  /// `email_bodies.email_id = emails.id`. Lets search cover the full body,
  /// not just the [Emails.preview] snippet.
  Future<void> _createEmailBodyFts() async {
    await customStatement('''
      CREATE VIRTUAL TABLE IF NOT EXISTS email_body_fts USING fts5(
        text_body,
        content='email_bodies',
        content_rowid='rowid'
      )
    ''');
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS email_body_fts_ai
      AFTER INSERT ON email_bodies BEGIN
        INSERT INTO email_body_fts(rowid, text_body)
        VALUES (new.rowid, new.text_body);
      END
    ''');
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS email_body_fts_au
      AFTER UPDATE OF text_body ON email_bodies BEGIN
        INSERT INTO email_body_fts(email_body_fts, rowid, text_body)
        VALUES ('delete', old.rowid, old.text_body);
        INSERT INTO email_body_fts(rowid, text_body)
        VALUES (new.rowid, new.text_body);
      END
    ''');
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS email_body_fts_ad
      AFTER DELETE ON email_bodies BEGIN
        INSERT INTO email_body_fts(email_body_fts, rowid, text_body)
        VALUES ('delete', old.rowid, old.text_body);
      END
    ''');
  }

  Future<void> _createAppLogsIndexes() async {
    await customStatement(
      'CREATE INDEX IF NOT EXISTS app_logs_created_at '
      'ON app_logs (created_at DESC);',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS app_logs_account_created_at '
      'ON app_logs (account_id, created_at DESC);',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS app_logs_level '
      'ON app_logs (level);',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS app_logs_sync_log_id '
      'ON app_logs (sync_log_id);',
    );
    // With foreign keys on, deleting an email sets app_logs.email_id to
    // null, which without this index scans the whole log for every email.
    await customStatement(
      'CREATE INDEX IF NOT EXISTS app_logs_email_id '
      'ON app_logs (email_id);',
    );
  }

  /// Indexes for foreign keys whose parent rows are deleted in bulk. With
  /// foreign keys on, each deleted parent looks up its children; without
  /// an index that is a full scan per parent (removing an account deletes
  /// all its sync logs). Other bulk-deleted parents are covered by primary
  /// keys (email_bodies, attachment_files) and the app_logs indexes.
  Future<void> _createForeignKeyIndexes() async {
    await customStatement(
      'CREATE INDEX IF NOT EXISTS sync_log_mailboxes_sync_log_id '
      'ON sync_log_mailboxes (sync_log_id);',
    );
  }

  /// Indexes that hand the mail list and the thread list their rows already
  /// in display order, so a `LIMIT 50` page reads 50 index entries instead
  /// of sorting the whole folder. They cover the full `ORDER BY`, tiebreakers
  /// included: mail from the same second sorts by UID, newest arrival first
  /// (see `EmailRepositoryImpl.observeEmails` / `observeThreads`). They
  /// replace `emails_received_at` and `threads_latest_date`, which only the
  /// v18/v25 upgrades created — fresh installs had no list index at all.
  Future<void> _createListOrderIndexes() async {
    await customStatement('DROP INDEX IF EXISTS emails_received_at;');
    await customStatement(
      'CREATE INDEX IF NOT EXISTS emails_list_order ON emails '
      '(account_id, mailbox_path, received_at DESC, uid DESC, id DESC);',
    );
    await customStatement('DROP INDEX IF EXISTS threads_latest_date;');
    await customStatement(
      'CREATE INDEX IF NOT EXISTS threads_list_order ON threads '
      '(account_id, mailbox_path, is_flagged DESC, latest_date DESC, '
      'latest_uid DESC, id DESC);',
    );
  }

  /// One row per server message: sync looks rows up by these. The UID
  /// comes before UIDVALIDITY so a lookup by (folder, UID) is a point
  /// lookup whether or not the UIDVALIDITY is known; uniqueness is the
  /// same in any column order. A null UIDVALIDITY never collides (SQLite
  /// treats NULLs as distinct).
  /// Schema v72: the fold, the gate and the drop rules look up a row's
  /// changes by state (SYNC-REDESIGN.md §4).
  Future<void> _createPendingChangesResourceIndex() => customStatement(
        'CREATE INDEX IF NOT EXISTS pending_changes_resource_state '
        'ON pending_changes (resource_id, state);',
      );

  /// Schema v73, the `location` overlay: an index for the folder-scoped
  /// sync scans, which read `srv_mailbox_path` (the IMAP location index is
  /// partial, and JMAP rows have no UID), and a trigger that records the
  /// shown folder as the server's for a row inserted without one (a new row
  /// has no pending move), so `srv_mailbox_path` is never NULL.
  Future<void> _createLocationOverlaySchema() async {
    await customStatement(
      'CREATE INDEX IF NOT EXISTS emails_srv_mailbox ON emails '
      '(account_id, srv_mailbox_path);',
    );
    // The clean-up rule looks for gone rows at every flush.
    await customStatement(
      'CREATE INDEX IF NOT EXISTS emails_srv_gone ON emails (account_id) '
      'WHERE srv_gone = 1;',
    );
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS emails_srv_mailbox_path_default
      AFTER INSERT ON emails WHEN new.srv_mailbox_path IS NULL BEGIN
        UPDATE emails SET srv_mailbox_path = new.mailbox_path
        WHERE rowid = new.rowid;
      END
    ''');
  }

  Future<void> _createSrvLocationIndexes() async {
    await customStatement(
      'CREATE UNIQUE INDEX IF NOT EXISTS emails_srv_imap_location ON emails '
      '(account_id, srv_mailbox_path, srv_uid, srv_uid_validity) '
      'WHERE srv_uid IS NOT NULL;',
    );
    await customStatement(
      'CREATE UNIQUE INDEX IF NOT EXISTS emails_srv_jmap_id ON emails '
      '(account_id, srv_jmap_id) WHERE srv_jmap_id IS NOT NULL;',
    );
  }

  /// Fills the v70 server-location columns of existing rows. The row id
  /// names the server location (`account:path:uid`, `account:jmapId`), but
  /// on IMAP it is stale after a folder rename (only `mailbox_path`
  /// follows), so the path comes from `mailbox_path` — except while a
  /// move, snooze or unsnooze is queued: `mailbox_path` then already shows
  /// the destination, and the server still has the mail where the id says.
  /// Before the unique indexes are created, a location held by more than
  /// one row is kept by one of them (the one whose id names it), so the
  /// upgrade cannot fail.
  Future<void> _backfillSrvLocation() async {
    // IMAP. `':' || uid` is the id's tail; the path in between must be
    // non-empty.
    const idShaped = '''
      substr(id, 1, length(account_id) + 1) = account_id || ':'
      AND substr(id, -length(':' || uid)) = ':' || uid
      AND length(id) > length(account_id) + 1 + length(':' || uid)''';
    const idPath = '''
      substr(id, length(account_id) + 2,
        length(id) - length(account_id) - 1 - length(':' || uid))''';
    final hasQueue = await _tableExists(this, 'pending_changes');
    final moveQueued = hasQueue
        ? '''EXISTS (SELECT 1 FROM pending_changes p
              WHERE p.resource_id = emails.id
                AND p.state IN ('pending', 'inflight', 'stuck')
                AND p.change_type IN ('move', 'snooze', 'unsnooze'))'''
        : '0';
    await customStatement('''
      UPDATE emails SET
        srv_uid = uid,
        srv_mailbox_path = CASE WHEN $moveQueued AND $idShaped
          THEN $idPath ELSE mailbox_path END,
        srv_uid_validity = NULL,
        srv_jmap_id = NULL
      WHERE is_local = 0
        AND account_id IN (SELECT id FROM accounts WHERE account_type = 'imap')
    ''');
    // UIDVALIDITY from each folder's sync checkpoint (JSON), when known.
    if (await _tableExists(this, 'sync_states')) {
      final validities = await _checkpointUidValidities();
      if (validities.isNotEmpty) {
        // One pass over emails instead of one per folder.
        await customStatement(
          'CREATE TEMP TABLE srv_uid_validity_v70 (account_id TEXT NOT NULL, '
          'path TEXT NOT NULL, validity INTEGER NOT NULL, '
          'PRIMARY KEY (account_id, path))',
        );
        for (final (account, path, validity) in validities) {
          await customStatement(
            'INSERT OR REPLACE INTO srv_uid_validity_v70 VALUES (?1, ?2, ?3)',
            [account, path, validity],
          );
        }
        await customStatement('''
          UPDATE emails SET srv_uid_validity = (
            SELECT v.validity FROM srv_uid_validity_v70 v
            WHERE v.account_id = emails.account_id
              AND v.path = emails.srv_mailbox_path)
          WHERE srv_uid IS NOT NULL
        ''');
        await customStatement('DROP TABLE srv_uid_validity_v70');
      }
    }
    // JMAP: the id is `account:jmapId`.
    await customStatement('''
      UPDATE emails SET
        srv_jmap_id = substr(id, length(account_id) + 2),
        srv_mailbox_path = NULL, srv_uid = NULL, srv_uid_validity = NULL
      WHERE is_local = 0
        AND account_id IN (SELECT id FROM accounts WHERE account_type = 'jmap')
        AND substr(id, 1, length(account_id) + 1) = account_id || ':'
        AND length(id) > length(account_id) + 1
    ''');
    // A location held by several rows: keep it on one, preferably the row
    // whose id names it. NULL UIDVALIDITYs never collide.
    final imapDuplicates = await customSelect('''
      SELECT account_id, srv_mailbox_path, srv_uid, srv_uid_validity
      FROM emails
      WHERE srv_uid IS NOT NULL AND srv_uid_validity IS NOT NULL
      GROUP BY account_id, srv_mailbox_path, srv_uid, srv_uid_validity
      HAVING COUNT(*) > 1
    ''').get();
    for (final d in imapDuplicates) {
      await customStatement(
        '''
        UPDATE emails SET srv_mailbox_path = NULL, srv_uid = NULL,
          srv_uid_validity = NULL
        WHERE account_id = ?1 AND srv_mailbox_path = ?2 AND srv_uid = ?3
          AND srv_uid_validity = ?4
          AND rowid <> (
            SELECT rowid FROM emails
            WHERE account_id = ?1 AND srv_mailbox_path = ?2 AND srv_uid = ?3
              AND srv_uid_validity = ?4
            ORDER BY id = account_id || ':' || srv_mailbox_path || ':' || srv_uid
              DESC, rowid
            LIMIT 1)
        ''',
        [
          d.read<String>('account_id'),
          d.read<String>('srv_mailbox_path'),
          d.read<int>('srv_uid'),
          d.read<int>('srv_uid_validity'),
        ],
      );
    }
    final jmapDuplicates = await customSelect('''
      SELECT account_id, srv_jmap_id FROM emails
      WHERE srv_jmap_id IS NOT NULL
      GROUP BY account_id, srv_jmap_id
      HAVING COUNT(*) > 1
    ''').get();
    for (final d in jmapDuplicates) {
      await customStatement(
        '''
        UPDATE emails SET srv_jmap_id = NULL
        WHERE account_id = ?1 AND srv_jmap_id = ?2
          AND rowid <> (
            SELECT rowid FROM emails
            WHERE account_id = ?1 AND srv_jmap_id = ?2
            ORDER BY id = account_id || ':' || srv_jmap_id DESC, rowid
            LIMIT 1)
        ''',
        [d.read<String>('account_id'), d.read<String>('srv_jmap_id')],
      );
    }
  }

  @override
  MigrationStrategy get migration => MigrationStrategy(
        onCreate: (m) async {
          await m.createAll();
          await _createEmailFts();
          await _createEmailNotesFts();
          await _createEmailBodyFts();
          await _createAppLogsIndexes();
          await _createForeignKeyIndexes();
          await _createListOrderIndexes();
          await _createSrvLocationIndexes();
          await _createPendingChangesResourceIndex();
          await _createLocationOverlaySchema();
          await _createThreadIndex();
          await _createMailObjectsIndex();
          await _createMailObjectLogIndexes();
          await _createEntriesIndex();
          await _createEntryLinksIndex();
          await _createCardIndexes();
          await _createReviewIndexes();
        },
        onUpgrade: _upgradeAtomically,
        // Drift runs this after onCreate/onUpgrade, so the upgrade steps
        // (some rebuild or re-key tables) run with SQLite's default of
        // foreign keys off and cannot cascade. The pragma is a no-op inside
        // a transaction, so it must run here, outside one, on every open:
        // it is per connection, and the WorkManager isolate opens its own.
        beforeOpen: (_) => customStatement('PRAGMA foreign_keys = ON'),
      );

  static const _missingAccount = 'account_id NOT IN (SELECT id FROM accounts)';

  // Email ids start with "<accountId>:" (account ids never contain ':').
  // Matching by prefix also catches bodies a resync left without their
  // email row.
  static const _emailOfMissingAccount =
      "substr(email_id, 1, instr(email_id, ':') - 1) "
      'NOT IN (SELECT id FROM accounts)';

  /// Deletes the rows that the `onDelete: cascade` (and `setNull`)
  /// references of the schema would remove for accounts that no longer
  /// exist, and returns the ids of those accounts. Builds before schema v62
  /// switched foreign keys on only after a resync, so deleting an account
  /// usually left all its mail, mailboxes and threads behind; with foreign
  /// keys on, the cascades already did most of this. Drafts are kept for
  /// their text but detached: their server ids belong to the gone account's
  /// server.
  /// Run it inside a transaction.
  Future<Set<String>> deleteRowsOfMissingAccounts() async {
    final gone = <String>{
      for (final row in await customSelect(
        'SELECT DISTINCT account_id FROM mailboxes WHERE $_missingAccount '
        'UNION SELECT DISTINCT account_id FROM emails WHERE $_missingAccount',
      ).get())
        row.read<String>('account_id'),
    };
    Future<void> run(
      String sql,
      Set<TableInfo> tables, {
      UpdateKind kind = UpdateKind.delete,
    }) =>
        customUpdate(sql, updates: tables, updateKind: kind);

    await run(
      'DELETE FROM email_bodies WHERE $_emailOfMissingAccount',
      {emailBodies},
    );
    await run(
      'DELETE FROM attachment_files WHERE $_emailOfMissingAccount',
      {attachmentFiles},
    );
    await run(
      'DELETE FROM sync_log_mailboxes WHERE sync_log_id IN '
      '(SELECT id FROM sync_logs WHERE $_missingAccount)',
      {syncLogMailboxes},
    );
    await run(
      'UPDATE app_logs SET email_id = NULL '
      'WHERE email_id IS NOT NULL AND $_emailOfMissingAccount',
      {appLogs},
      kind: UpdateKind.update,
    );
    await run(
      'UPDATE app_logs SET sync_log_id = NULL WHERE sync_log_id IN '
      '(SELECT id FROM sync_logs WHERE $_missingAccount)',
      {appLogs},
      kind: UpdateKind.update,
    );
    await run(
      'UPDATE app_logs SET account_id = NULL '
      'WHERE account_id IS NOT NULL AND $_missingAccount',
      {appLogs},
      kind: UpdateKind.update,
    );
    await run(
      // reply_to_email_id goes too: the email it answers is deleted, and a
      // draft that still names one is hidden from the new-message chooser,
      // so a reply draft would be kept but unreachable (#1237).
      'UPDATE drafts SET account_id = NULL, imap_server_id = NULL, '
      'jmap_server_id = NULL, reply_to_email_id = NULL, dirty = 1 '
      'WHERE account_id IS NOT NULL AND $_missingAccount',
      {drafts},
      kind: UpdateKind.update,
    );
    for (final table in <TableInfo>[
      emails,
      threads,
      mailboxes,
      pendingChanges,
      syncStates,
      syncLogs,
      syncHealth,
      draftTombstones,
      localSieveScripts,
      localSieveApplied,
      undoActions,
      notificationRules,
      notifiedEmails,
      emailNotes,
      outbox,
    ]) {
      await run(
        'DELETE FROM ${table.actualTableName} WHERE $_missingAccount',
        {table},
      );
    }
    return gone;
  }

  /// Removes every row that breaks a declared foreign key, as reported by
  /// `PRAGMA foreign_key_check`: a reference with `onDelete: setNull` is set
  /// to null, any other row is deleted. Repeats until the check is clean,
  /// because a deleted row (an email of a gone account) can leave rows that
  /// pointed at it (its body) behind. Returns the number of rows changed.
  ///
  /// Builds before schema v62 never switched foreign keys on outside a
  /// resync, so their databases can hold such rows; with foreign keys on,
  /// rewriting one of them would fail. Only looks at tables that exist, so
  /// it is safe on any schema. Run it with foreign keys off (the upgrade
  /// transaction): otherwise deleting a row would cascade.
  Future<int> deleteForeignKeyOrphans() async {
    var changed = 0;
    while (true) {
      final violations = await customSelect('PRAGMA foreign_key_check').get();
      final rowIds = <(String, int), List<int>>{};
      for (final v in violations) {
        final rowId = v.data['rowid'];
        if (rowId is! int) continue; // WITHOUT ROWID tables: none here.
        final key = (v.read<String>('table'), v.read<int>('fkid'));
        (rowIds[key] ??= []).add(rowId);
      }
      if (rowIds.isEmpty) return changed;
      var changedThisRound = 0;
      for (final MapEntry(key: (table, fkId), value: ids) in rowIds.entries) {
        final fk = await customSelect(
          'SELECT "from", on_delete FROM pragma_foreign_key_list(?) '
          'WHERE id = ?',
          variables: [Variable.withString(table), Variable.withInt(fkId)],
        ).getSingle();
        final column = fk.read<String>('from');
        final setNull = fk.read<String>('on_delete') == 'SET NULL';
        for (var i = 0; i < ids.length; i += 500) {
          final chunk = ids.sublist(i, min(i + 500, ids.length)).join(',');
          final where = 'WHERE rowid IN ($chunk)';
          changedThisRound += await customUpdate(
            setNull
                ? 'UPDATE "$table" SET "$column" = NULL $where'
                : 'DELETE FROM "$table" $where',
            updateKind: setNull ? UpdateKind.update : UpdateKind.delete,
          );
        }
      }
      changed += changedThisRound;
      if (changedThisRound == 0) {
        // Cannot happen with this schema; never spin. Writes touching the
        // rows left would still fail, but the app opens.
        log('foreign keys: ${violations.length} violations left unresolved');
        return changed;
      }
    }
  }

  /// Runs every upgrade step and the user_version bump as one write
  /// transaction. Drift runs migrations without one, so an upgrade that was
  /// killed or failed half-way left its schema changes behind with the old
  /// user_version, and the next start replayed the steps ("duplicate column
  /// name: has_attachment"). BEGIN IMMEDIATE also makes a WorkManager isolate
  /// that opens the database at the same time wait for this upgrade; it then
  /// sees the new version and skips the steps.
  ///
  /// Drift runs migrations on its opening executor, past the busy
  /// interceptor, so `BEGIN IMMEDIATE` is retried here: on the first open
  /// after an update it failed after about 50 ms while the other isolate
  /// wrote (#1317).
  Future<void> _upgradeAtomically(Migrator m, int from, int to) async {
    await retryOnBusy(
      () => customStatement('BEGIN IMMEDIATE'),
      what: 'migration',
      policy: busyRetryPolicy,
      report: _reportBusy,
    );
    try {
      final current = (await customSelect('PRAGMA user_version').getSingle())
          .read<int>('user_version');
      if (current < to) {
        await _upgradeSteps(m, current);
        await customStatement('PRAGMA user_version = $to');
      }
      await customStatement('COMMIT');
    } catch (_) {
      try {
        await customStatement('ROLLBACK');
      } catch (_) {
        // SQLite already rolled back after the error.
      }
      rethrow;
    }
  }

  /// Like [Migrator.addColumn], but a no-op when the column already exists,
  /// so databases left half-upgraded by older builds can still upgrade.
  Future<void> _addColumnIfMissing(
    Migrator m,
    TableInfo<Table, dynamic> table,
    GeneratedColumn<Object> column,
  ) async {
    if (await _columnExists(this, table.actualTableName, column.name)) return;
    await m.addColumn(table, column);
  }

  Future<void> _upgradeSteps(Migrator m, int from) async {
    // NOTE: m.createTable(T) creates the LATEST version of table T.
    // If you later add a column C to T in version X, you must guard
    // addColumn(T, T.C) with `if (from >= creationVersionOfT && from < X)`.
    if (from < 2) {
      await _addColumnIfMissing(m, accounts, accounts.accountType);
      await _addColumnIfMissing(m, accounts, accounts.jmapUrl);
    }
    if (from < 3) {
      await _addColumnIfMissing(m, accounts, accounts.username);
    }
    if (from < 4) {
      await m.createTable(drafts);
    }
    if (from < 5) {
      await m.createTable(syncStates);
    }
    if (from < 6) {
      await m.createTable(pendingChanges);
    }
    if (from < 7) {
      await m.createTable(syncLogs);
    }
    if (from < 8) {
      await _addColumnIfMissing(m, mailboxes, mailboxes.role);
    }
    if (from < 9) {
      await _addColumnIfMissing(m, emailBodies, emailBodies.cachedAt);
    }
    if (from >= 7 && from < 10) {
      await _addColumnIfMissing(m, syncLogs, syncLogs.protocol);
      await _addColumnIfMissing(m, syncLogs, syncLogs.mailboxesSynced);
      await _addColumnIfMissing(m, syncLogs, syncLogs.pendingFlushed);
    }
    if (from >= 7 && from < 11) {
      await _addColumnIfMissing(m, syncLogs, syncLogs.emailsSkipped);
      await _addColumnIfMissing(m, syncLogs, syncLogs.bytesTransferred);
    }
    if (from < 12) {
      await m.createTable(syncLogMailboxes);
    }
    if (from < 13) {
      await _addColumnIfMissing(m, accounts, accounts.verbose);
      if (from >= 7) {
        await _addColumnIfMissing(m, syncLogs, syncLogs.protocolLog);
      }
    }
    if (from < 14) {
      await _addColumnIfMissing(m, emails, emails.threadId);
      await _addColumnIfMissing(m, emails, emails.messageId);
      await _addColumnIfMissing(m, emails, emails.inReplyTo);
      await _addColumnIfMissing(m, emails, emails.references);
    }
    if (from < 15) {
      await _addColumnIfMissing(m, accounts, accounts.manageSieveHost);
      await _addColumnIfMissing(m, accounts, accounts.manageSievePort);
      await _addColumnIfMissing(m, accounts, accounts.manageSieveSsl);
    }
    if (from < 16) {
      await _addColumnIfMissing(m, accounts, accounts.manageSieveAvailable);
    }
    if (from < 17) {
      await m.createTable(threads);
      // Populate threads from existing emails.
      final allRows = await _migrationEmailRows();
      final groups = <String, List<_MigrationEmail>>{};
      for (final row in allRows) {
        final key =
            '${row.accountId}:${row.mailboxPath}:${row.threadId ?? row.id}';
        groups.putIfAbsent(key, () => []).add(row);
      }

      for (final threadEmails in groups.values) {
        threadEmails.sort((a, b) {
          final da = a.sentAt ?? a.receivedAt;
          final db = b.sentAt ?? b.receivedAt;
          return da.compareTo(db);
        });
        final latest = threadEmails.last;

        await into(threads).insert(
          ThreadsCompanion.insert(
            id: latest.threadId ?? latest.id,
            accountId: latest.accountId,
            mailboxPath: latest.mailboxPath,
            subject: Value(latest.subject),
            latestDate: latest.sentAt ?? latest.receivedAt,
            messageCount: Value(threadEmails.length),
            hasUnread: Value(threadEmails.any((e) => !e.isSeen)),
            isFlagged: Value(threadEmails.any((e) => e.isFlagged)),
            preview: Value(latest.preview),
            latestEmailId: latest.id,
            emailIdsJson: Value(
              jsonEncode(threadEmails.map((e) => e.id).toList()),
            ),
            participantsJson: Value(
              latest.fromJson,
            ), // Good enough for migration
          ),
        );
      }
    }
    if (from < 18) {
      // Index for sorting email list by date.
      await m.createIndex(
        Index(
          'emails_received_at',
          'CREATE INDEX emails_received_at ON emails (account_id, mailbox_path, received_at DESC);',
        ),
      );
      // Index for finding emails in a thread.
      await m.createIndex(
        Index(
          'emails_thread_id',
          'CREATE INDEX emails_thread_id ON emails (account_id, mailbox_path, thread_id);',
        ),
      );
      // Index for pending changes queue.
      await m.createIndex(
        Index(
          'pending_changes_account_id',
          'CREATE INDEX pending_changes_account_id ON pending_changes (account_id);',
        ),
      );
    }
    if (from < 19) {
      await m.createTable(syncHealth);
    }
    if (from < 20) {
      await _addColumnIfMissing(m, emailBodies, emailBodies.headersJson);
    }
    if (from < 21) {
      await m.createTable(undoActions);
    }
    if (from < 22) {
      final check = await customSelect('PRAGMA table_info(emails)').get();
      final names = check.map((row) => row.read<String>('name')).toList();

      if (!names.contains('snoozed_until')) {
        await _addColumnIfMissing(m, emails, emails.snoozedUntil);
      }
      if (!names.contains('snoozed_from_mailbox_path')) {
        await _addColumnIfMissing(m, emails, emails.snoozedFromMailboxPath);
      }

      await m.createIndex(
        Index(
          'emails_snoozed_until',
          'CREATE INDEX IF NOT EXISTS emails_snoozed_until ON emails (account_id, snoozed_until) WHERE snoozed_until IS NOT NULL;',
        ),
      );
    }
    if (from < 23) {
      await _addColumnIfMissing(m, emails, emails.listUnsubscribeHeader);
    }
    if (from >= 4 && from < 24) {
      await _addColumnIfMissing(m, drafts, drafts.imapServerId);
    }
    if (from < 25) {
      // For observeMailboxes: filter by account_id, sort by path.
      await m.createIndex(
        Index(
          'mailboxes_account_id',
          'CREATE INDEX IF NOT EXISTS mailboxes_account_id ON mailboxes (account_id, path);',
        ),
      );
      // For observeThreads: filter by account_id+mailbox_path, sort by latest_date.
      await m.createIndex(
        Index(
          'threads_latest_date',
          'CREATE INDEX IF NOT EXISTS threads_latest_date ON threads (account_id, mailbox_path, latest_date DESC);',
        ),
      );
    }
    if (from < 26) {
      await _createEmailFts();
      // Backfill FTS index from existing rows.
      await customStatement('''
        INSERT INTO email_fts(rowid, subject, preview, from_json)
        SELECT rowid, subject, preview, from_json FROM emails
      ''');
    }
    if (from < 27) {
      await m.createTable(searchHistoryEntries);
    }
    if (from < 28) {
      await _addColumnIfMissing(m, emailBodies, emailBodies.mimeTreeJson);
    }
    if (from < 29) {
      await m.createTable(localSieveScripts);
    }
    if (from >= 12 && from < 30) {
      await _addColumnIfMissing(
        m,
        syncLogMailboxes,
        syncLogMailboxes.durationMs,
      );
    }
    if (from < 31) {
      await m.createTable(shareKeys);
    }
    if (from < 32) {
      await m.createTable(localSieveApplied);
    }
    if (from >= 7 && from < 33) {
      await _addColumnIfMissing(m, syncLogs, syncLogs.errorStackTrace);
      await _addColumnIfMissing(m, syncLogs, syncLogs.isPermanent);
    }
    if (from < 34) {
      await m.createTable(userPreferences);
    }
    if (from >= 34 && from < 35) {
      await _addColumnIfMissing(
        m,
        userPreferences,
        userPreferences.mailViewButtonPosition,
      );
    }
    if (from >= 34 && from < 36) {
      await _addColumnIfMissing(
        m,
        userPreferences,
        userPreferences.afterMailViewAction,
      );
    }
    if (from < 37) {
      await m.createTable(imageTrustedSenders);
    }
    if (from >= 34 && from < 38) {
      await _addColumnIfMissing(
        m,
        userPreferences,
        userPreferences.prefetchMode,
      );
      await _addColumnIfMissing(
        m,
        userPreferences,
        userPreferences.bodyCacheLimitMb,
      );
    }
    if (from < 39) {
      await m.createTable(emailNotes);
    }
    if (from < 40) {
      await m.createTable(installedVersions);
    }
    if (from < 41) {
      // Fix IMAP email IDs to include mailboxPath, preventing UID
      // collisions across mailboxes (IMAP UIDs are mailbox-scoped).
      // New format: "accountId:mailboxPath:uid" (was "accountId:uid").
      //
      // defer_foreign_keys defers the email_bodies→emails FK check
      // to COMMIT so the two tables can be updated sequentially inside
      // the migration transaction without a transient FK violation.
      await customStatement('PRAGMA defer_foreign_keys = ON');

      // 1. Remap email_bodies.email_id before emails.id changes.
      await customStatement('''
        UPDATE email_bodies
        SET email_id = (
          SELECT e.account_id || ':' || e.mailbox_path || ':' || CAST(e.uid AS TEXT)
          FROM emails e
          JOIN accounts a ON a.id = e.account_id
          WHERE e.id = email_bodies.email_id
            AND a.account_type = 'imap'
        )
        WHERE EXISTS (
          SELECT 1 FROM emails e
          JOIN accounts a ON a.id = e.account_id
          WHERE e.id = email_bodies.email_id
            AND a.account_type = 'imap'
        )
      ''');

      // 2. Update emails.thread_id where it was set to the email's own
      //    id (fallback for messages with no Message-ID header).
      await customStatement('''
        UPDATE emails
        SET thread_id = account_id || ':' || mailbox_path || ':' || CAST(uid AS TEXT)
        WHERE account_id IN (SELECT id FROM accounts WHERE account_type = 'imap')
          AND thread_id = id
      ''');

      // 3. Update the primary key on emails.
      await customStatement('''
        UPDATE emails
        SET id = account_id || ':' || mailbox_path || ':' || CAST(uid AS TEXT)
        WHERE account_id IN (
          SELECT id FROM accounts WHERE account_type = 'imap'
        )
      ''');

      // 5. Rebuild threads for IMAP accounts from the updated email rows.
      //    The threads table stores denormalised data (latest_email_id,
      //    email_ids_json) that references email IDs, so it is simpler to
      //    delete and reconstruct than to patch the JSON in SQL.
      await customStatement('''
        DELETE FROM threads
        WHERE account_id IN (SELECT id FROM accounts WHERE account_type = 'imap')
      ''');

      final imapAccounts = await (select(accounts)
            ..where((t) => t.accountType.equals('imap')))
          .get();
      for (final acct in imapAccounts) {
        final emailRows = await _migrationEmailRows(acct.id);

        final groups = <String, List<_MigrationEmail>>{};
        for (final row in emailRows) {
          final key = '${row.mailboxPath}:${row.threadId ?? row.id}';
          groups.putIfAbsent(key, () => []).add(row);
        }

        for (final threadEmails in groups.values) {
          threadEmails.sort((a, b) {
            final da = a.sentAt ?? a.receivedAt;
            final db = b.sentAt ?? b.receivedAt;
            return da.compareTo(db);
          });
          final latest = threadEmails.last;

          final seen = <String>{};
          final participants = <Map<String, dynamic>>[];
          for (final e in threadEmails) {
            final from = jsonDecode(e.fromJson) as List<dynamic>;
            for (final a in from.cast<Map<String, dynamic>>()) {
              final email = a['email'] as String;
              if (seen.add(email)) {
                participants.add({'name': a['name'], 'email': email});
              }
            }
          }

          await into(threads).insert(
            ThreadsCompanion.insert(
              id: latest.threadId ?? latest.id,
              accountId: latest.accountId,
              mailboxPath: latest.mailboxPath,
              subject: Value(latest.subject),
              latestDate: latest.sentAt ?? latest.receivedAt,
              messageCount: Value(threadEmails.length),
              hasUnread: Value(threadEmails.any((e) => !e.isSeen)),
              isFlagged: Value(threadEmails.any((e) => e.isFlagged)),
              participantsJson: Value(jsonEncode(participants)),
              preview: Value(latest.preview),
              latestEmailId: latest.id,
              emailIdsJson: Value(
                jsonEncode(threadEmails.map((e) => e.id).toList()),
              ),
            ),
          );
        }
      }
    }
    if (from < 42) {
      // Add FTS5 shadow table for email_notes so note search no longer
      // falls back to LIKE scans as the local DB grows.
      await _createEmailNotesFts();
      await customStatement('''
        INSERT INTO email_notes_fts(rowid, note_text)
        SELECT rowid, note_text FROM email_notes
      ''');
    }
    if (from >= 4 && from < 43) {
      await _addColumnIfMissing(m, drafts, drafts.jmapServerId);
      await _addColumnIfMissing(m, drafts, drafts.dirty);
    }
    if (from < 43) {
      await m.createTable(draftTombstones);
    }
    if (from >= 12 && from < 44) {
      await _addColumnIfMissing(
        m,
        syncLogMailboxes,
        syncLogMailboxes.mailboxName,
      );
    }
    if (from < 45) {
      await m.createTable(appLogs);
      await _createAppLogsIndexes();
    }
    if (from < 46) {
      await m.createTable(outbox);
    }
    if (from < 47) {
      // Some legacy test snapshots build only a partial schema, so the
      // `mailboxes` / `sync_states` tables may not exist. Guard each
      // step against that so the migration is idempotent even under
      // incomplete states.
      if (await _tableExists(this, 'mailboxes')) {
        await _addColumnIfMissing(m, mailboxes, mailboxes.displayPath);
        await _addColumnIfMissing(m, mailboxes, mailboxes.parentId);
        // Backfill display_path from path so IMAP folders (whose path
        // is already hierarchical + human-readable) render correctly.
        // JMAP rows still hold the opaque server ID here; the next
        // mailbox sync recomputes them from the parent chain.
        await customStatement('''
          UPDATE mailboxes SET display_path = path
          WHERE display_path = ''
        ''');
      }
      // Drop the JMAP `Mailbox` sync checkpoint so the next launch
      // triggers a full re-sync and picks up hierarchical displayPaths.
      if (await _tableExists(this, 'sync_states') &&
          await _tableExists(this, 'accounts')) {
        await customStatement('''
          DELETE FROM sync_states WHERE resource_type = 'Mailbox'
          AND account_id IN (SELECT id FROM accounts
          WHERE account_type = 'jmap')
        ''');
      }
    }
    if (from < 48) {
      if (await _tableExists(this, 'email_bodies')) {
        await _addColumnIfMissing(m, emailBodies, emailBodies.bodySize);
        // Backfill bodySize for existing rows from the cached text/html.
        await customStatement('''
          UPDATE email_bodies
          SET body_size =
            COALESCE(LENGTH(text_body), 0) + COALESCE(LENGTH(html_body), 0)
        ''');
      }
      await m.createTable(attachmentFiles);
    }
    if (from < 49) {
      // Normalise Message-ID / In-Reply-To / References for legacy IMAP
      // rows written before `_cleanMessageId` (#143) stripped the RFC
      // 5322 angle brackets at insert time. JMAP rows always stored
      // them bracket-less (RFC 8621 §4.1.2.3), so a compare against
      // JMAP would previously see `<foo@bar>` on the IMAP side and
      // `foo@bar` on the JMAP side and treat them as unrelated. See
      // #406.
      if (await _tableExists(this, 'emails')) {
        await customStatement(
          'UPDATE emails '
          'SET message_id = SUBSTR(message_id, 2, LENGTH(message_id) - 2) '
          "WHERE message_id LIKE '<%>'",
        );
        await customStatement(
          'UPDATE emails '
          'SET in_reply_to = SUBSTR(in_reply_to, 2, LENGTH(in_reply_to) - 2) '
          "WHERE in_reply_to LIKE '<%>'",
        );
        // References is a whitespace-separated list of ids; strip
        // per-token in Dart because SQLite has no split/join.
        final refRows = await customSelect(
          'SELECT rowid, "references" AS refs FROM emails '
          'WHERE "references" LIKE \'%<%\'',
        ).get();
        for (final r in refRows) {
          final rowid = r.read<int>('rowid');
          final refs = r.read<String>('refs');
          final cleaned = normaliseReferences(refs);
          if (cleaned == null) {
            await customStatement(
              'UPDATE emails SET "references" = NULL WHERE rowid = ?',
              [rowid],
            );
          } else {
            await customStatement(
              'UPDATE emails SET "references" = ? WHERE rowid = ?',
              [cleaned, rowid],
            );
          }
        }
      }
    }
    if (from < 50) {
      // Add FTS5 shadow table for email bodies so full-body search no
      // longer falls back to LIKE scans as the local DB grows. Some
      // legacy test snapshots omit email_bodies, so guard the create +
      // backfill against its absence.
      if (await _tableExists(this, 'email_bodies')) {
        await _createEmailBodyFts();
        await customStatement('''
          INSERT INTO email_body_fts(rowid, text_body)
          SELECT rowid, text_body FROM email_bodies
        ''');
      }
    }
    if (from < 52 && await _tableExists(this, 'emails')) {
      // Local self-sent "virtual" messages (#545). Marks rows that have
      // no server counterpart yet so sync doesn't prune them.
      await _addColumnIfMissing(m, emails, emails.isLocal);
    }
    if (from >= 19 && from < 51 && await _tableExists(this, 'sync_health')) {
      // sync_health was created at v19; add the failure-reason column so
      // a verification that throws surfaces why instead of leaving the
      // account stuck on "not verified yet". Guarded against legacy test
      // snapshots that never created the table.
      await _addColumnIfMissing(m, syncHealth, syncHealth.lastError);
    }
    if (from < 53 && await _tableExists(this, 'emails')) {
      // Server-assigned, move-stable message id (RFC 8474 EMAILID /
      // Gmail X-GM-MSGID). Populated on the next sync for servers that
      // advertise the capability; older rows stay null (#589).
      await _addColumnIfMissing(m, emails, emails.serverEmailId);
      await m.createIndex(
        Index(
          'emails_server_email_id',
          'CREATE INDEX IF NOT EXISTS emails_server_email_id ON emails '
              '(account_id, server_email_id) WHERE server_email_id IS NOT NULL;',
        ),
      );
    }
    if (from < 54) {
      // Per-account plain-text signature (#646).
      await _addColumnIfMissing(m, accounts, accounts.signature);
    }
    if (from < 55 && await _tableExists(this, 'emails')) {
      // Clear previews poisoned by the mis-parsed partial body fetch
      // (#680): every plain-text message synced over IMAP was stored
      // with the literal snippet `0>`. Nulling them lets the next
      // getEmailBody backfill write a real preview — the backfill only
      // fires on an empty one, so these rows would stay wrong forever.
      await customStatement(
        "UPDATE emails SET preview = NULL WHERE preview = '0>'",
      );
      if (await _tableExists(this, 'threads')) {
        await customStatement(
          "UPDATE threads SET preview = NULL WHERE preview = '0>'",
        );
      }
    }
    if (from < 56) {
      // Per-account new-mail notification rules (#272). Brand-new tables
      // start empty and notifications_enabled defaults to null (read as
      // false), so existing installs stay silent until the user opts in.
      await m.createTable(notificationRules);
      await m.createTable(notifiedEmails);
      await _addColumnIfMissing(m, accounts, accounts.notificationsEnabled);
    }
    if (from < 57 && await _tableExists(this, 'emails')) {
      // Index for gathering a thread across every folder of an account
      // (#754). The pre-existing emails_thread_id index is keyed on
      // (account_id, mailbox_path, thread_id), which is not a usable
      // prefix for an (account_id, thread_id) lookup.
      await m.createIndex(
        Index(
          'emails_account_thread',
          'CREATE INDEX IF NOT EXISTS emails_account_thread ON emails (account_id, thread_id);',
        ),
      );
    }
    if (from < 58) {
      // Local record of bug reports that opened a GitHub issue (#835).
      await m.createTable(bugReports);
    }
    if (from < 59 && await _tableExists(this, 'emails')) {
      // Reply-To addresses, so replies go where the sender asked (#919).
      await _addColumnIfMissing(m, emails, emails.replyToJson);
    }
    if (from < 60 &&
        await _tableExists(this, 'threads') &&
        await _tableExists(this, 'emails')) {
      // v17 creates `threads` with the current columns, and builds
      // whose upgrade was interrupted before upgrades became atomic can
      // already have it at v59. Its insert leaves the column at its
      // default, so every upgrade still needs the backfill.
      await _addColumnIfMissing(m, threads, threads.hasAttachment);
      // Paperclip in the thread list: backfill from the emails. The
      // uncorrelated subquery is evaluated once; the old per-thread
      // EXISTS could not use an index (COALESCE) and was slow on big
      // folders.
      await customStatement('''
        UPDATE threads SET has_attachment =
          (account_id, mailbox_path, id) IN (
            SELECT account_id, mailbox_path, COALESCE(thread_id, id)
            FROM emails WHERE has_attachment = 1
          )
      ''');
    }
    if (from < 61 && await _tableExists(this, 'emails')) {
      // Bcc addresses of sent mail, shown in the detail header (#1097).
      await _addColumnIfMissing(m, emails, emails.bccJson);
    }
    if (from < 62) {
      // Foreign keys are on from v62 (#1119). Clear the rows that older
      // builds left breaking them first, with foreign keys still off.
      if (await _tableExists(this, 'app_logs')) await _createAppLogsIndexes();
      if (await _tableExists(this, 'sync_log_mailboxes')) {
        await _createForeignKeyIndexes();
      }
      await deleteForeignKeyOrphans();
    }
    if (from < 63 &&
        await _tableExists(this, 'threads') &&
        await _tableExists(this, 'emails')) {
      // Same-second mail sorts newest arrival first (by UID).
      await _addColumnIfMissing(m, threads, threads.latestUid);
      await customStatement('''
        UPDATE threads SET latest_uid = COALESCE(
          (SELECT e.uid FROM emails e WHERE e.id = threads.latest_email_id),
          0)
      ''');
      await _createListOrderIndexes();
    }
    if (from < 64 && await _tableExists(this, 'emails')) {
      // Message size for the Advanced Search size condition. Existing rows
      // stay NULL (unknown, never matches a size condition) until the
      // periodic IMAP/JMAP reconcile backfills them.
      await _addColumnIfMissing(m, emails, emails.sizeBytes);
    }
    if (from < 65 && await _tableExists(this, 'drafts')) {
      // Bcc recipients of a saved draft (#1126).
      await _addColumnIfMissing(m, drafts, drafts.bccText);
    }
    if (from < 66 && await _tableExists(this, 'drafts')) {
      // Attachments kept with a saved draft (#955).
      await _addColumnIfMissing(m, drafts, drafts.attachmentsJson);
    }
    if (from >= 39 && from < 67 && await _tableExists(this, 'email_notes')) {
      // Offline-first notes: local add/delete waits here for the push.
      await _addColumnIfMissing(m, emailNotes, emailNotes.pendingUpload);
      await _addColumnIfMissing(m, emailNotes, emailNotes.pendingDelete);
    }
    if (from >= 6 && from < 68 && await _tableExists(this, 'pending_changes')) {
      // Failed changes are kept as `state = 'failed'` instead of deleted.
      await _addColumnIfMissing(m, pendingChanges, pendingChanges.state);
    }
    if (from >= 6 && from < 69 && await _tableExists(this, 'pending_changes')) {
      // The claim of a flush is `state = 'inflight'` with a lease.
      await _addColumnIfMissing(m, pendingChanges, pendingChanges.leaseUntil);
      await _addColumnIfMissing(m, pendingChanges, pendingChanges.claimToken);
    }
    if (from < 70 &&
        await _tableExists(this, 'emails') &&
        await _tableExists(this, 'accounts')) {
      // Server-location columns; sync looks rows up by them (phase 2a of
      // SYNC-REDESIGN.md).
      await _addColumnIfMissing(m, emails, emails.srvMailboxPath);
      await _addColumnIfMissing(m, emails, emails.srvUid);
      await _addColumnIfMissing(m, emails, emails.srvUidValidity);
      await _addColumnIfMissing(m, emails, emails.srvJmapId);
      // An interrupted earlier upgrade may have left the indexes behind;
      // the backfill rewrites every row, so drop them first.
      await customStatement('DROP INDEX IF EXISTS emails_srv_imap_location');
      await customStatement('DROP INDEX IF EXISTS emails_srv_jmap_id');
      await _backfillSrvLocation();
      await _createSrvLocationIndexes();
    }
    if (from < 71 && await _tableExists(this, 'emails')) {
      // New email rows get opaque ids (phase 2b of SYNC-REDESIGN.md): what
      // was read from an id until now is stored, once, here.
      await _addColumnIfMissing(m, emails, emails.isVirtualSentCopy);
      await customStatement(
        'UPDATE emails SET is_virtual_sent_copy = 1 '
        "WHERE is_local = 1 AND instr(id, ':__local_sent__:') > 0",
      );
      if (await _tableExists(this, 'accounts')) {
        await _stampJmapIdOnQueuedChanges();
        await _completeUndoSnapshots();
        await _notifiedByLocation();
      }
    }
    if (from < 72 && await _tableExists(this, 'emails')) {
      // The `keywords` overlay (phase 3a of SYNC-REDESIGN.md).
      for (final column in [
        emails.srvIsSeen,
        emails.srvIsFlagged,
        emails.srvSnoozedUntil,
        emails.localIsSeen,
        emails.localIsFlagged,
        emails.localSnoozedUntil,
        emails.srvKeywordsSeq,
      ]) {
        await _addColumnIfMissing(m, emails, column);
      }
      if (await _tableExists(this, 'pending_changes')) {
        await _createPendingChangesResourceIndex();
        await _addColumnIfMissing(m, pendingChanges, pendingChanges.ackSeq);
        await _addColumnIfMissing(
          m,
          pendingChanges,
          pendingChanges.contradictedSeq,
        );
      }
      if (!await _tableExists(this, 'sync_read_seq')) {
        await m.createTable(readSequence);
      }
      await _overlayKeywords();
    }
    if (from < 73 && await _tableExists(this, 'emails')) {
      // The `location` overlay (phase 4a of SYNC-REDESIGN.md).
      for (final column in [
        emails.localMailboxPath,
        emails.localHidden,
        emails.srvGone,
        emails.srvLocationSeq,
      ]) {
        await _addColumnIfMissing(m, emails, column);
      }
      await _overlayLocation();
      await _createLocationOverlaySchema();
    }
    if (from < 74) {
      // Virtual rows and counterpart shadow ops (phase 4b of
      // SYNC-REDESIGN.md). Nothing queued needs converting: a virtual row
      // had no ops (its values were stored as its own), and the changes
      // mirrored onto a counterpart twin so far are real ones, which flush
      // as before.
      if (await _tableExists(this, 'pending_changes')) {
        await _addColumnIfMissing(m, pendingChanges, pendingChanges.origin);
      }
      if (await _tableExists(this, 'mailboxes')) {
        await _addColumnIfMissing(m, mailboxes, mailboxes.unreadSeq);
        // The stored counts were read by syncs before the upgrade, which
        // ran after the changes acked so far: they reflect them. Stamped 0,
        // every acked change would be counted on top of them once more.
        if (await _tableExists(this, 'sync_read_seq')) {
          await customStatement(
            'UPDATE mailboxes SET unread_seq = '
            'COALESCE((SELECT seq FROM sync_read_seq WHERE id = 1), 0)',
          );
        }
      }
    }
    if (from < 75 && await _tableExists(this, 'mailboxes')) {
      // The mailbox overlay (phase 5a of SYNC-REDESIGN.md).
      for (final column in [
        mailboxes.srvName,
        mailboxes.localName,
        mailboxes.isLocal,
        mailboxes.srvSeq,
      ]) {
        await _addColumnIfMissing(m, mailboxes, column);
      }
      await _overlayMailboxes();
    }
    if (from < 76 && await _tableExists(this, 'mailboxes')) {
      // Folder move and delete as ops (phase 5b of SYNC-REDESIGN.md).
      for (final column in [
        mailboxes.localHidden,
        mailboxes.localParent,
      ]) {
        await _addColumnIfMissing(m, mailboxes, column);
      }
      // IMAP: the snooze's flush no longer creates the Snoozed folder; a
      // snooze queued before into a folder not cached waits for its create.
      await _queueSnoozedCreates('imap');
    }
    if (from < 77 && await _tableExists(this, 'emails')) {
      // Phase 6a (force resync as mark-and-sweep): the resyncs before it
      // deleted rows with foreign keys off, so their bodies and attachment
      // rows stayed behind; with opaque ids (v71) no new row reused them.
      for (final table in ['email_bodies', 'attachment_files']) {
        if (!await _tableExists(this, table)) continue;
        await customStatement(
          'DELETE FROM $table WHERE email_id NOT IN (SELECT id FROM emails)',
        );
      }
    }
    if (from < 78 && await _tableExists(this, 'emails')) {
      // A vanished row waits for a foreign move's destination (#1313).
      for (final column in [
        emails.foreignMoveWaitSeq,
        emails.foreignMoveWaitSince,
      ]) {
        await _addColumnIfMissing(m, emails, column);
      }
    }
    if (from < 79 && await _tableExists(this, 'mailboxes')) {
      // The server's folder id, filled by the next folder listing (#1315).
      await _addColumnIfMissing(m, mailboxes, mailboxes.srvMailboxId);
    }
    if (from < 80 && await _tableExists(this, 'emails')) {
      // Only the v18 upgrade created it: installs since scanned the folder
      // on every thread refresh (#1328).
      await _createThreadIndex();
    }
    if (from < 81 && !await _tableExists(this, 'app_data_folders')) {
      // The app's own data folders, hidden and not mail-synced (#1364).
      await m.createTable(appDataFolders);
    }
    if (from < 82) {
      // The encrypted-object store (#1370). Each step re-runnable (#1084).
      if (!await _tableExists(this, 'mail_objects')) {
        await m.createTable(mailObjects);
      }
      await _createMailObjectsIndex();
      if (!await _tableExists(this, 'mail_object_uids')) {
        await m.createTable(mailObjectUids);
      }
      if (!await _tableExists(this, 'mail_object_clocks')) {
        await m.createTable(mailObjectClocks);
      }
      if (!await _tableExists(this, 'mail_object_devices')) {
        await m.createTable(mailObjectDevices);
      }
    }
    if (from < 83 && await _tableExists(this, 'user_preferences')) {
      // The "Personal data (beta)" switch (#1366).
      await _addColumnIfMissing(
        m,
        userPreferences,
        userPreferences.personalDataBeta,
      );
    }
    if (from < 84 && await _tableExists(this, 'mail_objects')) {
      // Log segments, blobs and device-state docs (#1372). Each step
      // re-runnable (#1084).
      await _addColumnIfMissing(m, mailObjects, mailObjects.coveredBy);
      if (!await _tableExists(this, 'mail_object_log_events')) {
        await m.createTable(mailObjectLogEvents);
      }
      if (!await _tableExists(this, 'mail_object_blobs')) {
        await m.createTable(mailObjectBlobs);
      }
      if (!await _tableExists(this, 'mail_object_device_states')) {
        await m.createTable(mailObjectDeviceStates);
      }
      await _createMailObjectLogIndexes();
    }
    if (from < 85) {
      // The entries projection (#1373). Each step re-runnable (#1084).
      if (!await _tableExists(this, 'entries')) {
        await m.createTable(entries);
      }
      await _createEntriesIndex();
    }
    if (from < 86) {
      // Cards and decks (#1379). Each step re-runnable (#1084).
      if (!await _tableExists(this, 'decks')) {
        await m.createTable(decks);
      }
      if (!await _tableExists(this, 'card_sources')) {
        await m.createTable(cardSources);
      }
      if (!await _tableExists(this, 'cards')) {
        await m.createTable(cards);
      }
      await _createCardIndexes();
    }
    if (from < 87 && await _tableExists(this, 'user_preferences')) {
      // The default account for new items (#1357).
      await _addColumnIfMissing(
        m,
        userPreferences,
        userPreferences.defaultItemsAccountId,
      );
    }
    if (from < 88) {
      // Legacy notes into entries (#1375). Each step re-runnable (#1084).
      if (await _tableExists(this, 'accounts')) {
        await _addColumnIfMissing(
          m,
          accounts,
          accounts.legacyNotesMigrationConfirmedAt,
        );
      }
      if (await _tableExists(this, 'entries')) {
        await _addColumnIfMissing(m, entries, entries.createdAt);
        if (!await _tableExists(this, 'entry_links')) {
          await m.createTable(entryLinks);
        }
        await _createEntryLinksIndex();
        // The links of the entries projected before v88.
        await customStatement(
          'INSERT OR IGNORE INTO entry_links (account_id, item_hmac, '
          'message_id) SELECT e.account_id, e.item_hmac, j.value '
          'FROM entries e, json_each(e.links_json) j '
          "WHERE json_valid(e.links_json) AND j.type = 'text';",
        );
      }
    }
    if (from < 89) {
      // The review log and the schedule cache (#1380). Each step
      // re-runnable (#1084).
      if (!await _tableExists(this, 'review_log')) {
        await m.createTable(reviewLog);
      }
      if (!await _tableExists(this, 'card_schedule')) {
        await m.createTable(cardSchedules);
      }
      await _createReviewIndexes();
    }
    if (from < 91 && await _tableExists(this, 'accounts')) {
      // The duplicate Sent folder prompt. Re-runnable (#1084).
      await _addColumnIfMissing(m, accounts, accounts.duplicateSentPromptAfter);
    }
    if (from < 90 && await _tableExists(this, 'sync_log_mailboxes')) {
      // Per-folder display path and failure of a sync cycle. Each step
      // re-runnable (#1084).
      await _addColumnIfMissing(
        m,
        syncLogMailboxes,
        syncLogMailboxes.mailboxDisplayPath,
      );
      await _addColumnIfMissing(
        m,
        syncLogMailboxes,
        syncLogMailboxes.errorMessage,
      );
    }
  }

  /// Schema v89: the events of a card (its replay), the pending own events
  /// (the upload), and the due queue.
  Future<void> _createReviewIndexes() async {
    await customStatement(
      'CREATE INDEX IF NOT EXISTS review_log_card ON review_log '
      '(account_id, card_id);',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS review_log_pending ON review_log '
      '(account_id, device_id, segment_item_id);',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS card_schedule_due ON card_schedule '
      '(account_id, due_ms);',
    );
  }

  /// Schema v88: the entries of a mail, which the mail detail screen reads.
  Future<void> _createEntryLinksIndex() => customStatement(
        'CREATE INDEX IF NOT EXISTS entry_links_message ON entry_links '
        '(account_id, message_id);',
      );

  /// Schema v86: the cards of a deck, which every deck view reads, and the
  /// sources of one item, which every card projection replaces.
  Future<void> _createCardIndexes() async {
    await customStatement(
      'CREATE INDEX IF NOT EXISTS cards_deck ON cards '
      '(account_id, collection_id, deleted);',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS card_sources_item ON card_sources '
      '(account_id, source_item_hmac);',
    );
  }

  /// Schema v85: entries newest first, which every entry list reads.
  Future<void> _createEntriesIndex() => customStatement(
        'CREATE INDEX IF NOT EXISTS entries_updated ON entries '
        '(account_id, updated_at);',
      );

  /// Schema v84: events in display order, and the blob cache by age.
  Future<void> _createMailObjectLogIndexes() async {
    await customStatement(
      'CREATE INDEX IF NOT EXISTS mail_object_log_events_hlc ON '
      'mail_object_log_events (account_id, log, hlc);',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS mail_object_blobs_lru ON '
      'mail_object_blobs (account_id, last_used_at);',
    );
  }

  /// Schema v82: the versions of one item, which every merge reads.
  Future<void> _createMailObjectsIndex() => customStatement(
        'CREATE INDEX IF NOT EXISTS mail_objects_item ON mail_objects '
        '(account_id, item_hmac);',
      );

  /// Schema v80: the index of a folder's thread, which every thread refresh
  /// (`refreshThreadAggregate`) reads. Created by the v18 upgrade only
  /// before, so fresh installs had none.
  Future<void> _createThreadIndex() => customStatement(
        'CREATE INDEX IF NOT EXISTS emails_thread_id ON emails '
        '(account_id, mailbox_path, thread_id);',
      );

  /// Schema v75: every cached mailbox came from the server, so its name is
  /// the server's (no mailbox op existed: folder actions were sent at
  /// once). A JMAP snooze queued while the Snoozed folder was unknown names
  /// the stand-in `Snoozed` (the flush used to create the folder and
  /// rewrite the queue); it now waits for a `create_mailbox` op of a local
  /// `Snoozed` row, whose ack moves its changes onto the server's id.
  Future<void> _overlayMailboxes() async {
    await customStatement(
      'UPDATE mailboxes SET srv_name = name WHERE srv_name IS NULL',
    );
    await _queueSnoozedCreates('jmap');
  }

  /// For each account of [accountType] with a snooze queued into the
  /// literal `Snoozed` path while no mailbox has that path: a local
  /// `Snoozed` row (role `snoozed`) and its queued `create_mailbox`, which
  /// the snooze waits for (v75 for JMAP, v76 for IMAP).
  Future<void> _queueSnoozedCreates(String accountType) async {
    if (!await _tableExists(this, 'pending_changes') ||
        !await _tableExists(this, 'accounts')) {
      return;
    }
    final accounts = await customSelect(
      'SELECT DISTINCT p.account_id AS account_id FROM pending_changes p '
      'JOIN accounts a ON a.id = p.account_id AND a.account_type = ?1 '
      "WHERE p.state IN ('pending', 'inflight', 'stuck', 'parked') "
      // A snooze into the stand-in needs the folder; an unsnooze out of it
      // alone does not (the mail never got there: nothing to create).
      "AND p.change_type = 'snooze' "
      "AND p.payload LIKE '%\"dest\":\"Snoozed\"%'",
      variables: [Variable.withString(accountType)],
    ).get();
    for (final r in accounts) {
      final accountId = r.read<String>('account_id');
      final id = '$accountId:Snoozed'; // not an email id
      // A row at that path (or with that id) already: no create to queue.
      final known = await customSelect(
        'SELECT 1 FROM mailboxes WHERE (account_id = ?1 '
        "AND path = 'Snoozed') OR id = ?2 LIMIT 1",
        variables: [Variable.withString(accountId), Variable.withString(id)],
      ).get();
      if (known.isNotEmpty) continue;
      await customStatement(
        'INSERT INTO mailboxes (id, account_id, path, name, '
        "role, display_path, local_name, is_local) VALUES (?1, ?2, 'Snoozed', "
        "'Snoozed', 'snoozed', 'Snoozed', 'Snoozed', 1)",
        [id, accountId],
      );
      await customStatement(
        'INSERT INTO pending_changes (account_id, resource_type, '
        'resource_id, change_type, payload, created_at) '
        "VALUES (?1, 'Mailbox', ?2, 'create_mailbox', ?3, ?4)",
        [
          accountId,
          id,
          '{"name":"Snoozed","role":"snoozed"}',
          DateTime.now().millisecondsSinceEpoch ~/ 1000,
        ],
      );
      // The upgrade queued a folder op the user did not: noted (warn
      // `migration.snoozed_folder_queued`).
      if (await _tableExists(this, 'app_logs')) {
        await customStatement(
          'INSERT INTO app_logs (created_at, level, event, message, '
          'data_json, account_id) VALUES (?1, ?2, ?3, ?4, ?5, ?6)',
          [
            DateTime.now().millisecondsSinceEpoch ~/ 1000,
            'warn',
            'migration.snoozed_folder_queued',
            'Upgrade: queued the creation of the Snoozed folder, which a '
                'queued snooze waits for (it used to be created on the side '
                'by the snooze)',
            jsonEncode({'accountType': accountType, 'mailboxId': id}),
            accountId,
          ],
        );
      }
    }
  }

  /// Schema v73: the folder a row shows becomes `COALESCE(local, srv)`.
  /// `srv_mailbox_path` is kept by sync since v70 for IMAP rows; a row
  /// without one (a JMAP row, a local virtual row, a row whose location
  /// another took over) gets the source of its first queued move, snooze or
  /// unsnooze, else the folder it shows. The queued changes are folded once
  /// into `local_mailbox_path` / `local_hidden` (and the keyword columns
  /// again). An acked change keeps folding, as at runtime, until a read
  /// confirms or (twice) contradicts it; a contradiction recorded before v73
  /// was about its keywords only and is forgotten. A row without a queued
  /// location change shows the server's folder; the rows whose shown folder
  /// changes are noted in the App Log (warn `migration.location_overlay`).
  Future<void> _overlayLocation() async {
    final hasQueue = await _tableExists(this, 'pending_changes');
    if (hasQueue) {
      // The first queued placement change of a row without a server folder
      // names where the server has it.
      final firsts = await customSelect('''
        SELECT p.resource_id, p.payload FROM pending_changes p
        JOIN emails e ON e.id = p.resource_id
        WHERE e.srv_mailbox_path IS NULL
          AND p.state IN ('pending', 'inflight', 'stuck')
          AND p.change_type IN ('move', 'snooze', 'unsnooze')
        ORDER BY p.id
      ''').get();
      final done = <String>{};
      for (final r in firsts) {
        final id = r.read<String>('resource_id');
        if (!done.add(id)) continue;
        Map<String, dynamic>? payload;
        try {
          final decoded = jsonDecode(r.read<String>('payload'));
          if (decoded is Map<String, dynamic>) payload = decoded;
        } catch (_) {}
        final src = payload?['mailboxPath'] ?? payload?['src'];
        if (src is! String || src.isEmpty) continue;
        await customStatement(
          'UPDATE emails SET srv_mailbox_path = ?1 WHERE id = ?2',
          [src, id],
        );
      }
    }
    await customStatement(
      'UPDATE emails SET srv_mailbox_path = mailbox_path '
      'WHERE srv_mailbox_path IS NULL',
    );
    if (hasQueue) {
      final rows = await customSelect('''
        SELECT p.id, p.resource_id, p.change_type, p.payload, p.state,
          e.srv_mailbox_path
        FROM pending_changes p
        JOIN emails e ON e.id = p.resource_id
        WHERE p.state IN ('pending', 'inflight', 'stuck', 'acked')
        ORDER BY p.id
      ''').get();
      final opsByRow = <String, List<FoldOp>>{};
      for (final r in rows) {
        Map<String, dynamic>? payload;
        try {
          final decoded = jsonDecode(r.read<String>('payload'));
          if (decoded is Map<String, dynamic>) payload = decoded;
        } catch (_) {}
        final id = r.read<String>('resource_id');
        final type = r.read<String>('change_type');
        final state = r.read<String>('state');
        final srv = r.read<String>('srv_mailbox_path');
        if (state == 'acked' &&
            locationColumnsOf(type, payload).isNotEmpty &&
            payload?['dest'] != srv) {
          await customStatement(
            'UPDATE pending_changes SET contradicted_seq = NULL WHERE id = ?1',
            [r.read<int>('id')],
          );
        }
        (opsByRow[id] ??= []).add(
          FoldOp(
            seq: r.read<int>('id'),
            type: type,
            payload: payload,
            state: state,
          ),
        );
      }
      for (final MapEntry(key: id, value: ops) in opsByRow.entries) {
        final keywords = foldKeywords(ops);
        final location = foldLocation(ops);
        final snooze = keywords.snoozedUntil;
        await customStatement(
          '''
          UPDATE emails SET
            local_is_seen = ?1, local_is_flagged = ?2, local_snoozed_until = ?3,
            is_seen = COALESCE(?1, srv_is_seen),
            is_flagged = COALESCE(?2, srv_is_flagged),
            snoozed_until = NULLIF(COALESCE(?3, srv_snoozed_until), 0),
            local_mailbox_path = ?4, local_hidden = ?5
          WHERE id = ?6
          ''',
          [
            _sqlBool(keywords.seen),
            _sqlBool(keywords.flagged),
            snooze == null ? null : snooze.millisecondsSinceEpoch ~/ 1000,
            location.mailboxPath,
            _sqlBool(location.hidden),
            id,
          ],
        );
      }
    }
    const shownSql = '''CASE WHEN local_hidden THEN ''
        ELSE COALESCE(local_mailbox_path, srv_mailbox_path) END''';
    final moved = await customSelect(
      'SELECT id, account_id, mailbox_path, $shownSql AS shown FROM emails '
      'WHERE mailbox_path IS NOT ($shownSql)',
    ).get();
    if (moved.isNotEmpty && await _tableExists(this, 'app_logs')) {
      final byAccount = <String, List<QueryRow>>{};
      for (final r in moved) {
        (byAccount[r.read<String>('account_id')] ??= []).add(r);
      }
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      for (final MapEntry(key: account, value: rows) in byAccount.entries) {
        await customStatement(
          'INSERT INTO app_logs (created_at, level, event, message, '
          'data_json, account_id) VALUES (?1, ?2, ?3, ?4, ?5, ?6)',
          [
            now,
            'warn',
            'migration.location_overlay',
            'Upgrade to schema v73: ${rows.length} mail(s) now show in the '
                'folder the server has them in, or as their queued change '
                'puts them',
            jsonEncode({
              'total': rows.length,
              'rows': [
                for (final r in rows.take(100))
                  {
                    'emailId': r.read<String>('id'),
                    'from': r.read<String>('mailbox_path'),
                    'to': r.read<String>('shown'),
                  },
              ],
            }),
            account,
          ],
        );
      }
    }
    // Only the rows whose shown folder changes are written.
    await customStatement('''
      UPDATE emails SET mailbox_path = CASE WHEN local_hidden THEN ''
        ELSE COALESCE(local_mailbox_path, srv_mailbox_path) END
      WHERE mailbox_path IS NOT (CASE WHEN local_hidden THEN ''
        ELSE COALESCE(local_mailbox_path, srv_mailbox_path) END)
    ''');
  }

  static int? _sqlBool(bool? value) => value == null ? null : (value ? 1 : 0);

  /// Schema v72: today's read/star/snooze values become the server's
  /// (`srv_*`), and the queued changes are folded once into `local_*`, so
  /// every row shows what it showed before. For a row with a queued
  /// read/star/snooze change the stored value was the user's, not the
  /// server's: its `srv_keywords_seq` stays 0 (any read overwrites it) and
  /// the flag reconcile of its folder is made due, so the next sync reads
  /// the server's value.
  Future<void> _overlayKeywords() async {
    await customStatement('''
      UPDATE emails SET
        srv_is_seen = is_seen,
        srv_is_flagged = is_flagged,
        srv_snoozed_until = snoozed_until,
        srv_keywords_seq = 0,
        local_is_seen = NULL,
        local_is_flagged = NULL,
        local_snoozed_until = NULL
    ''');
    if (!await _tableExists(this, 'pending_changes') ||
        !await _tableExists(this, 'accounts')) {
      return;
    }
    final rows = await customSelect('''
      SELECT p.id, p.resource_id, p.change_type, p.payload, p.state,
        e.account_id, e.mailbox_path, e.srv_mailbox_path, a.account_type
      FROM pending_changes p
      JOIN emails e ON e.id = p.resource_id
      JOIN accounts a ON a.id = e.account_id
      WHERE p.state IN ('pending', 'inflight', 'stuck')
      ORDER BY p.id
    ''').get();
    final opsByRow = <String, List<FoldOp>>{};
    final due = <(String, String)>{};
    for (final r in rows) {
      Map<String, dynamic>? payload;
      try {
        final decoded = jsonDecode(r.read<String>('payload'));
        if (decoded is Map<String, dynamic>) payload = decoded;
      } catch (_) {}
      final type = r.read<String>('change_type');
      if (keywordColumnsOf(type, payload).isEmpty) continue;
      final id = r.read<String>('resource_id');
      (opsByRow[id] ??= []).add(
        FoldOp(
          seq: r.read<int>('id'),
          type: type,
          payload: payload,
          state: r.read<String>('state'),
        ),
      );
      final account = r.read<String>('account_id');
      if (r.read<String>('account_type') == 'jmap') {
        final mailbox = r.read<String>('mailbox_path');
        due.add((account, 'JMAP:ReconcileDue:$mailbox'));
        continue;
      }
      for (final folder in {
        r.readNullable<String>('srv_mailbox_path') ??
            r.read<String>('mailbox_path'),
        if ((payload?['mailboxPath'] ?? payload?['src']) case final String p) p,
      }) {
        due.add((account, 'IMAP:FlagReconcileDue:$folder'));
      }
    }
    for (final MapEntry(key: id, value: ops) in opsByRow.entries) {
      final local = foldKeywords(ops);
      final snooze = local.snoozedUntil;
      await customStatement(
        '''
        UPDATE emails SET
          local_is_seen = ?1, local_is_flagged = ?2, local_snoozed_until = ?3,
          is_seen = COALESCE(?1, srv_is_seen),
          is_flagged = COALESCE(?2, srv_is_flagged),
          snoozed_until = NULLIF(COALESCE(?3, srv_snoozed_until), 0)
        WHERE id = ?4
        ''',
        [
          _sqlBool(local.seen),
          _sqlBool(local.flagged),
          snooze == null ? null : snooze.millisecondsSinceEpoch ~/ 1000,
          id,
        ],
      );
    }
    if (due.isEmpty || !await _tableExists(this, 'sync_states')) return;
    final now = DateTime.now();
    for (final (account, key) in due) {
      await customStatement(
        'INSERT OR REPLACE INTO sync_states '
        '(account_id, resource_type, state, synced_at) VALUES (?1, ?2, ?3, ?4)',
        [
          account,
          key,
          now.toIso8601String(),
          now.millisecondsSinceEpoch ~/ 1000,
        ],
      );
    }
  }

  /// (account, folder, UIDVALIDITY) of every IMAP folder whose sync
  /// checkpoint knows its UIDVALIDITY.
  Future<List<(String, String, int)>> _checkpointUidValidities() async {
    final validities = <(String, String, int)>[];
    for (final c in await customSelect(
      'SELECT account_id, resource_type, state FROM sync_states '
      "WHERE resource_type LIKE 'IMAP:%'",
    ).get()) {
      final Object? decoded;
      try {
        decoded = jsonDecode(c.read<String>('state'));
      } catch (_) {
        continue; // Not a folder checkpoint (e.g. a reconcile timestamp).
      }
      if (decoded is! Map) continue;
      final validity = decoded['uidValidity'];
      if (validity is! int || validity == 0) continue;
      final type = c.read<String>('resource_type');
      final path = type.substring('IMAP:'.length);
      validities.add((c.read<String>('account_id'), path, validity));
    }
    return validities;
  }

  /// Schema v71: the background new-mail check recorded the mail it
  /// considered as `account:INBOX:uid`, an id sync no longer gives the row
  /// it stores. Each such entry of an IMAP account is recorded again in the
  /// form the dispatcher matches by location
  /// ([notifiedImapLocationKey]), so the mail does not notify twice.
  Future<void> _notifiedByLocation() async {
    if (!await _tableExists(this, 'notified_emails')) return;
    final rows = await customSelect('''
      SELECT n.account_id, n.email_id, n.notified_at FROM notified_emails n
      WHERE n.account_id IN (SELECT id FROM accounts WHERE account_type = 'imap')
    ''').get();
    for (final r in rows) {
      final account = r.read<String>('account_id');
      final id = r.read<String>('email_id');
      final prefix = '$account:';
      if (!id.startsWith(prefix)) continue;
      final rest = id.substring(prefix.length);
      final colon = rest.lastIndexOf(':');
      if (colon <= 0) continue;
      final uid = int.tryParse(rest.substring(colon + 1));
      if (uid == null) continue;
      await customStatement(
        'INSERT OR IGNORE INTO notified_emails '
        '(account_id, email_id, notified_at) VALUES (?1, ?2, ?3)',
        [
          account,
          notifiedImapLocationKey(rest.substring(0, colon), uid),
          r.read<int>('notified_at'),
        ],
      );
    }
  }

  /// Schema v71: each queued change of a JMAP account carries the server's
  /// Email id (`jmapId`), so the flush needs no row and no id to find it.
  /// The id of a row that is gone by now names it as `account:jmapId`.
  Future<void> _stampJmapIdOnQueuedChanges() async {
    if (!await _tableExists(this, 'pending_changes')) return;
    final rows = await customSelect('''
      SELECT p.id, p.account_id, p.resource_id, p.payload, e.srv_jmap_id
      FROM pending_changes p LEFT JOIN emails e ON e.id = p.resource_id
      WHERE p.resource_type = 'Email'
        AND p.account_id IN (SELECT id FROM accounts WHERE account_type = 'jmap')
    ''').get();
    for (final r in rows) {
      final Object? payload;
      try {
        payload = jsonDecode(r.read<String>('payload'));
      } catch (_) {
        continue;
      }
      if (payload is! Map<String, dynamic> || payload['jmapId'] != null) {
        continue;
      }
      final prefix = '${r.read<String>('account_id')}:';
      final resourceId = r.read<String>('resource_id');
      final jmapId = r.readNullable<String>('srv_jmap_id') ??
          (resourceId.startsWith(prefix) && resourceId.length > prefix.length
              ? resourceId.substring(prefix.length)
              : null);
      if (jmapId == null) continue;
      payload['jmapId'] = jmapId;
      await customStatement(
        'UPDATE pending_changes SET payload = ?1 WHERE id = ?2',
        [jsonEncode(payload), r.read<int>('id')],
      );
    }
  }

  /// Schema v71: Undo snapshots taken before v70 have no server location,
  /// and none says which local row is a Sent copy. Both were read from the
  /// row id, which is opaque from now on, so they are stored here instead,
  /// as the v70 backfill did for the rows.
  Future<void> _completeUndoSnapshots() async {
    if (!await _tableExists(this, 'undo_actions')) return;
    final types = {
      for (final r in await customSelect(
        'SELECT id, account_type FROM accounts',
      ).get())
        r.read<String>('id'): r.read<String>('account_type'),
    };
    // As the v70 backfill: the id names where the server has the mail only
    // while a move, snooze or unsnooze of it is queued; otherwise the shown
    // folder does (the id may name a folder renamed since).
    final moveQueued = !await _tableExists(this, 'pending_changes')
        ? const <String>{}
        : {
            for (final r in await customSelect('''
              SELECT DISTINCT resource_id FROM pending_changes
              WHERE state IN ('pending', 'inflight', 'stuck')
                AND change_type IN ('move', 'snooze', 'unsnooze')
            ''').get()) r.read<String>('resource_id'),
          };
    final validities = !await _tableExists(this, 'sync_states')
        ? const <(String, String), int>{}
        : {
            for (final (account, path, validity)
                in await _checkpointUidValidities())
              (account, path): validity,
          };
    final rows =
        await customSelect('SELECT id, data_json FROM undo_actions').get();
    for (final r in rows) {
      final Object? data;
      try {
        data = jsonDecode(r.read<String>('data_json'));
      } catch (_) {
        continue;
      }
      if (data is! Map<String, dynamic>) continue;
      final emails = data['originalEmails'];
      if (emails is! List) continue;
      var changed = false;
      for (final e in emails) {
        if (e is! Map<String, dynamic>) continue;
        if (_completeEmailSnapshot(
          e,
          types[e['accountId']],
          moveQueued: moveQueued.contains(e['id']),
          validities: validities,
        )) {
          changed = true;
        }
      }
      if (!changed) continue;
      await customStatement(
        'UPDATE undo_actions SET data_json = ?1 WHERE id = ?2',
        [jsonEncode(data), r.read<String>('id')],
      );
    }
  }

  /// Fills [e] (an Undo snapshot of an email) from its pre-v71 id: the
  /// Sent-copy marker of a local row, else the server location. Returns
  /// whether it changed anything.
  static bool _completeEmailSnapshot(
    Map<String, dynamic> e,
    String? accountType, {
    required bool moveQueued,
    required Map<(String, String), int> validities,
  }) {
    final id = e['id'];
    final accountId = e['accountId'];
    if (id is! String || accountId is! String) return false;
    if (e['isLocal'] == true) {
      if (!id.contains(':__local_sent__:')) return false;
      e['isVirtualSentCopy'] = true;
      return true;
    }
    if (e['srvJmapId'] != null || e['srvUid'] != null) return false;
    final prefix = '$accountId:';
    if (!id.startsWith(prefix) || id.length == prefix.length) return false;
    final rest = id.substring(prefix.length);
    if (accountType == 'jmap') {
      e['srvJmapId'] = rest;
      return true;
    }
    final uid = e['uid'];
    final shown = e['mailboxPath'];
    if (accountType != 'imap' || uid is! int || shown is! String) {
      return false;
    }
    final tail = ':$uid';
    final idShaped = rest.endsWith(tail) && rest.length > tail.length;
    final path = moveQueued && idShaped
        ? rest.substring(0, rest.length - tail.length)
        : shown;
    e['srvMailboxPath'] = path;
    e['srvUid'] = uid;
    e['srvUidValidity'] = validities[(accountId, path)];
    return true;
  }

  /// Inserts a row for [gitHash] the first time that version is seen.
  /// Subsequent calls for the same hash are silently ignored so the original
  /// install timestamp is preserved.
  Future<void> recordInstalledVersionIfNew(String gitHash) async {
    if (gitHash.isEmpty) return;
    await into(installedVersions).insert(
      InstalledVersionsCompanion.insert(
        gitHash: gitHash,
        installedAt: DateTime.now(),
      ),
      mode: InsertMode.insertOrIgnore,
    );
  }

  Future<Map<String, DateTime>> loadInstalledVersions() async {
    final rows = await select(installedVersions).get();
    return {for (final r in rows) r.gitHash: r.installedAt};
  }

  /// Records a bug report that produced a GitHub issue on this install.
  Future<void> recordBugReport({
    required String issueUrl,
    int? issueNumber,
    String? reportId,
    required DateTime createdAt,
  }) async {
    await into(bugReports).insert(
      BugReportsCompanion.insert(
        issueUrl: issueUrl,
        issueNumber: Value(issueNumber),
        reportId: Value(reportId),
        createdAt: createdAt,
      ),
    );
  }

  /// Returns all recorded bug reports, newest first.
  Future<List<BugReportRow>> loadBugReports() async {
    return (select(bugReports)
          ..orderBy([(t) => OrderingTerm.desc(t.createdAt)]))
        .get();
  }

  /// Reads the subset of `emails` columns the historical thread-rebuild
  /// migrations (v17, v41) need, via raw SQL. These steps must NOT map the
  /// full generated `Email` data class: it gains new required fields over time
  /// (e.g. `is_local` at v52) that the on-disk schema at that migration step
  /// does not have yet, which would fail with a null-check error (#545).
  Future<List<_MigrationEmail>> _migrationEmailRows([String? accountId]) async {
    final rows = await customSelect(
      'SELECT id, account_id, mailbox_path, thread_id, sent_at, received_at, '
      'from_json, subject, preview, is_seen, is_flagged FROM emails'
      '${accountId == null ? '' : ' WHERE account_id = ?'}',
      variables: accountId == null ? const [] : [Variable<String>(accountId)],
    ).get();
    return [
      for (final r in rows)
        (
          id: r.read<String>('id'),
          accountId: r.read<String>('account_id'),
          mailboxPath: r.read<String>('mailbox_path'),
          threadId: r.readNullable<String>('thread_id'),
          sentAt: r.readNullable<DateTime>('sent_at'),
          receivedAt: r.read<DateTime>('received_at'),
          fromJson: r.read<String>('from_json'),
          subject: r.readNullable<String>('subject'),
          preview: r.readNullable<String>('preview'),
          isSeen: r.read<bool>('is_seen'),
          isFlagged: r.read<bool>('is_flagged'),
        ),
    ];
  }
}

/// A minimal projection of `emails` used by the pre-#545 thread-rebuild
/// migrations — see [AppDatabase._migrationEmailRows].
typedef _MigrationEmail = ({
  String id,
  String accountId,
  String mailboxPath,
  String? threadId,
  DateTime? sentAt,
  DateTime receivedAt,
  String fromJson,
  String? subject,
  String? preview,
  bool isSeen,
  bool isFlagged,
});

/// True when [name] exists as a table in [db]. Used by migrations that need
/// to survive incomplete legacy test snapshots where not every table has
/// been created yet.
Future<bool> _tableExists(AppDatabase db, String name) async {
  final rows = await db.customSelect(
    "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?",
    variables: [Variable<String>(name)],
  ).get();
  return rows.isNotEmpty;
}

Future<bool> _columnExists(AppDatabase db, String table, String column) async {
  final rows = await db.customSelect(
    'SELECT name FROM pragma_table_info(?)',
    variables: [Variable<String>(table)],
  ).get();
  return rows.any((r) => r.read<String>('name') == column);
}

// Resolved once in main() via initDatabasePath() before runApp().
String? _dbPath;

/// Call after WidgetsFlutterBinding.ensureInitialized() so that the
/// path_provider plugin channel is registered before the first DB access.
/// On some Android versions the Pigeon channel is not ready at the very
/// start of main(); if it fails, _openConnection() retries lazily.
///
/// Also drains any pending encryption state change (toggle from Preferences):
/// the swap must happen before Drift opens its connection because converting
/// the file between plaintext and SQLCipher requires exclusive access.
Future<void> initDatabasePath() async {
  try {
    final dir = await getApplicationSupportDirectory();
    _dbPath = p.join(dir.path, 'sharedinbox.db');
  } on PlatformException {
    // Channel not yet established; LazyDatabase will resolve the path
    // on first access, after runApp() completes initialization.
  }
  if (_dbPath != null) {
    // Read the queued direction before running, because the pending marker is
    // cleared once processPendingDbEncryptionChange completes.
    final pending = readPendingEncryptionChange(_dbPath!);
    try {
      await processPendingDbEncryptionChange(
        dbPath: _dbPath!,
        storage: const FlutterSecureStorageImpl(),
      );
      clearEncryptionError(_dbPath!);
    } catch (e) {
      // Never block startup: a failed migration leaves the original DB in
      // place. But record why so Preferences can tell the user their data is
      // still unencrypted, instead of the toggle silently looking "on".
      final verb =
          pending == PendingEncryptionChange.disable ? 'disabled' : 'enabled';
      writeEncryptionError(_dbPath!, 'Encryption could not be $verb: $e');
    }
  }
}

/// Opens the DB file eagerly at startup to move any "cannot open" failure from
/// a random moment in a background Drift isolate to before the first frame,
/// where the UI can explain it. Resolves the path and key exactly as
/// [_openConnection] does, runs a trivial read, and closes.
///
/// Returns [DbProbeResult.ok] when the file is absent (a fresh install) or
/// opens cleanly; otherwise a classified failure the caller renders on a
/// dedicated screen instead of running the app against an unreadable cache.
Future<DbProbeResult> probeDatabase() async {
  final path = await _resolveDatabasePath();
  if (!File(path).existsSync()) return const DbProbeResult.ok();

  final markerPresent = isDbEncrypted(path);
  final keyHex = markerPresent
      ? await readDbCipherKey(const FlutterSecureStorageImpl())
      : null;
  final hasKey = keyHex != null && keyHex.isNotEmpty;

  Database? db;
  try {
    db = sqlite3.open(path);
    if (hasKey) {
      db.execute('PRAGMA key = "x\'$keyHex\'";');
      db.execute('PRAGMA cipher_compatibility = 4;');
    }
    db.select('SELECT count(*) FROM sqlite_master;');
    return const DbProbeResult.ok();
  } on SqliteException catch (e) {
    return DbProbeResult.unreadable(
      classifyDbOpenFailure(
        markerPresent: markerPresent,
        hasKey: hasKey,
        cipherAvailable: _sqlCipherAvailable(),
        sqliteResultCode: e.resultCode,
      ),
      e,
    );
  } finally {
    db?.close();
  }
}

/// True when the linked sqlite3 is actually SQLCipher. Plain sqlite3 silently
/// ignores `PRAGMA cipher_version` and returns an empty row, so a non-empty
/// value is proof the cipher is compiled in.
bool _sqlCipherAvailable() {
  Database? db;
  try {
    db = sqlite3.openInMemory();
    final rows = db.select('PRAGMA cipher_version;');
    if (rows.isEmpty) return false;
    final v = rows.first.values.first;
    return v != null && v.toString().isNotEmpty;
  } catch (_) {
    return false;
  } finally {
    db?.close();
  }
}

/// Resolve the application support path, retrying on PlatformException to
/// survive a race where the path_provider Pigeon channel isn't ready yet.
Future<String> _resolveDatabasePath() async {
  if (_dbPath != null) return _dbPath!;
  // initDatabasePath() failed (channel not ready before runApp). Retry now
  // that the engine is fully initialised, with back-off. Some slow Android
  // devices need several seconds for the Pigeon channel to become ready
  // (issue #166), so use a longer schedule than the initial attempt.
  const delays = [200, 500, 1000, 2000, 4000];
  for (final ms in delays) {
    try {
      final dir = await getApplicationSupportDirectory();
      _dbPath = p.join(dir.path, 'sharedinbox.db');
      return _dbPath!;
    } on PlatformException {
      await Future<void>.delayed(Duration(milliseconds: ms));
    }
  }
  // On Android, path_provider can be permanently broken on some devices
  // regardless of how long we wait (issue #192).  Derive the path from
  // /proc/self/cmdline (the Android process name == package name) without
  // a platform channel as a last resort so the app can still open its DB.
  if (Platform.isAndroid) {
    final fallback = await _androidFallbackPath();
    if (fallback != null) {
      _dbPath = fallback;
      return _dbPath!;
    }
  }
  throw PlatformException(
    code: 'channel-error',
    message: 'path_provider unavailable after ${delays.length + 1} attempts — '
        'cannot open database.',
  );
}

// Reads /proc/self/cmdline to extract the Android package name, then
// constructs the standard app files-dir path without a platform channel.
// Returns null when the path cannot be determined or created.
Future<String?> _androidFallbackPath() async {
  try {
    final bytes = await File('/proc/self/cmdline').readAsBytes();
    final end = bytes.indexOf(0);
    final packageName = String.fromCharCodes(
      end >= 0 ? bytes.sublist(0, end) : bytes,
    ).trim();
    // A valid Android package name contains dots but not slashes.
    if (packageName.isEmpty ||
        !packageName.contains('.') ||
        packageName.contains('/')) {
      return null;
    }
    for (final base in [
      '/data/user/0/$packageName/files',
      '/data/data/$packageName/files',
    ]) {
      try {
        await Directory(base).create(recursive: true);
        return p.join(base, 'sharedinbox.db');
      } catch (_) {
        continue;
      }
    }
    return null;
  } catch (_) {
    return null;
  }
}

/// Returns the resolved DB path. Must be called after [initDatabasePath]
/// has completed (which it has, by the time any UI provider is built).
/// Throws [StateError] if invoked before the path is known — that would
/// indicate a wiring bug, not a recoverable runtime condition.
String currentDatabasePath() {
  final path = _dbPath;
  if (path == null) {
    throw StateError(
      'currentDatabasePath() called before initDatabasePath() resolved.',
    );
  }
  return path;
}

// These functions are only called from unit tests (database_path_test.dart).
// They expose internals that cannot be reached via the public API.
Future<String> resolveDatabasePathForTesting() => _resolveDatabasePath();
void resetDatabasePathForTesting() => _dbPath = null;
void setDatabasePathForTesting(String path) => _dbPath = path;
Future<String?> androidFallbackPathForTesting() => _androidFallbackPath();

/// True when [error] is SQLite refusing a write that would break a foreign
/// key (`SQLITE_CONSTRAINT_FOREIGNKEY`), e.g. a row for an email or account
/// that was deleted meanwhile. Matches on the message, so it also holds for
/// the copy a background-isolate connection rethrows.
bool isForeignKeyViolation(Object error) =>
    error.toString().contains('FOREIGN KEY constraint failed');

/// Configures PRAGMAs on a newly opened SQLite connection.
///
/// When [cipherKeyHex] is non-null, SQLCipher is activated by issuing
/// `PRAGMA key` as the very first statement — required by SQLCipher so that
/// the header can be decrypted before any other operation runs.
/// `cipher_compatibility = 4` pins the KDF defaults so the on-disk format
/// stays stable across SQLCipher upstream releases.
///
/// busy_timeout must come after `PRAGMA key` so subsequent statements retry
/// on SQLITE_BUSY instead of immediately failing. The bundled SQLCipher
/// build has no HAVE_USLEEP, and its busy handler gives up after about
/// 50 ms whatever the timeout (#1317, test/unit/sqlite_busy_test.dart); the
/// waiting is done by busy_retry.dart.
///
/// journal_mode = WAL is wrapped in a try/catch because a concurrent
/// WorkManager background task may already have the DB open when the app
/// starts.  SQLITE_BUSY_SNAPSHOT (extended code 261, primary code 5) is
/// returned in that situation; it only occurs when the DB is already in WAL
/// mode, so the pragma would be a no-op anyway and it is safe to continue.
void _setupPragmas(Database db, {String? cipherKeyHex}) {
  if (cipherKeyHex != null && cipherKeyHex.isNotEmpty) {
    db.execute("PRAGMA key = \"x'$cipherKeyHex'\";");
    db.execute('PRAGMA cipher_compatibility = 4;');
  }
  db.execute('PRAGMA busy_timeout = 5000;');
  try {
    db.execute('PRAGMA journal_mode = WAL;');
  } on SqliteException catch (e) {
    // resultCode strips the extended bits: both SQLITE_BUSY (5) and
    // SQLITE_BUSY_SNAPSHOT (261) reduce to 5.  Re-throw anything else.
    if (e.resultCode != 5) rethrow;
  }
}

/// Resolves the SQLCipher key (if any) for the DB at [dbPath].
///
/// Returns null when the marker file is absent (DB is plaintext) or when the
/// marker is present but secure-storage has no key — the caller treats that
/// as "open plaintext" and the DB layer will surface a clean `not a database`
/// error if the file is in fact encrypted.
Future<String?> _resolveCipherKey(String dbPath, SecureStorage storage) async {
  if (!isDbEncrypted(dbPath)) return null;
  return readDbCipherKey(storage);
}

LazyDatabase _openConnection() {
  return LazyDatabase(() async {
    final path = await _resolveDatabasePath();
    final keyHex =
        await _resolveCipherKey(path, const FlutterSecureStorageImpl());
    return NativeDatabase.createInBackground(
      File(path),
      setup: (db) => _setupPragmas(db, cipherKeyHex: keyHex),
    );
  });
}

/// Background-isolate counterpart to [_openConnection] — exposed so the
/// WorkManager handler (background_sync.dart) opens the DB with the same
/// encryption logic as the foreground app.
Future<NativeDatabase> openNativeDatabaseForBackground(File dbFile) async {
  final keyHex = await _resolveCipherKey(
    dbFile.path,
    const FlutterSecureStorageImpl(),
  );
  return NativeDatabase(
    dbFile,
    setup: (db) => _setupPragmas(db, cipherKeyHex: keyHex),
  );
}

// Exposed so tests can run the exact production setup logic on a raw
// sqlite3 connection (same pattern as resolveDatabasePathForTesting).
void setupPragmasForTesting(Database db, {String? cipherKeyHex}) =>
    _setupPragmas(db, cipherKeyHex: cipherKeyHex);
