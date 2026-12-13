import 'package:flutter_test/flutter_test.dart';

import 'package:sharedinbox/data/imap/imap_create_folder.dart';
import 'package:sharedinbox/data/imap/mailbox_path_codec.dart';

import 'fake_imap.dart' show SnoozeSpyImapClient, SpecialUseImapClient;

void main() {
  group('createImapFolder', () {
    test(
      'a role folder goes with its special-use attribute when the server '
      'advertises CREATE-SPECIAL-USE',
      () async {
        final client = SpecialUseImapClient();

        await createImapFolder(client, 'Archive', role: 'archive');

        expect(client.rawCommands, [r'CREATE "Archive" (USE (\Archive))']);
        expect(client.createdMailbox, isNull);
      },
    );

    test('keeps the imapTargetPath encoding: a non-ASCII parent and leaf',
        () async {
      final client = SpecialUseImapClient();

      await createImapFolder(
        client,
        imapTargetPath(client, 'Geschäft/Rückblick'),
        role: 'archive',
      );

      expect(client.rawCommands, [
        r'CREATE "Gesch&AOQ-ft/R&APw-ckblick" (USE (\Archive))',
      ]);
    });

    test('without the capability: a plain CREATE', () async {
      final client = SnoozeSpyImapClient();

      await createImapFolder(client, 'Archive', role: 'archive');

      expect(client.createdMailbox, 'Archive');
    });

    test('a folder without a special-use role: a plain CREATE', () async {
      final client = SpecialUseImapClient();

      await createImapFolder(client, 'Snoozed', role: 'snoozed');
      await createImapFolder(client, 'Projects');

      expect(client.rawCommands, isEmpty);
      expect(client.createdMailbox, 'Projects');
    });

    test('a server that refuses the USE form gets a plain CREATE', () async {
      final client = SpecialUseImapClient(refuseRaw: true);

      await createImapFolder(client, 'Archive', role: 'archive');

      expect(client.rawCommands, [r'CREATE "Archive" (USE (\Archive))']);
      expect(client.createdMailbox, 'Archive');
    });

    test('a lost connection is not hidden behind a plain CREATE', () async {
      final client = SpecialUseImapClient(refuseRaw: true)
        ..fakeConnected = false;

      await expectLater(
        createImapFolder(client, 'Archive', role: 'archive'),
        throwsA(anything),
      );
      expect(client.createdMailbox, isNull);
    });
  });
}
