import 'package:flutter_test/flutter_test.dart';

import 'package:sharedinbox/data/jmap/jmap_headers.dart';

void main() {
  group('jmapListUnsubscribe', () {
    test('asks for a form RFC 8621 allows for List-Unsubscribe (#1454)', () {
      // Only Raw and URLs are allowed; Stalwart 1.x rejects asText.
      expect(
        jmapListUnsubscribeProperty,
        anyOf(endsWith(':asRaw'), endsWith(':asURLs')),
      );
    });

    test('unfolds and trims the raw value', () {
      expect(
        jmapListUnsubscribe({
          jmapListUnsubscribeProperty:
              ' <https://example.com/u>,\r\n <mailto:unsub@example.com>\r\n',
        }),
        '<https://example.com/u>, <mailto:unsub@example.com>',
      );
    });

    test('null when absent or blank', () {
      expect(jmapListUnsubscribe({}), isNull);
      expect(jmapListUnsubscribe({jmapListUnsubscribeProperty: null}), isNull);
      expect(jmapListUnsubscribe({jmapListUnsubscribeProperty: ' '}), isNull);
    });
  });
}
