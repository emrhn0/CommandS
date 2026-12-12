import 'dart:convert';

import 'package:commands/models/models.dart';
import 'package:commands/providers/app_state.dart';
import 'package:commands/services/app_commands.dart';
import 'package:commands/services/mcp_server.dart';
import 'package:commands/services/password_vault.dart';
import 'package:commands/services/sync/settings_sync.dart';
import 'package:commands/services/sync/sync_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'sync_service_test.dart' show FakeBackend, FakeServer;

// Example data only: documentation addresses and placeholder names.

/// A computer: what it has stored, kept between starts of the app.
class _Computer {

  Map<String, Object> stored = {};

  Future<void> run(FakeServer server, Future<void> Function(AppState app, AppMcpGateway mcp) use) async {
    SharedPreferences.setMockInitialValues(stored);
    final app = AppState(syncBackend: FakeBackend(server, signedInAs: 'user-1'));
    final mcp = AppMcpGateway(app);
    app.onSettingsSynced = mcp.load;
    await app.ready;
    await mcp.load();
    await app.sync!.sync();
    await use(app, mcp);
    await app.sync!.sync();
    await app.sync!.flush();
    final prefs = await SharedPreferences.getInstance();
    stored = {for (final k in prefs.getKeys()) k: prefs.get(k)!};
    app.sync!.dispose();
    app.dispose();
  }
}

SavedConnection _conn(String id) => SavedConnection(id: id, name: 'DEVICE-$id', host: '192.0.2.10', username: 'user');

