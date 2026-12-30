import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:enough_mail/enough_mail.dart' as imap;
import 'package:path/path.dart' as p;

import 'package:sharedinbox/core/models/draft.dart';
import 'package:sharedinbox/core/models/email.dart' as model;
import 'package:sharedinbox/core/models/outbox_message.dart';
import 'package:sharedinbox/core/net/server_unreachable_exception.dart';
import 'package:sharedinbox/core/repositories/outbox_repository.dart';
import 'package:sharedinbox/core/utils/attachment_files.dart';
import 'package:sharedinbox/core/utils/mail_header_encode.dart';
import 'package:sharedinbox/data/db/database.dart';
import 'package:sharedinbox/data/imap/header_mail_address.dart';
import 'package:sharedinbox/data/imap/reply_headers.dart';
import 'package:sharedinbox/data/storage/attachment_store.dart';

/// Backoff schedule (in seconds). Capped at the last entry — once `attempts`
/// exceeds the table length we wait this long between every further retry.
/// Short first retry so a brief network blip recovers fast, then back off so
/// a server outage doesn't generate noise.
const _backoffSeconds = [30, 120, 600, 3600];

class OutboxRepositoryImpl implements OutboxRepository {
  OutboxRepositoryImpl(
    this._db, {
    String appVersion = 'dev',
    AttachmentStore? attachmentStore,
    DateTime Function() clock = DateTime.now,
  })  : _appVersion = appVersion,
        _clock = clock,
        _files =
            attachmentStore ?? AttachmentStore.appSupport('outbox_attachments');

  /// The queued messages' own copies of their attachment files, one folder
  /// per row: whoever queued a message may delete its files right after
  /// (compose deletes its shrunk copies, a sent draft its folder), while the
  /// outbox still sends and retries from them.
  final AttachmentStore _files;

  final AppDatabase _db;

  /// App version stamped into the outgoing `User-Agent` header. Injected so
  /// the data layer never reaches for the `package_info_plus` platform plugin
  /// (production wires the real value in `di.dart`; tests pass a literal).
  final String _appVersion;

  /// Wall clock for selecting due rows and stamping the next attempt. Tests
  /// inject one that moves while a send is in flight.
  final DateTime Function() _clock;

  /// Per-account tail of the in-flight flush chain. Serialises [flush] calls
  /// for the same account so a UI-initiated send and the background sync loop
  /// never select and transmit the same outbox row concurrently (#755).
  final Map<String, Future<void>> _flushChain = {};

  /// Flushes per account that run or wait in [_flushChain].
  final Map<String, int> _busy = {};

  /// Per account, the flush a `skipIfBusy` call asked for while the account
  /// was busy; run once the busy flushes ended.
  final Map<String, Future<int> Function()> _followUp = {};

  /// Ids of rows someone holds right now: [flush] while it hands a row to
  /// the sender, [takeForEdit] while it moves a row into a draft. Claiming is
  /// synchronous, so the two never both get the same row — an edited message
  /// is never also sent, and a message being sent is never also turned into
  /// a draft (which would send it twice).
  ///
  /// In memory, so it only covers flushes of this one instance: the outbox
  /// is flushed only by the main isolate (the sync loop and Send/Retry via
  /// `sendNow`, all through the app-wide provider); the WorkManager isolate
  /// in `background_sync.dart` never flushes it.
  final Set<int> _claimed = {};

  @override
  Future<int> enqueue(String accountId, model.EmailDraft draft) async {
    final builder = _buildMime(draft, _appVersion);
    final mime = builder.buildMimeMessage().renderMessage();
    final mimeBase64 = base64.encode(utf8.encode(mime));
    final envelope = jsonEncode({
      'from': draft.from.toJson(),
      'to': draft.to.map((a) => a.toJson()).toList(),
      'cc': draft.cc.map((a) => a.toJson()).toList(),
      if (draft.bcc.isNotEmpty)
        'bcc': draft.bcc.map((a) => a.toJson()).toList(),
      'subject': draft.subject,
      'body': draft.body,
      if (draft.messageId != null) 'messageId': draft.messageId,
      // The send path rebuilds the message from this envelope, so the reply
      // headers have to survive here too, not only in the stored MIME.
      if (draft.inReplyTo != null) 'inReplyTo': draft.inReplyTo,
      if (draft.references.isNotEmpty) 'references': draft.references,
    });
    final paths = draft.attachmentFilePaths;
    // One transaction: a row is never seen (and sent) before it refers to
    // its own copies. The row is written before its folder, as the store
    // requires.
    return _db.transaction(() async {
      final id = await _db.into(_db.outbox).insert(
            OutboxCompanion.insert(
              accountId: accountId,
              mimeBase64: mimeBase64,
              envelopeJson: envelope,
              attachmentsJson: Value(jsonEncode(paths)),
              createdAt: _clock(),
            ),
          );
      // A file that is already gone keeps its path: the send then fails
      // with "Attachment file no longer exists" instead of going out
      // without it.
      var anyFile = false;
      for (final path in paths) {
        if (await File(path).exists()) anyFile = true;
      }
      if (!anyFile) return id;
      try {
        final kept = await _files.keep(id, [
          for (final path in paths)
            DraftAttachment(
              path: path,
              filename: p.basename(path),
              contentType: guessAttachmentType(path),
              size: 0,
            ),
        ]);
        await (_db.update(_db.outbox)..where((t) => t.id.equals(id))).write(
          OutboxCompanion(
            attachmentsJson: Value(jsonEncode([for (final a in kept) a.path])),
          ),
        );
      } catch (_) {
        // The row is rolled back; do not leave its copies behind.
        await _files.delete(id);
        rethrow;
      }
      return id;
    });
  }

