import 'package:commands/providers/app_state.dart';
import 'package:commands/services/password_vault.dart';
import 'package:commands/theme/app_theme.dart';
import 'package:commands/widgets/account_menu.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'sync_service_test.dart' show FakeBackend, FakeServer;

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    PasswordVault.storeOverride = MemoryKeyStore();
  });
  tearDown(() => PasswordVault.storeOverride = null);

  testWidgets('the account button opens sign-in, and shows the account once signed in', (tester) async {
    final app = AppState(syncBackend: FakeBackend(FakeServer()));
    await tester.runAsync(() => app.ready);
    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: app,
      child: MaterialApp(
        theme: AppTheme.dark(),
        home: const Scaffold(body: Align(alignment: Alignment.topRight, child: AccountButton())),
      ),
    ));

    await tester.tap(find.byKey(const Key('account-button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('sync-sign-in')), findsOneWidget);
    expect(find.text('Sign in with Google'), findsOneWidget);
    expect(find.byKey(const Key('sync-sign-in-github')), findsOneWidget);

    await tester.runAsync(() async {
      await tester.tap(find.byKey(const Key('sync-sign-in')));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    expect(find.text('user@example.com'), findsOneWidget);
    expect(find.byKey(const Key('sync-sign-out')), findsOneWidget);
    expect(find.byKey(const Key('sync-e2e')), findsOneWidget);
  });
}