const _themeText = '{"name":"EXAMPLE","type":"dark"}';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeServer server;
  late _Computer a, b;

  setUp(() {
    server = FakeServer();
    a = _Computer();
    b = _Computer();
    PasswordVault.storeOverride = MemoryKeyStore();
  });
  tearDown(() => PasswordVault.storeOverride = null);

  Iterable<String> sent() =>
      [for (final r in server.rowsOf('_').values) if (r.kind == 'setting') r.payload];

  test('settings, MCP access and starred connections are the same on the other computer', () async {
    await a.run(server, (app, mcp) async {
      await app.upsertConnection(_conn('c1'));
      await app.upsertConnection(_conn('c2'));
      await app.selectTheme('builtin:nord');
      await app.setTerminalFont(family: 'Hack', size: 16);
      await app.setHighlightKeywords(false);
      await app.setCommandHotkey(AppCommandId.toggleSidebar, null);
      await app.toggleFavorite('c2');
      await mcp.setAllowed('c1', true);
      await mcp.setCommandMode(McpCommandMode.readOnly);
    });
    await b.run(server, (app, mcp) async {
      expect(app.themeId, 'builtin:nord');
      expect((app.terminalFontFamily, app.terminalFontSize), ('Hack', 16.0));
      expect(app.highlightKeywords, isFalse);
      expect(app.hotkeyFor(AppCommandId.toggleSidebar), isNull);
      expect(app.favoriteConnectionIds, ['c2']);
      expect(mcp.allowedConnections.map((c) => c.id), ['c1']);
      expect(mcp.commandMode, McpCommandMode.readOnly);
      // And back: a change here, and a font put back to the default.
      await app.setTerminalFont(resetFamily: true);
      await mcp.setAllowed('c1', false);
      await app.toggleFavorite('c2');
    });
    await a.run(server, (app, mcp) async {
      expect(app.terminalFontFamily, isNull);
      expect(app.themeId, 'builtin:nord');
      expect(mcp.allowedConnections, isEmpty);
      expect(app.favoriteConnectionIds, isEmpty);
    });
  });

  test('a change of a setting alone starts a sync', () async {
    await a.run(server, (app, mcp) async {
      expect(sent(), isEmpty, reason: 'nothing was set');
      await app.setHighlightKeywords(false);
      await Future<void>.delayed(const Duration(seconds: 3));
      expect(sent(), hasLength(1));
    });
  });

  test('the MCP address never leaves the computer', () async {
    a.stored = {'commands.mcp.token': 'example-token', 'commands.mcp.port': 9123, 'commands.mcp.enabled': true};
    await a.run(server, (app, mcp) async {});
    expect(sent().join(), contains('commands.mcp.enabled'));
    expect(sent().join(), isNot(contains('example-token')));
    expect(sent().join(), isNot(contains('9123')));
  });

  test('"Same as the computer" on a light and a dark computer is not sent back and forth', () async {
    Future<void> round(_Computer c, Brightness mode) => c.run(server, (app, mcp) async {
          await app.setPlatformBrightness(mode);
          if (c == a && !app.themeFollowsSystem) await app.followSystemTheme();
          await app.sync!.sync();
          expect(app.themeFollowsSystem, isTrue);
          expect(app.themeId, mode == Brightness.dark ? 'builtin:commands' : 'builtin:commands-light');
        });
    await round(a, Brightness.dark);
    await round(b, Brightness.light);
    final before = [for (final r in server.rowsOf('_').values) r.updatedAt];
    await round(a, Brightness.dark);
    await round(b, Brightness.light);
    expect([for (final r in server.rowsOf('_').values) r.updatedAt], before);
    // A theme picked on one of them ends it on both.
    await a.run(server, (app, mcp) => app.selectTheme('builtin:commands'));
    await b.run(server, (app, mcp) async {
      expect(app.themeFollowsSystem, isFalse);
      expect(app.themeId, 'builtin:commands');
    });
  });

  test('two computers that each have themes and stars of their own keep both', () async {
    String theme(String name) => jsonEncode({'name': name});
    Future<(SettingsMerge, SharedPreferences)> merge(List<String> mine, List<String> theirs) async {
      SharedPreferences.setMockInitialValues({'commands.importedThemes': mine});
      final prefs = await SharedPreferences.getInstance();
      return (
        await SettingsMerge.run(prefs, ['importedThemes'], {
          'importedThemes': jsonEncode({'commands.importedThemes': theirs}),
        }, {}),
        prefs
      );
    }

    final (result, prefs) = await merge([theme('A'), theme('B')], [theme('B'), theme('C')]);
    expect(prefs.getStringList('commands.importedThemes'), [theme('B'), theme('C'), theme('A')]);
    expect(result.send.keys, ['importedThemes']);
  });

  test('a value of the wrong kind is not stored', () async {
    SharedPreferences.setMockInitialValues({'commands.highlightKeywords': false});
    final prefs = await SharedPreferences.getInstance();
    await SettingsMerge.run(prefs, ['highlightKeywords'], {
      'highlightKeywords': '{"commands.highlightKeywords":"yes"}',
    }, {});
    expect(prefs.getBool('commands.highlightKeywords'), isFalse);
  });

  test('a setting too big for the server stays, and does not stop the sync', () async {
    await a.run(server, (app, mcp) async => app.setHighlightKeywords(false));
    a.stored = {...a.stored, 'commands.importedThemes': [_themeText, 'x' * 150000]};
    await a.run(server, (app, mcp) async {
      expect(app.sync!.status, SyncStatus.upToDate);
    });
    await a.run(server, (app, mcp) async {});
    expect((a.stored['commands.importedThemes']! as List), hasLength(2));
    expect(sent().join(), isNot(contains('EXAMPLE')));
  });

  test('end-to-end encryption seals the settings too', () async {
    late String key;
    await a.run(server, (app, mcp) async {
      await app.setTerminalFont(family: 'Hack');
      await app.sync!.sync();
      expect(sent().join(), contains('Hack'));
      key = (await app.sync!.enableE2e()).display;
      expect(sent(), isNotEmpty);
      expect(sent().join(), isNot(contains('Hack')));
    });
    await b.run(server, (app, mcp) async {
      expect(app.terminalFontFamily, isNull);
      await app.sync!.enterKey(key);
      expect(app.terminalFontFamily, 'Hack');
    });
  });
}