  @override
  Future<int> flush(
    String accountId,
    Future<void> Function(OutboxJob job) sender, {
    DateTime? now,
    OutboxFlushObserver? observer,
    bool skipIfBusy = false,
    int? firstRowId,
  }) {
    if (skipIfBusy && (_busy[accountId] ?? 0) > 0) {
      _followUp[accountId] = () => flush(
            accountId,
            sender,
            now: now,
            observer: observer,
            firstRowId: firstRowId,
          );
      return Future.value(0);
    }
    _busy[accountId] = (_busy[accountId] ?? 0) + 1;
    // Serialise flushes per account so a UI-initiated send (via
    // EmailRepository.sendNow) and the background sync loop's flush can never
    // both select and transmit the same row — which would deliver the message
    // twice (#755). Chained-completer mutex: each call waits on the previous
    // flush for the same account before selecting eligible rows.
    final previous = _flushChain[accountId] ?? Future<void>.value();
    final result = previous.then(
      (_) => _flushLocked(
        accountId,
        sender,
        now: now,
        observer: observer,
        firstRowId: firstRowId,
      ),
    );
    // The stored chain link must never reject, or a single failed flush would
    // wedge every later flush for the account; swallow errors on it (the real
    // error still propagates through [result] to this caller).
    _flushChain[accountId] = result.then((_) {}, onError: (_) {}).whenComplete(
          () => _flushEnded(accountId),
        );
    return result;
  }

  void _flushEnded(String accountId) {
    final left = (_busy[accountId] ?? 1) - 1;
    if (left > 0) {
      _busy[accountId] = left;
      return;
    }
    _busy.remove(accountId);
    final followUp = _followUp.remove(accountId);
    if (followUp == null) return;
    // Its errors went to nobody before either: the skipped caller got 0.
    unawaited(followUp().then((_) {}, onError: (_) {}));
  }

  Future<int> _flushLocked(
    String accountId,
    Future<void> Function(OutboxJob job) sender, {
    DateTime? now,
    OutboxFlushObserver? observer,
    int? firstRowId,
  }) async {
    final at = now ?? _clock();
    final rows = await (_db.select(_db.outbox)
          ..where(
            (t) => t.accountId.equals(accountId) & t.status.equals('pending'),
          )
          ..orderBy(_queueOrder))
        .get();
    // Rows whose next attempt time is null or has passed go first, oldest
    // first. Once one of them got through, the link works: rows still
    // waiting out their backoff go right after, instead of up to their whole
    // backoff later (e.g. the server was down while the device stayed
    // online, so no reconnect reset the backoff). The first of those that
    // fails again stops that, so a message that keeps failing never holds
    // up a fresh send for more than this one attempt.
    bool due(OutboxRow r) =>
        r.nextAttemptAt == null || !r.nextAttemptAt!.isAfter(at);
    final dueRows = rows.where(due).toList();
    if (dueRows.isEmpty) return 0;
    final first = dueRows.indexWhere((r) => r.id == firstRowId);
    if (first > 0) dueRows.insert(0, dueRows.removeAt(first));

    // The backoff counts from when the attempt failed, not from when the
    // flush started: a send that hung until its 50 s timeout was otherwise
    // rescheduled 30 s after the start, i.e. 20 s in the past (#1331). A
    // caller that pins [now] keeps one fixed clock for the whole flush.
    final failedAt = now == null ? _clock : () => at;
    Future<_SendOutcome> send(OutboxRow selected) async {
      // Taken for edit right now: skip it, it is about to leave the outbox.
      if (!_claimed.add(selected.id)) return _SendOutcome.skipped;
      try {
        return await _sendRow(selected.id, sender, failedAt, observer);
      } finally {
        _claimed.remove(selected.id);
      }
    }

    var sent = 0;
    for (final row in dueRows) {
      final outcome = await send(row);
      if (outcome == _SendOutcome.sent) sent++;
      // The server could not be reached at all: every further row would
      // wait out the same connect retries (about a minute each on a dead
      // path) before the sync cycle that runs this flush gets to its
      // folders. The rest stay queued, untouched, for the next flush.
      if (outcome == _SendOutcome.unreachable) return sent;
    }
    if (sent == 0) return 0;
    for (final row in rows.where((r) => !due(r))) {
      if (await send(row) != _SendOutcome.sent) break;
      sent++;
    }
    return sent;
  }

