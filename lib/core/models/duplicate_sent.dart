import 'package:sharedinbox/core/models/mailbox.dart';

/// A second Sent folder of an account next to the server's own one: a
/// folder named like a Sent folder that has no role, while [sent] carries
/// the `sent` role (IMAP `\Sent` special-use, JMAP role). Older versions of
/// the app appended sent mail to a literal "Sent" folder (#918), so some
/// accounts have both; mail in [duplicate] is invisible to server features
/// that only look at the `\Sent` mailbox (e.g. Stalwart's trusted-reply
/// check).
typedef DuplicateSentFolders = ({Mailbox duplicate, Mailbox sent});

/// The leaf names (lower case) a Sent folder goes by. The same names the
/// folder listing maps to the `sent` role when the server gives none
/// (`MailboxRepositoryImpl._imapNameRole` / `_fallbackJmapRole`).
const sentFolderNames = {'sent', 'sent items', 'sent messages'};

/// How long "Not now" hides the merge prompt.
const duplicateSentPromptSnooze = Duration(days: 14);

/// The `promptAfter` "Don't ask again" stores: a date the prompt never
/// reaches. One nullable column covers all three answers this way (null =
/// ask, a date = ask from then on), with no second column to keep in step.
final duplicateSentNeverAsk = DateTime.utc(9999);

/// The user's answer to the merge prompt, except "Merge" itself.
enum DuplicateSentAnswer { notNow, never }

/// The `promptAfter` to store for [answer] given at [now].
DateTime duplicateSentPromptAfter(DuplicateSentAnswer answer, DateTime now) =>
    switch (answer) {
      DuplicateSentAnswer.notNow => now.add(duplicateSentPromptSnooze),
      DuplicateSentAnswer.never => duplicateSentNeverAsk,
    };

/// Whether the merge prompt may show at [now], given the stored
/// [promptAfter] (null: never answered).
bool shouldAskDuplicateSent(DateTime? promptAfter, DateTime now) =>
    promptAfter == null || !now.isBefore(promptAfter);

/// The second Sent folder of one account's [mailboxes] (as
/// `MailboxRepository.observeMailboxes` lists them) and the server's Sent
/// folder it duplicates, or null.
///
/// A duplicate is a folder on the server (not created offline, not an app
/// data folder) without a role whose leaf name is a Sent name
/// ([sentFolderNames], any case), at the top level or next to the Sent
/// folder: a user's own `Projects/Sent` is left alone. A folder with
/// subfolders is never offered, since merging it would have to delete
/// them. An empty duplicate is offered too: merging it only deletes it,
/// which still removes the confusing second folder.
///
/// With several candidates the first by display path is returned; once it
/// is merged the next one is offered.
DuplicateSentFolders? findDuplicateSentFolder(List<Mailbox> mailboxes) {
  final sent = mailboxes
      .where((m) => m.role == 'sent' && !m.isLocal && !m.isAppData)
      .firstOrNull;
  if (sent == null) return null;
  final candidates = mailboxes
      .where(
        (m) =>
            m.role == null &&
            !m.isLocal &&
            !m.isAppData &&
            m.path != sent.path &&
            sentFolderNames.contains(m.name.trim().toLowerCase()) &&
            (_parentOf(m).isEmpty || _parentOf(m) == _parentOf(sent)) &&
            !mailboxes.any((c) => c.path != m.path && _isChildOf(c, m)),
      )
      .toList()
    ..sort((a, b) => a.displayPath.compareTo(b.displayPath));
  final duplicate = candidates.firstOrNull;
  if (duplicate == null) return null;
  return (duplicate: duplicate, sent: sent);
}

/// The display path of [m]'s parent ('' at the top level): the display path
/// is the parent's, a separator, and the leaf name. Separator-agnostic, so
/// it works for IMAP (`/`, `.`) and JMAP alike.
String _parentOf(Mailbox m) {
  final cut = m.displayPath.length - m.name.length - 1;
  if (cut <= 0 || !m.displayPath.endsWith(m.name)) return '';
  return m.displayPath.substring(0, cut);
}

bool _isChildOf(Mailbox child, Mailbox parent) =>
    child.parentId == parent.path || _parentOf(child) == parent.displayPath;
