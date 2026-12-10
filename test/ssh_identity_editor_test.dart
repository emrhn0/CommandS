import 'dart:convert';

import 'package:commands/models/models.dart';
import 'package:commands/providers/app_state.dart';
import 'package:commands/services/password_vault.dart';
import 'package:commands/services/ssh_key_vault.dart';
import 'package:commands/theme/app_theme.dart';
import 'package:commands/widgets/credential_profiles.dart';
import 'package:commands/widgets/new_connection_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets(
    'saves a file identity on a connection and a vault identity on a profile',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        'commands.sshKey.key-1': jsonEncode({
          'name': 'KEY-01',
          'keyEnc': 'test-ciphertext',
        }),
      });
      PasswordVault.storeOverride = MemoryKeyStore();
      final app = AppState();
      await app.ready;
      addTearDown(app.dispose);
      final device = SavedConnection(
        name: 'DEVICE-01',
        host: '192.0.2.10',
        username: 'test-user',
      );
      await app.upsertConnection(device);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1100, 1000);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: app,
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Builder(
                builder: (context) => Column(
                  children: [
                    TextButton(
                      onPressed: () =>
                          showEditConnectionDialog(context, device),
                      child: const Text('Edit device'),
                    ),
                    TextButton(
                      onPressed: () => showCredentialProfileDialog(context),
                      child: const Text('Add profile'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      Future<void> tap(Finder target) async {
        await tester.ensureVisible(target);
        await tester.pump();
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      await tap(find.text('Edit device'));
      final identity = find.byKey(const Key('ssh-identity'));
      final enablePassword = find.byKey(const Key('enable-password-field'));
      final buttonOutline = find.descendant(of: identity, matching: find.byType(Material)).first;
      final fieldBounds = tester.getRect(enablePassword);
      final buttonBounds = tester.getRect(buttonOutline);
      expect(buttonBounds.width, closeTo(fieldBounds.width, 0.01));
      expect(buttonBounds.top, closeTo(fieldBounds.top, 0.01));
      expect(buttonBounds.bottom, closeTo(fieldBounds.bottom, 0.01));
      await tap(identity);
      await tap(find.byKey(const Key('ssh-key-source')));
      await tap(find.text('Private key file'));
      await tester.enterText(
        find.byKey(const Key('ssh-key-path')),
        '/fixtures/test identity',
      );
      await tester.enterText(
        find.byKey(const Key('ssh-key-passphrase')),
        'fixture passphrase',
      );
      await tap(find.byKey(const Key('ssh-key-save')));
      await tap(find.text('Save'));
      final saved = app.connections.single;
      expect(saved.sshIdentity?.path, '/fixtures/test identity');
      expect(
        await SshKeyVault.unlockPassphrase(saved.sshIdentity!),
        'fixture passphrase',
      );

      await tap(find.text('Add profile'));
      await tester.enterText(
        find.byKey(const Key('profile-name')),
        'PROFILE-01',
      );
      await tap(find.byKey(const Key('ssh-identity')));
      await tap(find.byKey(const Key('ssh-key-source')));
      await tap(find.text('From the key vault'));
      await tap(find.byKey(const Key('ssh-vault-key')));
      await tap(find.text('KEY-01'));
      await tap(find.byKey(const Key('ssh-key-save')));
      await tap(find.byKey(const Key('profile-save')));
      expect(app.credentialProfiles.single.sshIdentity?.vaultId, 'key-1');
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