  /// Sends the outbox row [id] if it is still queued. The caller holds the
  /// claim on [id].
  Future<_SendOutcome> _sendRow(
    int id,
    Future<void> Function(OutboxJob job) sender,
    DateTime Function() failedAt,
    OutboxFlushObserver? observer,
  ) async {
    // Re-read under the claim: the batch was selected before earlier rows
    // were sent, and a row taken for edit (or discarded) since then must not
    // go out anyway.
    final row = await (_db.select(_db.outbox)..where((t) => t.id.equals(id)))
        .getSingleOrNull();
    if (row == null || row.status != 'pending') return _SendOutcome.skipped;
    final job = _jobFromRow(row);
    _safeNotify(() => observer?.onAttempt?.call(job));
    try {
      await sender(job);
      await (_db.delete(_db.outbox)..where((t) => t.id.equals(row.id))).go();
      await _deleteFilesOf(row);
      _safeNotify(() => observer?.onOk?.call(job));
      return _SendOutcome.sent;
    } on PermanentSendException catch (e) {
      await (_db.update(_db.outbox)..where((t) => t.id.equals(row.id))).write(
        OutboxCompanion(
          status: const Value('failed'),
          lastError: Value(e.message),
          attempts: Value(row.attempts + 1),
        ),
      );
      _safeNotify(() => observer?.onPermanent?.call(job, e));
    } catch (e, stack) {
      final attempts = row.attempts + 1;
      final delaySec =
          _backoffSeconds[(attempts - 1).clamp(0, _backoffSeconds.length - 1)];
      final nextAttemptAt = failedAt().add(Duration(seconds: delaySec));
      await (_db.update(_db.outbox)..where((t) => t.id.equals(row.id))).write(
        OutboxCompanion(
          attempts: Value(attempts),
          lastError: Value(e.toString()),
          nextAttemptAt: Value(nextAttemptAt),
        ),
      );
      _safeNotify(
        () => observer?.onTransient?.call(job, e, stack, nextAttemptAt),
      );
      if (e is ServerUnreachableException) return _SendOutcome.unreachable;
    }
    return _SendOutcome.failed;
  }

  @override
  Future<T?> takeForEdit<T>(
    int id,
    Future<T> Function(OutboxJob job) handOff,
  ) async {
    if (!_claimed.add(id)) throw OutboxRowInFlightException(id);
    try {
      // One transaction: if [handOff] (saving the draft) fails, the row stays
      // queued, so the message is never lost in between.
      final taken = await _db.transaction(() async {
        final row = await (_db.select(_db.outbox)
              ..where((t) => t.id.equals(id)))
            .getSingleOrNull();
        if (row == null) return null;
        final result = await handOff(_jobFromRow(row));
        await (_db.delete(_db.outbox)..where((t) => t.id.equals(id))).go();
        return (row: row, result: result);
      });
      if (taken == null) return null;
      // Only once the row is gone for good: [handOff] copied the files.
      await _deleteFilesOf(taken.row);
      return taken.result;
    } finally {
      _claimed.remove(id);
    }
  }

  // Observer hooks are best-effort — a buggy callback (e.g. a logger that
  // fell over) must never turn a successful send into a stuck queue row.
  void _safeNotify(void Function() fn) {
    try {
      fn();
    } catch (_) {}
  }

  @override
  Stream<List<OutboxMessage>> observeOutbox(String accountId) =>
      _watchQueued((t) => t.accountId.equals(accountId));

  @override
  Stream<List<OutboxMessage>> observeAllOutbox() => _watchQueued(null);

  /// The outbox rows matching [where] (all when null) in queue order.
  Stream<List<OutboxMessage>> _watchQueued(
    Expression<bool> Function($OutboxTable t)? where,
  ) {
    final query = _db.select(_db.outbox)..orderBy(_queueOrder);
    if (where != null) query.where(where);
    return query.watch().map((rows) => rows.map(_rowToMessage).toList());
  }

  @override
  Future<void> retry(int id) async {
    await (_db.update(_db.outbox)..where((t) => t.id.equals(id))).write(
      const OutboxCompanion(
        attempts: Value(0),
        lastError: Value(null),
        nextAttemptAt: Value(null),
        status: Value('pending'),
      ),
    );
  }

