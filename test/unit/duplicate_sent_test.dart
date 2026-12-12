import 'package:flutter_test/flutter_test.dart';

import 'package:sharedinbox/core/models/duplicate_sent.dart';
import 'package:sharedinbox/core/models/mailbox.dart';

Mailbox _box(
  String path, {
  String? role,
  int total = 0,
  String? name,
  String? displayPath,
  String? parentId,
  bool isLocal = false,
  bool isAppData = false,
}) =>
    Mailbox(
      id: 'acc-1:$path',
      accountId: 'acc-1',
      path: path,
      name: name ?? path.split('/').last,
      displayPath: displayPath,
      parentId: parentId,
      unreadCount: 0,
      totalCount: total,
      role: role,
      isLocal: isLocal,
      isAppData: isAppData,
    );

void main() {
  group('findDuplicateSentFolder', () {
    final sentItems = _box('Sent Items', role: 'sent', total: 199);

    test('finds a plain "Sent" next to the flagged "Sent Items"', () {
      final plain = _box('Sent', total: 298);
      final found = findDuplicateSentFolder([
        _box('INBOX', role: 'inbox'),
        plain,
        sentItems,
      ]);
      expect(found?.duplicate.path, 'Sent');
      expect(found?.sent.path, 'Sent Items');
    });

    test('matches the Sent names in any case', () {
      for (final name in ['SENT', 'sent messages', 'Sent Items']) {
        final found = findDuplicateSentFolder([
          _box(name),
          _box('Gesendet', role: 'sent'),
        ]);
        expect(found?.duplicate.name, name);
      }
    });

    test('offers an empty duplicate too (merging it only deletes it)', () {
      expect(
        findDuplicateSentFolder([_box('Sent'), sentItems])?.duplicate.path,
        'Sent',
      );
    });

    test('none without a Sent folder carrying the role', () {
      expect(
        findDuplicateSentFolder([_box('Sent'), _box('Sent Items')]),
        isNull,
      );
    });

    test('none when the only Sent-named folder is the server one', () {
      expect(findDuplicateSentFolder([sentItems]), isNull);
    });

    test('ignores a folder with a role, a local one, app data, other names',
        () {
      expect(
        findDuplicateSentFolder([
          sentItems,
          _box('Sent', role: 'archive'),
          _box('Sent Messages', isLocal: true),
          _box('sent messages', isAppData: true),
          _box('Sent Old'),
        ]),
        isNull,
      );
    });

    test('ignores a duplicate with subfolders (IMAP and JMAP)', () {
      expect(
        findDuplicateSentFolder([sentItems, _box('Sent'), _box('Sent/2024')]),
        isNull,
      );
      expect(
        findDuplicateSentFolder([
          _box('b', role: 'sent', name: 'Sent Items'),
          _box('c', name: 'Sent'),
          _box('d', name: '2024', displayPath: 'Sent/2024', parentId: 'c'),
        ]),
        isNull,
      );
    });

    test("leaves a user's own nested Sent folder alone", () {
      expect(
        findDuplicateSentFolder([sentItems, _box('Projects/Sent')]),
        isNull,
      );
    });

    test('finds one next to a nested Sent folder (INBOX.Sent)', () {
      final found = findDuplicateSentFolder([
        _box('INBOX.Sent Items', name: 'Sent Items', role: 'sent'),
        _box('INBOX.Sent', name: 'Sent'),
      ]);
      expect(found?.duplicate.path, 'INBOX.Sent');
    });

    test('works on JMAP ids (path is opaque)', () {
      final found = findDuplicateSentFolder([
        _box('a', name: 'Inbox', role: 'inbox'),
        _box('b', name: 'Sent Items', role: 'sent'),
        _box('c', name: 'Sent', total: 3),
      ]);
      expect(found?.duplicate.path, 'c');
      expect(found?.sent.path, 'b');
    });
  });

  group('duplicate Sent prompt state', () {
    final now = DateTime.utc(2026, 12, 12, 10);

    test('asks when never answered', () {
      expect(shouldAskDuplicateSent(null, now), isTrue);
    });

    test('"Not now" hides it for 14 days, then asks again', () {
      final after = duplicateSentPromptAfter(DuplicateSentAnswer.notNow, now);
      expect(after, now.add(const Duration(days: 14)));
      expect(shouldAskDuplicateSent(after, now), isFalse);
      expect(
        shouldAskDuplicateSent(
          after,
          now.add(const Duration(days: 13, hours: 23)),
        ),
        isFalse,
      );
      expect(
        shouldAskDuplicateSent(after, now.add(const Duration(days: 14))),
        isTrue,
      );
    });

    test('"Don\'t ask again" never asks', () {
      final after = duplicateSentPromptAfter(DuplicateSentAnswer.never, now);
      expect(shouldAskDuplicateSent(after, now), isFalse);
      expect(
        shouldAskDuplicateSent(after, DateTime.utc(3000)),
        isFalse,
      );
    });
  });
}
