import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import 'package:sharedinbox/core/models/email.dart';
import 'package:sharedinbox/ui/theme/spacing.dart';

final _timeFmt = DateFormat.Hm();
final _dateFmt = DateFormat('MMM d');
final _dateWithYearFmt = DateFormat('MMM d, y');
// Cache formatted dates by local calendar day to avoid repeated DateFormat.format calls.
// Only past days are cached: today shows a time, which differs per message.
final _formattedDates = <int, String>{};
int? _cachedForDay;

int _dayKey(DateTime dt) => dt.year * 10000 + dt.month * 100 + dt.day;

/// Clears the date cache so tests don't depend on each other's order.
@visibleForTesting
void resetThreadDateCache() {
  _formattedDates.clear();
  _cachedForDay = null;
}

/// The list date for a thread whose latest message is at [dt]: the time for
/// messages from today, "MMM d" for this year, and "MMM d, y" for older ones —
/// a bare "Oct 15" from a previous year read as this year.
@visibleForTesting
String formatThreadDate(DateTime dt, {DateTime? now}) {
  final local = dt.toLocal();
  final today = (now ?? DateTime.now()).toLocal();
  final todayKey = _dayKey(today);
  if (_cachedForDay != todayKey) {
    _formattedDates.clear();
    _cachedForDay = todayKey;
  }
  final key = _dayKey(local);
  if (key == todayKey) return _timeFmt.format(local);
  return _formattedDates[key] ??= local.year == today.year
      ? _dateFmt.format(local)
      : _dateWithYearFmt.format(local);
}

/// A list tile for an [EmailThread].
///
/// Used in inbox lists, combined inbox, and search result lists.
/// Pass a custom [leading] widget to support selection-mode checkboxes.
/// Pass [locationLabel] to show an extra subtitle line (e.g. account name or
/// "accountId • folder display path") — useful in cross-mailbox views.
/// Callers must pre-resolve the folder to a human-readable display path
/// before passing it here; rendering a raw `mailboxPath` would leak the opaque
/// JMAP server id (e.g. `"a"`) into the UI (#288).
class ThreadTile extends StatelessWidget {
  const ThreadTile({
    super.key,
    required this.thread,
    required this.onTap,
    this.leading,
    this.selected = false,
    this.onLongPress,
    this.locationLabel,
    this.folderLabel,
    this.onFolderTap,
  });

  final EmailThread thread;
  final VoidCallback onTap;
  final Widget? leading;
  final bool selected;
  final VoidCallback? onLongPress;

  /// When non-null, appended as an extra subtitle line in primary colour. When
  /// [folderLabel] is also given it becomes the leading part of that line
  /// (e.g. the account name), rendered as plain text before the folder.
  final String? locationLabel;

  /// When non-null, rendered after [locationLabel] as the folder part of the
  /// location line. Underlined and tappable when [onFolderTap] is set, letting
  /// search results focus/exclude that folder (#844).
  final String? folderLabel;

  /// Invoked when the user taps [folderLabel]. Null leaves the folder as plain
  /// (non-interactive) text.
  final VoidCallback? onFolderTap;

  @override
  Widget build(BuildContext context) {
    final senderNames = thread.participants.isEmpty
        ? '(unknown)'
        : thread.participants.map((a) => a.name ?? a.email).take(3).join(', ');

    return ListTile(
      leading: leading ??
          Icon(
            thread.hasUnread ? Icons.mail : Icons.mail_outline,
            color:
                thread.hasUnread ? Theme.of(context).colorScheme.primary : null,
          ),
      title: Row(
        children: [
          Expanded(
            child: Text(
              senderNames,
              style: thread.hasUnread
                  ? const TextStyle(fontWeight: FontWeight.bold)
                  : null,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (thread.messageCount > 1)
            Padding(
              padding: const EdgeInsets.only(left: AppSpacing.xs),
              child: Text(
                '[${thread.messageCount}]',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
        ],
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            thread.subject ?? '(no subject)',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: thread.hasUnread
                ? const TextStyle(fontWeight: FontWeight.bold)
                : null,
          ),
          if (thread.preview != null && thread.preview!.isNotEmpty)
            Text(
              thread.preview!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          if (locationLabel != null || folderLabel != null)
            _buildLocationLine(context),
        ],
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (thread.hasAttachment)
            const Icon(
              Icons.attach_file,
              size: AppIconSize.sm,
              semanticLabel: 'Has attachment',
            ),
          if (thread.hasAttachment && thread.isFlagged)
            const SizedBox(width: AppSpacing.xs),
          if (thread.isFlagged)
            const Icon(Icons.star, color: Colors.amber, size: AppIconSize.sm),
          const SizedBox(width: AppSpacing.xs),
          Text(
            formatThreadDate(thread.latestDate),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
      selected: selected,
      onTap: onTap,
      onLongPress: onLongPress,
    );
  }

  /// Builds the location subtitle line. A plain [locationLabel] renders as a
  /// single line; when [folderLabel] is present the account part and the
  /// folder part sit side by side, and the folder is underlined when
  /// [onFolderTap] is wired (#844). Then the whole line, account part and
  /// vertical padding included, is the tap target: the folder name alone was
  /// a few pixels high, so a tap meant for it opened the mail (#1473).
  Widget _buildLocationLine(BuildContext context) {
    final style = Theme.of(context).textTheme.bodySmall?.copyWith(
          color: Theme.of(context).colorScheme.primary,
        );
    if (folderLabel == null) {
      return Text(
        locationLabel!,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: style,
      );
    }
    final line = Row(
      children: [
        if (locationLabel != null)
          Flexible(
            child: Text(
              '$locationLabel • ',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style,
            ),
          ),
        Flexible(
          child: Text(
            folderLabel!,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: onFolderTap == null
                ? style
                : style?.copyWith(decoration: TextDecoration.underline),
          ),
        ),
      ],
    );
    final tap = onFolderTap;
    if (tap == null) return line;
    return InkWell(
      key: const ValueKey('thread-tile-folder'),
      onTap: tap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
        child: line,
      ),
    );
  }
}