  @override
  Future<int> resetPendingBackoff() async {
    return (_db.update(_db.outbox)
          ..where(
            (t) => t.status.equals('pending') & t.nextAttemptAt.isNotNull(),
          ))
        .write(const OutboxCompanion(nextAttemptAt: Value(null)));
  }

  @override
  Future<void> discard(int id) async {
    final row = await (_db.select(_db.outbox)..where((t) => t.id.equals(id)))
        .getSingleOrNull();
    await (_db.delete(_db.outbox)..where((t) => t.id.equals(id))).go();
    if (row != null) await _deleteFilesOf(row);
  }

  /// Deletes the attachment copies of [row] once it left the outbox. Never
  /// fails the caller; a leftover folder goes with the next
  /// [deleteOrphanedAttachments].
  Future<void> _deleteFilesOf(OutboxRow row) async {
    if (row.attachmentsJson == '[]') return;
    await _files.delete(row.id);
  }

  @override
  Future<void> deleteOrphanedAttachments() async {
    try {
      await _files.deleteOrphans(() async {
        final rows = await _db.select(_db.outbox).get();
        return {for (final r in rows) r.id};
      });
    } catch (_) {
      // Retried at the next start.
    }
  }
}

List<model.EmailAddress> _decodeAddresses(Object? list) => [
      for (final e in list as List<dynamic>? ?? const [])
        model.EmailAddress.fromJson(e as Map<String, dynamic>),
    ];

List<String> _decodeEmails(Object? list) => [
      for (final e in list as List<dynamic>? ?? const [])
        (e as Map<String, dynamic>)['email'] as String,
    ];

model.EmailDraft _decodeEnvelope(String envelopeJson, String attachmentsJson) {
  final env = jsonDecode(envelopeJson) as Map<String, dynamic>;
  final atts = jsonDecode(attachmentsJson) as List<dynamic>;
  return model.EmailDraft(
    from: model.EmailAddress.fromJson(env['from'] as Map<String, dynamic>),
    to: _decodeAddresses(env['to']),
    cc: _decodeAddresses(env['cc']),
    // Absent in rows queued before Bcc existed (#1126).
    bcc: _decodeAddresses(env['bcc']),
    subject: env['subject'] as String? ?? '',
    body: env['body'] as String? ?? '',
    attachmentFilePaths: atts.cast<String>(),
    messageId: env['messageId'] as String?,
    inReplyTo: env['inReplyTo'] as String?,
    references:
        (env['references'] as List<dynamic>? ?? const []).cast<String>(),
  );
}

OutboxJob _jobFromRow(OutboxRow row) => OutboxJob(
      id: row.id,
      accountId: row.accountId,
      draft: _decodeEnvelope(row.envelopeJson, row.attachmentsJson),
      mimeBytes: base64.decode(row.mimeBase64),
      attempts: row.attempts,
      createdAt: row.createdAt,
    );

OutboxMessage _rowToMessage(OutboxRow row) {
  final env = jsonDecode(row.envelopeJson) as Map<String, dynamic>;
  return OutboxMessage(
    id: row.id,
    accountId: row.accountId,
    subject: env['subject'] as String? ?? '',
    to: _decodeEmails(env['to']),
    cc: _decodeEmails(env['cc']),
    bcc: _decodeEmails(env['bcc']),
    createdAt: row.createdAt,
    attempts: row.attempts,
    lastError: row.lastError,
    nextAttemptAt: row.nextAttemptAt,
    status: row.status,
  );
}

imap.MessageBuilder _buildMime(model.EmailDraft draft, String appVersion) {
  final builder = imap.MessageBuilder()
    ..from = [HeaderMailAddress(draft.from.name, draft.from.email)]
    ..to = draft.to.map((a) => HeaderMailAddress(a.name, a.email)).toList()
    ..cc = draft.cc.map((a) => HeaderMailAddress(a.name, a.email)).toList()
    // No Bcc here: see OutboxJob.mimeBytes. The envelope JSON carries it.
    ..subject = encodeUnstructuredHeader(draft.subject)
    ..subjectEncoding = imap.HeaderEncoding.none
    ..messageId = draft.messageId
    ..text = draft.body
    ..addHeader('User-Agent', 'sharedinbox/$appVersion');
  addReplyHeaders(builder, draft);
  return builder;
}

/// Oldest first. createdAt may have whole-second precision: id breaks the
/// tie.
final _queueOrder = <OrderClauseGenerator<$OutboxTable>>[
  (t) => OrderingTerm.asc(t.createdAt),
  (t) => OrderingTerm.asc(t.id),
];

/// What one attempt at a queued row came to.
enum _SendOutcome {
  sent,

  /// Not attempted: taken for edit, discarded or no longer pending.
  skipped,

  failed,

  /// Failed because the mail server could not be reached at all
  /// ([ServerUnreachableException]).
  unreachable,
}
