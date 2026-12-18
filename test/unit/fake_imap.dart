import 'package:enough_mail/enough_mail.dart' as imap;
// ignore_for_file: implementation_imports
import 'package:enough_mail/src/private/imap/command.dart' show Command;
import 'package:enough_mail/src/private/imap/response_parser.dart'
    show ResponseParser;
import 'package:enough_mail/src/private/util/client_base.dart'
    show ConnectionInfo;

/// Minimal fake IMAP client used by connection_test_service_test.dart.
/// Only overrides what is strictly needed to avoid real network calls.
class FakeImapClient extends imap.ImapClient {
  FakeImapClient() : super();

  @override
  final imap.ImapServerInfo serverInfo = imap.ImapServerInfo(
    const ConnectionInfo('fake.host', 993, isSecure: true),
  )..capabilities = [];

  @override
  Future<dynamic> logout() async {}

  /// Fakes are "connected" unless a test says otherwise, so error handling
  /// that checks the connection (e.g. the pending-change flush) treats a
  /// thrown error as the error, not as a dropped connection.
  bool fakeConnected = true;

  @override
  bool get isConnected => fakeConnected;
}

/// Lets a fake server hand out a *stale* answer: [beforeAnswer] runs after
/// the answer to [command] is fixed and before the caller gets it, so a
/// local change made there lands while the reply is in flight (#1234).
/// Not re-entered: commands the hook itself causes are answered at once.
mixin StaleAnswerHook {
  Future<void> Function(String command)? beforeAnswer;
  bool _answering = false;

  Future<T> answerLate<T>(String command, T answer) async {
    final hook = beforeAnswer;
    if (hook == null || _answering) return answer;
    _answering = true;
    try {
      await hook(command);
    } finally {
      _answering = false;
    }
    return answer;
  }
}

/// [FakeImapClient] whose SELECT succeeds for any path, returning an empty
/// mailbox of that name — or throws [selectError] when one is given.
class SelectingFakeImapClient extends FakeImapClient with StubMailboxList {
  SelectingFakeImapClient({
    this.selectError,
    this.listedPaths = const ['INBOX'],
  });

  final Object? selectError;

  /// The folders LIST answers with (by default INBOX only: a SELECT error
  /// that reads like "no such folder" for any other path is confirmed).
  final List<String> listedPaths;

  /// How many LISTs were answered.
  int listCalls = 0;

  @override
  List<imap.Mailbox> get listedMailboxes {
    listCalls++;
    return [for (final p in listedPaths) fakeMailbox(p)];
  }

  @override
  Future<imap.Mailbox> selectMailboxByPath(
    String path, {
    bool enableCondStore = false,
    imap.QResyncParameters? qresync,
  }) async {
    if (selectError case final error?) throw error;
    return fakeMailbox(path);
  }
}

/// An empty, flagless mailbox at [path].
imap.Mailbox fakeMailbox(String path) => imap.Mailbox(
      encodedName: path,
      encodedPath: path,
      pathSeparator: '/',
      flags: [],
    );

/// Routes `UID STORE` and `UID MOVE` to [fakeStore] and [fakeMove], so a
/// fake implements them without restating enough_mail's signatures.
mixin StoreAndMove on imap.ImapClient {
  /// [action] is never null: enough_mail's `uidMarkSeen` & co. pass none and
  /// its own `_store` then sends an add, so that is what reaches the wire.
  Future<imap.StoreImapResult> fakeStore(
    imap.MessageSequence sequence,
    List<String> flags,
    imap.StoreAction action,
  );

  Future<imap.GenericImapResult> fakeMove(
    imap.MessageSequence sequence,
    String? targetMailboxPath,
  );

  @override
  Future<imap.StoreImapResult> uidStore(
    imap.MessageSequence sequence,
    List<String> flags, {
    imap.StoreAction? action,
    bool? silent,
    int? unchangedSinceModSequence,
  }) {
    // The fakes ignore UNCHANGEDSINCE: fail loudly once the app uses it.
    assert(unchangedSinceModSequence == null, 'UNCHANGEDSINCE not faked');
    return fakeStore(sequence, flags, action ?? imap.StoreAction.add);
  }

  @override
  Future<imap.GenericImapResult> uidMove(
    imap.MessageSequence sequence, {
    imap.Mailbox? targetMailbox,
    String? targetMailboxPath,
  }) {
    assert(targetMailbox == null, 'only targetMailboxPath is faked');
    return fakeMove(sequence, targetMailboxPath);
  }
}

/// Answers LIST with [listedMailboxes].
mixin StubMailboxList on imap.ImapClient {
  List<imap.Mailbox> get listedMailboxes;

  @override
  Future<List<imap.Mailbox>> listMailboxes({
    String path = '""',
    bool recursive = false,
    List<String>? mailboxPatterns,
    List<String>? selectionOptions,
    List<imap.ReturnOption>? returnOptions,
  }) async =>
      listedMailboxes;
}

