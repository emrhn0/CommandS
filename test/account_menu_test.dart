import 'package:commands/providers/app_state.dart';
import 'package:commands/services/password_vault.dart';
import 'package:commands/theme/app_theme.dart';
import 'package:commands/widgets/account_menu.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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
        home: const Scaffold(body: _Sidebar()),
      ),
    ));

    await tester.tap(find.byKey(const Key('account-button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('sync-sign-in')), findsOneWidget);
    expect(find.text('Sign in with Google'), findsOneWidget);
    expect(find.byKey(const Key('sync-sign-in-github')), findsOneWidget);
    expect(find.byKey(const Key('test-connections')), findsNothing);

    // A second click puts the connections back, and a third opens it again.
    await tester.tap(find.byKey(const Key('account-button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('sync-sign-in')), findsNothing);
    expect(find.byKey(const Key('test-connections')), findsOneWidget);
    await tester.tap(find.byKey(const Key('account-button')));
    await tester.pumpAndSettle();

    await tester.runAsync(() async {
      await tester.tap(find.byKey(const Key('sync-sign-in')));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    expect(find.text('user@example.com'), findsOneWidget);
    expect(find.byKey(const Key('sync-sign-out')), findsOneWidget);
    expect(find.byKey(const Key('sync-e2e')), findsOneWidget);
    expect(find.text('Signed in with Google'), findsOneWidget);

    // Signing out asks first; cancelling keeps the account.
    await tester.tap(find.byKey(const Key('sync-sign-out')));
    await tester.pumpAndSettle();
    expect(find.text('Sign out?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(app.sync!.signedIn, isTrue);

    await tester.tap(find.byKey(const Key('sync-sign-out')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sync-sign-out-confirm')));
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();
    expect(app.sync!.signedIn, isFalse);
    expect(find.byKey(const Key('sync-sign-in')), findsOneWidget);
  });

  testWidgets('copying the sync key says it was copied', (tester) async {
    String? clip;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') clip = (call.arguments as Map)['text'] as String;
      return null;
    });
    final app = AppState(syncBackend: FakeBackend(FakeServer()));
    await tester.runAsync(() => app.ready);
    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: app,
      child: MaterialApp(theme: AppTheme.dark(), home: const Scaffold(body: _Sidebar())),
    ));
    await tester.tap(find.byKey(const Key('account-button')));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const Key('sync-sign-in')));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const Key('sync-e2e')));
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('sync-key-text')), findsOneWidget);
    expect(find.text('Copied'), findsNothing);

    await tester.tap(find.byKey(const Key('sync-key-copy')));
    await tester.pump();
    expect(find.text('Copied'), findsOneWidget);
    expect(clip, isNotEmpty);
    await tester.pump(const Duration(seconds: 3));
    expect(find.text('Copied'), findsNothing);
  });

  testWidgets('the account card says GitHub when signed in with GitHub', (tester) async {
    final app = AppState(syncBackend: FakeBackend(FakeServer()));
    await tester.runAsync(() => app.ready);
    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: app,
      child: MaterialApp(
        theme: AppTheme.dark(),
        home: const Scaffold(body: _Sidebar()),
      ),
    ));
    await tester.tap(find.byKey(const Key('account-button')));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const Key('sync-sign-in-github')));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    expect(find.text('Signed in with GitHub'), findsOneWidget);
  });
}

/// The sidebar's part in this: the account card in place of the list while open.
class _Sidebar extends StatelessWidget {
  const _Sidebar();

  @override
  Widget build(BuildContext context) => Column(children: [
        Expanded(
          child: context.watch<AppState>().accountPanelOpen
              ? const SingleChildScrollView(child: AccountCard())
              : const Text('connections', key: Key('test-connections')),
        ),
        const AccountButton(),
      ]);
}
