import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sharedinbox/core/import/csv_cards.dart';
import 'package:sharedinbox/core/import/import_ids.dart';

void main() {
  group('parseCsv', () {
    test('quotes, "" escapes, commas and line breaks inside quotes', () {
      expect(
        parseCsv('a,"b, c","say ""hi"""\r\n"x\ny","1\r\n2",\n'),
        [
          ['a', 'b, c', 'say "hi"'],
          ['x\ny', '1\r\n2', ''],
        ],
      );
    });

    test('a BOM is dropped; \\n and \\r\\n end rows; no trailing empty row',
        () {
      expect(parseCsv('﻿a,b\nc,d\r\ne,f'), [
        ['a', 'b'],
        ['c', 'd'],
        ['e', 'f'],
      ]);
      expect(parseCsv(''), isEmpty);
    });

    test('detectCsvDelimiter: the one every line has as often', () {
      // Excel (German): the comma is text, the semicolon separates.
      expect(detectCsvDelimiter('Apfel, rot;apple\nHund;dog\n'), ';');
      expect(detectCsvDelimiter('Ja, nein, vielleicht;yes\nHund;dog'), ';');
      // A tie on one line: a semicolon is rarer in text than a comma.
      expect(detectCsvDelimiter('a;b,c\n'), ';');
      expect(detectCsvDelimiter('a\tb, c\r\nd\te\r\n'), '\t');
      // A comma file with a semicolon in some text stays a comma file.
      expect(detectCsvDelimiter('a;x,b\nc,d\ne,f\n'), ',');
      // Quotes hide separators and line breaks, also across lines.
      expect(detectCsvDelimiter('"x;y\nz;w",b\nc,d\n'), ',');
      expect(detectCsvDelimiter('\uFEFFfront;back\nHallo;hello\n'), ';');
      // Nothing consistent: the most in the first line, else a comma.
      expect(detectCsvDelimiter('a;b;c\nx;y\n'), ';');
      expect(detectCsvDelimiter('just a front\nanother\n'), ',');
      expect(detectCsvDelimiter(''), ',');
    });
  });

  group('parseCsvCards', () {
    test('the fixture: header, quotes, UTF-8, default deck, empty front', () {
      final csv = parseCsvCards(
        File('test/fixtures/cards.csv').readAsStringSync(),
      );
      final byFront = {for (final c in csv.cards) c.content.front: c};
      expect(byFront.keys, [
        'Hallo',
        'Apfel, rot',
        'Zitat',
        'zwei\nZeilen',
        'Über',
        '日本',
        'Tschüss',
      ]);
      expect(byFront['Hallo']!.content.back, 'hello');
      expect(byFront['Hallo']!.content.tags, ['greeting']);
      expect(byFront['Hallo']!.deckName, 'German');
      expect(byFront['Apfel, rot']!.content.back, 'apple, red');
      expect(byFront['Apfel, rot']!.content.tags, ['fruit', 'food']);
      expect(byFront['Zitat']!.content.back, 'He said "hi"');
      expect(byFront['Zitat']!.content.tags, isEmpty);
      expect(byFront['Zitat']!.deckName, defaultDeck);
      expect(byFront['zwei\nZeilen']!.content.back, 'two\r\nlines');
      expect(byFront['Über']!.deckName, 'Deutsch::Präpositionen');
      expect(byFront['日本']!.content.back, 'Japan 🗾');
      expect(byFront['日本']!.content.tags, ['cjk', 'emoji']);
      expect(csv.skippedEmpty, 1);
    });

    test('the cardId is a stable hash of deck and front', () {
      final a = parseCsvCards('Hallo,hello,,German\n').cards.single;
      final b = parseCsvCards('Hallo,hi,x,German\n').cards.single;
      final other = parseCsvCards('Hallo,hello,,Dutch\n').cards.single;
      expect(a.cardId, csvCardId('German', 'Hallo'));
      expect(a.cardId, hasLength(22));
      expect(b.cardId, a.cardId);
      expect(other.cardId, isNot(a.cardId));
    });

    test('a semicolon or tab separator is detected (Excel, German)', () {
      for (final sep in [';', '\t']) {
        final cards = parseCsvCards(
          'front${sep}back${sep}tags${sep}deck\n'
          'Apfel, rot$sep"apple; red"${sep}fruit${sep}German\n',
        ).cards;
        expect(cards.single.content.front, 'Apfel, rot', reason: sep);
        expect(cards.single.content.back, 'apple; red', reason: sep);
        expect(cards.single.content.tags, ['fruit'], reason: sep);
        expect(cards.single.deckName, 'German', reason: sep);
      }
    });

    test('without a header the first row is a card', () {
      final cards = parseCsvCards('Front side,Back\n').cards;
      expect(cards.single.content.front, 'Front side');
    });
  });
}