/// Spy IMAP client that records snooze-related operations and succeeds silently.
class SnoozeSpyImapClient extends FakeImapClient
    with StubMailboxList, StoreAndMove {
  SnoozeSpyImapClient({
    this.copyUidValidity,
    this.copyUidSourceToTarget = const {},
    this.searchResults = const {},
    this.searchResultsByMailbox,
    this.onSearch,
    this.onUidMove,
    this.messageFlags,
    this.messagesMissing = false,
    this.messageHeaders = const {},
  });

  /// Per UID, the headers (name → value) a `UID FETCH` returns with the
  /// message.
  final Map<int, Map<String, String>> messageHeaders;

  /// Every `UID SEARCH` criteria, in call order.
  final List<String> searches = [];

  /// Every `UID FETCH`, as its UIDs joined by commas, in call order.
  final List<String> fetches = [];

  /// When non-null, the flags a `UID FETCH … FLAGS` reports for the message.
  final List<String>? messageFlags;

  /// When true, a `UID FETCH` finds no message: every UID asked for is gone
  /// (another client moved or expunged it). Otherwise each UID names a
  /// message, with [messageFlags] (none when null), unless a `uidMove`
  /// moved it out of the selected folder.
  final bool messagesMissing;

  /// Every `UID STORE` and `UID MOVE`, in call order, as
  /// `'store <add|remove|…> <uids> <flags>'` / `'move <mailbox>:<uids>-><target>'`.
  final List<String> calls = [];

  String? selectedMailbox;
  String? createdMailbox;
  String? movedToMailbox;
  String? lastSearchCriteria;

  /// The `encodedPath` of the box handed to the most recent RENAME / DELETE —
  /// i.e. exactly what enough_mail would write onto the wire. Lets tests assert
  /// the source folder is sent in modified UTF-7 rather than raw Unicode.
  String? renamedFromEncodedPath;
  String? renamedToName;
  String? deletedEncodedPath;

  /// When non-null, `uidMove` returns a `COPYUID` response code built from
  /// these mappings (sourceUid → destinationUid) for the moved sequence.
  final int? copyUidValidity;
  final Map<int, int> copyUidSourceToTarget;

  /// Maps a `UID SEARCH HEADER Message-ID …` search criteria (the literal
  /// IMAP atom incl. quotes) to the UIDs the fake should return.
  final Map<String, List<int>> searchResults;

  /// When non-null, replaces [searchResults]: the UIDs any search returns in
  /// the currently selected mailbox (keyed by path).
  final Map<String, List<int>>? searchResultsByMailbox;

  /// When non-null, replaces both maps above: the UIDs a search returns given
  /// the selected mailbox and the criteria, e.g. to model a server whose
  /// index only catches up on a later search.
  final List<int> Function(String? mailbox, String criteria)? onSearch;

  /// Called at the start of every `uidMove`, e.g. to race an Undo against an
  /// in-flight flush.
  final Future<void> Function()? onUidMove;

  /// Per folder, the UIDs a `uidMove` moved out of it: a later `UID FETCH`
  /// there finds none of them.
  final Map<String?, Set<int>> _movedOut = {};

  /// Every `uidMove` as `'<selected mailbox>:<uids>-><target>'`.
  final List<String> moves = [];

  @override
  Future<imap.Mailbox> selectMailboxByPath(
    String path, {
    bool enableCondStore = false,
    imap.QResyncParameters? qresync,
  }) async {
    selectedMailbox = path;
    selects.add(path);
    return fakeMailbox(path);
  }

  /// Every SELECT, in call order.
  final List<String> selects = [];

  @override
  Future<imap.Mailbox> createMailbox(String path) async {
    createdMailbox = path;
    return fakeMailbox(path);
  }

  @override
  Future<imap.Mailbox> renameMailbox(imap.Mailbox box, String newName) async {
    renamedFromEncodedPath = box.encodedPath;
    renamedToName = newName;
    return fakeMailbox(newName);
  }

  /// What `STATUS … (MESSAGES)` reports for any mailbox.
  int statusMessages = 0;

  @override
  Future<imap.Mailbox> statusMailbox(
    imap.Mailbox box,
    List<imap.StatusFlags> flags,
  ) async =>
      box..messagesExists = statusMessages;

  @override
  Future<imap.Mailbox> deleteMailbox(imap.Mailbox box) async {
    deletedEncodedPath = box.encodedPath;
    return box;
  }

  @override
  List<imap.Mailbox> get listedMailboxes => [fakeMailbox('INBOX')];

  @override
  Future<imap.StoreImapResult> fakeStore(
    imap.MessageSequence sequence,
    List<String> flags,
    imap.StoreAction action,
  ) async {
    calls.add(
      'store ${action.name} ${sequence.toList().join(',')} ${flags.join(' ')}',
    );
    // Every UID names a message here: the untagged FETCH a server sends for
    // each one it hit.
    return imap.StoreImapResult()
      ..changedMessages = [
        for (final uid in sequence.toList()) imap.MimeMessage()..uid = uid,
      ];
  }

  @override
  Future<imap.GenericImapResult> fakeMove(
    imap.MessageSequence sequence,
    String? targetMailboxPath,
  ) async {
    await onUidMove?.call();
    movedToMailbox = targetMailboxPath;
    if (targetMailboxPath != selectedMailbox) {
      (_movedOut[selectedMailbox] ??= {}).addAll(sequence.toList());
    }
    moves.add(
      '$selectedMailbox:${sequence.toList().join(',')}->$targetMailboxPath',
    );
    calls.add('move ${moves.last}');
    final result = imap.GenericImapResult();
    if (copyUidValidity != null && copyUidSourceToTarget.isNotEmpty) {
      // Only the UIDs actually moved appear in COPYUID, in matching order.
      final sources =
          sequence.toList().where(copyUidSourceToTarget.containsKey).toList();
      final mapped = sources.map((uid) => copyUidSourceToTarget[uid]!).toList();
      if (mapped.isNotEmpty) {
        final src = sources.join(',');
        final dst = mapped.join(',');
        result.responseCode = 'COPYUID $copyUidValidity $src $dst';
      }
    }
    return result;
  }

  @override
  Future<imap.SearchImapResult> uidSearchMessages({
    String searchCriteria = 'UNSEEN',
    List<imap.ReturnOption>? returnOptions,
    Duration? responseTimeout,
  }) async {
    lastSearchCriteria = searchCriteria;
    searches.add(searchCriteria);
    final hits = onSearch?.call(selectedMailbox, searchCriteria) ??
        (searchResultsByMailbox != null
            ? searchResultsByMailbox![selectedMailbox] ?? const <int>[]
            : searchResults[searchCriteria] ?? const <int>[]);
    final result = imap.SearchImapResult()
      ..matchingSequence = imap.MessageSequence.fromIds(hits, isUid: true);
    return result;
  }

  @override
  Future<imap.FetchImapResult> uidFetchMessages(
    imap.MessageSequence sequence,
    String? fetchContentDefinition, {
    int? changedSinceModSequence,
    Duration? responseTimeout,
  }) async {
    fetches.add(sequence.toList().join(','));
    if (messagesMissing) return const imap.FetchImapResult([], null);
    final gone = _movedOut[selectedMailbox] ?? const <int>{};
    return imap.FetchImapResult(
      [
        for (final uid in sequence.toList())
          if (!gone.contains(uid))
            imap.MimeMessage()
              ..uid = uid
              ..flags = [...?messageFlags]
              ..headers = switch (messageHeaders[uid]) {
                null => null,
                final h => [
                    for (final e in h.entries) imap.Header(e.key, e.value),
                  ],
              },
      ],
      null,
    );
  }
}

