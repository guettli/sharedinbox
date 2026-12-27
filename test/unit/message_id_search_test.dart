import 'package:flutter_test/flutter_test.dart';
import 'package:sharedinbox/data/imap/message_id_search.dart';

import 'fake_imap.dart';

final _headerCriteria = RegExp(r'^HEADER (\S+) "(.*)"$');

/// A folder ([headers]: UID → header name in lower case → value) on a
/// server whose `SEARCH HEADER` works only when [headersIndexed] (Stalwart
/// 1.x without `indexEmailFields/headers` answers it with nothing).
SnoozeSpyImapClient _server(
  Map<int, Map<String, String>> headers, {
  required bool headersIndexed,
}) =>
    SnoozeSpyImapClient(
      messageHeaders: headers,
      onSearch: (_, criteria) {
        if (criteria == 'ALL') return headers.keys.toList();
        final m = _headerCriteria.firstMatch(criteria);
        if (m == null || !headersIndexed) return const [];
        final name = m.group(1)!.toLowerCase();
        return [
          for (final e in headers.entries)
            if (e.value[name] == m.group(2)) e.key,
        ];
      },
    );

void main() {
  final folder = {
    3: {'message-id': '<a@x>'},
    7: {'message-id': '<b@x>', 'x-note-id': 'n1'},
    9: {'message-id': '<c@x>'},
  };

  group('uidsByMessageId', () {
    test('finds the mail by SEARCH when headers are indexed', () async {
      final server = _server(folder, headersIndexed: true);
      expect(await uidsByMessageId(server, '<b@x>'), [7]);
      expect(server.fetches, isEmpty);
    });

    test('trusts an empty search once header search found the newest mail',
        () async {
      final server = _server(folder, headersIndexed: true);
      expect(await uidsByMessageId(server, 'gone@x'), isEmpty);
      // The probe read only the newest messages, no full scan.
      expect(server.fetches, ['9,7,3']);
      server.fetches.clear();
      // Verified once per connection.
      expect(await uidsByMessageId(server, 'other@x'), isEmpty);
      expect(server.fetches, isEmpty);
    });

    test('reads the headers when the server does not index them', () async {
      final server = _server(folder, headersIndexed: false);
      expect(await uidsByMessageId(server, 'b@x'), [7]);
      expect(await uidsByMessageId(server, '<c@x>'), [9]);
      expect(await uidsByMessageId(server, 'gone@x'), isEmpty);
    });

    test('an empty folder needs no probe', () async {
      final server = _server({}, headersIndexed: false);
      expect(await uidsByMessageId(server, 'a@x'), isEmpty);
      expect(server.fetches, isEmpty);
    });

    test('newest mails without a Message-ID: scans rather than trusts',
        () async {
      final server = _server(
        {
          1: {'message-id': '<a@x>'},
          2: {'subject': 'no id'},
        },
        headersIndexed: true,
      );
      // Probe finds <a@x> on 1 by search: trusted.
      expect(await uidsByMessageId(server, 'z@x'), isEmpty);
      final noIds = _server(
        {
          2: {'subject': 'no id'},
        },
        headersIndexed: true,
      );
      expect(await uidsByMessageId(noIds, 'z@x'), isEmpty);
      expect(noIds.fetches, ['2', '2']);
    });
  });

  group('uidsByHeader', () {
    test('finds an X- header without header indexing', () async {
      final server = _server(folder, headersIndexed: false);
      expect(await uidsByHeader(server, 'X-Note-Id', 'n1'), [7]);
      expect(await uidsByHeader(server, 'X-Note-Id', 'n2'), isEmpty);
    });

    test('uses SEARCH when headers are indexed', () async {
      final server = _server(folder, headersIndexed: true);
      expect(await uidsByHeader(server, 'X-Note-Id', 'n1'), [7]);
      expect(server.fetches, isEmpty);
    });
  });
}
