import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The settings that follow the account, as they are stored, by the name they
/// travel under. Those that only make sense together travel together.
///
/// Not here, as they belong to one computer: the MCP address (its secret and
/// port, which the agents of that computer use), the session log folder, the
/// sidebar's width, and the update that was skipped. A new setting is synced
/// once it is listed here.
const syncedSettings = <String, Map<String, Type>>{
  'theme': {
    'commands.themeFollowsSystem': bool,
    'commands.themeId': String,
    'commands.themeMode': String,
    'commands.keepTerminalColors': bool,
    'commands.terminalFromTheme': bool,
    'commands.terminalBg': int,
    'commands.terminalFg': int,
    'commands.terminalAnsi': List,
  },
  'importedThemes': {'commands.importedThemes': List},
  'terminalFont': {'commands.terminalFont': String, 'commands.terminalFontSize': double},
  'highlightKeywords': {'commands.highlightKeywords': bool},
  'recordSerialSessions': {'commands.recordSerialSessions': bool},
  'hotkeys': {'commands.hotkeys': String},
  'language': {'commands.language': String},
  'powerSaver': {'commands.powerSaverMode': String},
  'customLayouts': {'commands.customLayouts': List},
  'updateChannel': {'commands.update.channel': String},
  'mcp': {
    'commands.mcp.enabled': bool,
    'commands.mcp.commandMode': String,
    'commands.mcp.allowed': String,
    'commands.mcp.lastAlias': int,
  },
};

const _favorites = {'commands.favorites': List};
const _favoritesId = 'favorites/';

/// The starred connections belong to a workspace: synced while it is open.
String favoritesOf(String remoteWorkspace) => '$_favoritesId$remoteWorkspace';

Map<String, Type>? _keysOf(String id) => id.startsWith(_favoritesId) ? _favorites : syncedSettings[id];

/// Lists the user adds to: where two computers have their own, both are kept.
bool _isList(String id) => const {'importedThemes', 'customLayouts'}.contains(id) || id.startsWith(_favoritesId);

/// What changed here and what came from the account, by setting.
class SettingsMerge {
  SettingsMerge._(this.send, this.state, this.applied);

  /// To be sent to the account.
  final Map<String, String> send;

  /// What was last synced, to be kept once [send] has been sent: by setting,
  /// the fingerprints of the account's value and of this computer's.
  final Map<String, List<String>> state;

  /// Whether stored settings changed here.
  final bool applied;

  /// Brings the stored settings in line with [remote]. What changed on one
  /// side since [state] goes to the other. With no [state] yet, the account's
  /// value is taken.
  static Future<SettingsMerge> run(
    SharedPreferences prefs,
    Iterable<String> ids,
    Map<String, String> remote,
    Map<String, List<String>> state,
  ) async {
    final send = <String, String>{};
    final next = {...state};
    var applied = false;
    for (final id in ids) {
      var mine = read(prefs, id);
      final theirs = remote[id];
      final known = state[id];
      final unset = _isUnset(mine);
      final changedHere = !unset && print(mine) != known?.last;
      final changedThere = theirs != null && print(theirs) != known?.first;
      if (theirs != null && theirs != mine && (changedThere || unset) && (!changedHere || known == null || _isList(id))) {
        applied = await _write(prefs, id, theirs, keepMine: changedHere && _isList(id)) || applied;
        mine = read(prefs, id);
        if (changedHere && _isList(id) && mine != theirs) send[id] = mine;
      } else if (changedHere && mine != theirs) {
        send[id] = mine;
      }
      final there = send[id] ?? theirs;
      if (there != null) next[id] = [print(there), print(mine)];
    }
    return SettingsMerge._(send, next, applied);
  }

  /// Whether a setting was changed here since [state].
  static bool changed(SharedPreferences prefs, Iterable<String> ids, Map<String, List<String>> state) =>
      ids.any((id) {
        final mine = read(prefs, id);
        return !_isUnset(mine) && print(mine) != state[id]?.last;
      });

  static String read(SharedPreferences prefs, String id) {
    final values = {for (final k in _keysOf(id)!.keys) k: prefs.get(k)};
    // "Same as the computer" is light on one computer and dark on another:
    // the look it results in is each computer's own.
    if (values['commands.themeFollowsSystem'] == true) {
      values
        ..remove('commands.themeId')
        ..remove('commands.themeMode');
      if (values['commands.terminalFromTheme'] == true) {
        values
          ..remove('commands.terminalBg')
          ..remove('commands.terminalFg')
          ..remove('commands.terminalAnsi');
      }
    }
    return jsonEncode(values);
  }

  static bool _isUnset(String value) => (jsonDecode(value) as Map).values.every((v) => v == null);

  /// A fingerprint: only this is kept of what was synced.
  static String print(String value) => sha256.convert(utf8.encode(value)).toString();

  /// Stores [value]; what it does not mention, or this version cannot read,
  /// stays as it is. With [keepMine], list entries only this computer has are
  /// added to it.
  static Future<bool> _write(SharedPreferences prefs, String id, String value, {bool keepMine = false}) async {
    final Map<String, dynamic> values;
    try {
      values = jsonDecode(value) as Map<String, dynamic>;
    } catch (_) {
      return false;
    }
    for (final MapEntry(key: k, value: type) in _keysOf(id)!.entries) {
      if (!values.containsKey(k)) continue;
      switch (values[k]) {
        case null:
          await prefs.remove(k);
        case final bool v when type == bool:
          await prefs.setBool(k, v);
        // An id once given to a connection is never given to another, so the
        // counter only goes up.
        case final int v when type == int:
          final mine = prefs.getInt(k) ?? 0;
          await prefs.setInt(k, k == 'commands.mcp.lastAlias' && mine > v ? mine : v);
        case final double v when type == double:
          await prefs.setDouble(k, v);
        case final String v when type == String:
          await prefs.setString(k, v);
        case final List v when type == List && v.every((e) => e is String):
          final theirs = v.cast<String>();
          final ids = theirs.map(_idOf).toSet();
          await prefs.setStringList(k, [
            ...theirs,
            if (keepMine)
              for (final e in prefs.getStringList(k) ?? const <String>[])
                if (!ids.contains(_idOf(e))) e,
          ]);
      }
    }
    return true;
  }

  /// What tells list entries apart: a layout's id, a theme's name, or the
  /// entry itself.
  static String _idOf(String entry) {
    try {
      final json = jsonDecode(entry) as Map;
      return '${json['id'] ?? json['name']}';
    } catch (_) {
      return entry;
    }
  }
}