/// [SnoozeSpyImapClient] of a server that advertises CREATE-SPECIAL-USE
/// (RFC 6154), as Stalwart does: the raw commands enough_mail cannot send
/// itself (`CREATE … (USE (…))`) are recorded in [rawCommands] and answered
/// OK, or with a tagged `NO` when [refuseRaw].
class SpecialUseImapClient extends SnoozeSpyImapClient {
  SpecialUseImapClient({this.refuseRaw = false}) {
    serverInfo.capabilities = [const imap.Capability('CREATE-SPECIAL-USE')];
  }

  final bool refuseRaw;

  /// Every command sent through `sendCommand`, as written on the wire
  /// (without the tag).
  final List<String> rawCommands = [];

  @override
  Future<T> sendCommand<T>(
    Command command,
    ResponseParser<T> parser, {
    bool returnCompleter = true,
  }) async {
    rawCommands.add(command.commandText);
    if (refuseRaw) {
      throw imap.ImapException(this, 'NO [CANNOT] not supported here');
    }
    return true as T;
  }
}

/// Minimal fake SMTP client; only `quit` is exercised by ConnectionTestService.
class FakeSmtpClient extends imap.SmtpClient {
  FakeSmtpClient() : super('fake.host');

  @override
  Future<imap.SmtpResponse> quit() async => imap.SmtpResponse(const []);
}

/// Fake SMTP client whose `sendMessage` accepts the message (`250 OK`), or —
/// with [rejectWith] — fails it the way enough_mail does for a 4xx/5xx reply,
/// by throwing an [imap.SmtpException] carrying those response lines.
class ScriptedSmtpClient extends FakeSmtpClient {
  ScriptedSmtpClient({this.rejectWith});

  final List<String>? rejectWith;

  @override
  Future<imap.SmtpResponse> sendMessage(
    imap.MimeMessage message, {
    bool use8BitEncoding = false,
    imap.MailAddress? from,
    List<imap.MailAddress>? recipients,
  }) async {
    final reject = rejectWith;
    if (reject != null) {
      throw imap.SmtpException(this, imap.SmtpResponse(reject));
    }
    return imap.SmtpResponse(const ['250 OK']);
  }
}
