import 'dart:async' show unawaited;
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui show PlatformDispatcher;

import 'package:flutter/foundation.dart' show listEquals, setEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app_version.dart';
import '../l10n/collate.dart';
import '../l10n/strings.dart';
import '../models/models.dart';
import '../services/keyword_highlight.dart';
import '../services/terminal_colors.dart';
import '../services/system_power.dart';
import '../services/pane_layout.dart';
import '../services/mac_prefs_migration.dart';
import '../services/mac_rdp_session.dart';
import '../services/rdm_import.dart';
import '../services/rdp_session.dart';
import '../services/serial_session.dart';
import '../services/session_controller.dart';
import '../services/backup_service.dart';
import '../services/app_commands.dart';
import '../services/storage_service.dart';
import '../services/sync/supabase_backend.dart';
import '../services/sync/sync_merge.dart';
import '../services/sync/sync_service.dart';
import '../services/workspace_store.dart';
import '../services/pty_session.dart';
import '../services/hostname_discovery.dart';
import '../theme/theme_presets.dart';

class OpenTab {
  OpenTab({
    required this.id,
    required this.controller,
    this.connectionId,
    DateTime? openedAt,
    DateTime Function()? clock,
    VoidCallback? onStatusChanged,
    this.onSessionEnded,
  }) : openedAt = openedAt ?? (clock ?? DateTime.now)() {
    final now = clock ?? DateTime.now;
    if (controller.status == SessionStatus.running) {
      _sessionStartedAt = this.openedAt;
    }
    controller.statusStream.listen((status) {
      if (status == SessionStatus.running) {
        if (_sessionStartedAt == null || _sessionEndedAt != null) {
          _sessionStartedAt = now();
          _sessionEndedAt = null;
        }
      } else {
        endSession(now());
      }
      onStatusChanged?.call();
    });
  }
  final String id;
  final SessionController controller;

  /// The total time includes any gaps between connections in this tab.
  final DateTime openedAt;
  DateTime? _sessionStartedAt;
  DateTime? _sessionEndedAt;

  /// Told how long a connection lasted, once, when it ends.
  final ValueChanged<Duration>? onSessionEnded;

  bool get sessionLive => _sessionStartedAt != null && _sessionEndedAt == null;

  /// Ends the current connection at [at]; does nothing if none is live, so a
  /// status after the tab was closed does not count it twice.
  void endSession(DateTime at) {
    final start = _sessionStartedAt;
    if (start == null || _sessionEndedAt != null) return;
    _sessionEndedAt = at;
    onSessionEnded?.call(at.difference(start));
  }

  /// Time spent in the current connection, frozen at its end until reconnect.
  Duration? sessionDurationAt(DateTime now) {
    final start = _sessionStartedAt;
    return start == null ? null : (_sessionEndedAt ?? now).difference(start);
  }

  /// The saved connection this tab was opened from, so the tree can show
  /// which connections are open. Null for quick connections, until one is
  /// saved from its tab.
  String? connectionId;
}

/// Sessions shown together in a split, which the tab bar shows as one tab:
/// switching to another tab and back brings the whole arrangement back.
class TabGroup {
  TabGroup({required this.id, required this.layout, this.name});
  final String id;

  /// The tiling, the same object the tab area shows while the group is
  /// active, so dragged dividers are kept.
  PaneNode layout;

  /// The saved layout it was opened from; null for one made in Split view
  /// (shown as "Split View").
  String? name;

  List<String> get tabIds => tabIdsInLayoutOrdered(layout);
}

class AppState extends ChangeNotifier {
  AppState({HostnameDetectionLog? hostnameLog, SyncBackend? syncBackend})
      : _hostnameLog = hostnameLog ?? HostnameDetectionLog() {
    // Tests never reach the real server; they pass a backend of their own.
    final backend = syncBackend ?? (Platform.environment.containsKey('FLUTTER_TEST') ? null : SupabaseSyncBackend());
    if (backend != null) {
      sync = SyncService(
        backend: backend,
        host: SyncHost(
          read: () => SyncData(
            folders: folders,
            connections: connections,
            profiles: credentialProfiles,
            layouts: layouts,
            folderOrder: [for (final f in sortFolders([...folders])) f.id],
            connectionOrder: [for (final c in sortConnections([...connections])) c.id],
            folderRanked: folderOrder.length,
            connectionRanked: connectionOrder.length,
          ),
          apply: _applySynced,
          loadFailed: () => _storage.loadFailed,
          backUp: () => backups.backUp(BackupReason.beforeSync),
          workspaces: workspaces,
          settingsApplied: _applySyncedSettings,
        ),
      );
      _storage.onSaved = sync!.localChanged;
      addListener(sync!.settingsChanged);
    }
    backups.workspace = () => _stamp(workspaces.current);
    ready = _load();
  }

  /// Sign-in and sync with the account's other devices; null in tests that
  /// do not ask for it.
  SyncService? sync;

  /// The MCP server takes in its own synced settings; set by the app's root.
  Future<void> Function()? onSettingsSynced;

  Future<void> _applySyncedSettings() async {
    final prefs = await SharedPreferences.getInstance();
    favoriteConnectionIds = prefs.getStringList(_kFavorites) ?? [];
    await _loadSettings(prefs, synced: true);
    for (final tab in tabs) {
      if (tab.controller case final SerialSessionController serial) serial.recordByDefault = recordSerialSessions;
    }
    await onSettingsSynced?.call();
  }

  /// The lists this computer has; [folders], [connections] and the rest are
  /// those of the one in use.
  late final WorkspaceStore workspaces = WorkspaceStore(
    swap: _swapLists,
    backUp: (w, lists) => backups.backUp(BackupReason.beforeDelete, of: _stamp(w), lists: lists),
  );

  static ({String id, String name}) _stamp(Workspace w) => (id: w.id, name: w.name);

  Future<void> _swapLists(Future<void> Function() change) async {
    await _storage.saveFolders(folders);
    await _storage.saveProfiles(credentialProfiles);
    await _storage.saveLayouts(layouts);
    await _storage.saveConnections(connections);
    await _storage.whilePaused(() async {
      await change();
      _storage.loadFailed = false;
      folders = await _storage.loadFolders();
      connections = await _storage.loadConnections();
      layouts = await _storage.loadLayouts();
      credentialProfiles = await _storage.loadProfiles();
      _loadListOrder(await SharedPreferences.getInstance());
      await _loadOthers();
    });
    notifyListeners();
  }

  /// What the workspaces that are not in use hold, by workspace id. They only
  /// change while they are open, so this is read at start and on a switch.
  final Map<String, SyncData> _others = {};

  Future<void> _loadOthers() async {
    final loaded = <String, SyncData>{};
    for (final w in workspaces.all) {
      if (w == workspaces.current) continue;
      final store = StorageService.aside(await workspaces.listsOf(w));
      loaded[w.id] = SyncData(
        folders: await store.loadFolders(),
        connections: await store.loadConnections(),
        profiles: await store.loadProfiles(),
        layouts: await store.loadLayouts(),
      );
    }
    _others
      ..clear()
      ..addAll(loaded);
  }

  SyncData get _open =>
      SyncData(folders: folders, connections: connections, profiles: credentialProfiles, layouts: layouts);

  /// The lists of every workspace shown, the one in use first.
  List<SyncData> get allLists => [_open, for (final w in workspaces.visible) ?_others[w.id]];

  /// What [w] holds, in use or not. To look at: changes go to the one in use.
  SyncData listsOf(Workspace w) => w == workspaces.current
      ? _open
      : _others[w.id] ?? SyncData(folders: [], connections: [], profiles: [], layouts: []);

  /// Gets the items of a synced workspace never opened on this computer, which
  /// are only on the server. False if they could not be brought here.
  Future<bool> bringWorkspace(Workspace w) async => await sync?.bringHere(w) ?? true;

  /// Shows another workspace's folders and connections. Open tabs stay open.
  Future<void> switchWorkspace(String id) async {
    if (id == workspaces.current.id) return;
    await sync?.flush();
    await workspaces.switchTo(id);
    _workspacesChanged();
  }

  Future<void> createWorkspace({
    required String name,
    required String icon,
    required String color,
    required bool synced,
  }) async {
    final w = await workspaces.create(
      name: name,
      icon: icon,
      color: color,
      sync: synced && (sync?.signedIn ?? false),
    );
    await switchWorkspace(w.id);
  }

  /// [synced] is null when where it is kept does not change. Throws if it
  /// would leave the server without its items being on this computer.
  Future<void> editWorkspace(
    String id, {
    required String name,
    required String icon,
    required String color,
    bool? synced,
  }) async {
    if (synced == false &&
        !(await sync?.bringHere(workspaces.all.firstWhere((w) => w.id == id)) ?? true)) {
      throw StateError('The workspace could not be brought to this computer');
    }
    await workspaces.edit(id, name: name, icon: icon, color: color);
    if (synced != null && (!synced || (sync?.signedIn ?? false))) await workspaces.setSynced(id, synced);
    _workspacesChanged();
  }

  /// Backed up first. False for the last one, which stays.
  Future<bool> deleteWorkspace(String id) async {
    final deleted = await workspaces.delete(id);
    _workspacesChanged();
    return deleted;
  }

  void _workspacesChanged() {
    notifyListeners();
    sync?.localChanged();
  }

  /// What goes with the lists: their order, the recents and favourites, and
  /// the folders left open.
  void _loadListOrder(SharedPreferences prefs) {
    folderOrder = prefs.getStringList(_kFolderOrder) ?? [];
    connectionOrder = prefs.getStringList(_kConnectionOrder) ?? [];
    recentConnectionIds = prefs.getStringList(_kRecentConnections) ?? [];
    favoriteConnectionIds = prefs.getStringList(_kFavorites) ?? [];
    final folderIds = folders.map((folder) => folder.id).toSet();
    _expandedSidebarFolders = Set.unmodifiable(
      (prefs.getStringList(_kExpandedSidebarFolders) ?? const <String>[]).where(folderIds.contains),
    );
  }

  /// Takes in what sync brought from the account's other devices.
  Future<void> _applySynced(SyncData data) async {
    folders = data.folders;
    connections = data.connections;
    credentialProfiles = data.profiles;
    layouts = data.layouts;
    await _storage.saveFolders(folders);
    await _storage.saveConnections(connections);
    await _storage.saveProfiles(credentialProfiles);
    await _storage.saveLayouts(layouts);
    final prefs = await SharedPreferences.getInstance();
    // Written only when it changes what the tree shows, so folders never
    // placed by hand keep following their names.
    if (data.folderOrder case final order?
        when !listEquals(order, [for (final f in sortFolders([...folders])) f.id])) {
      folderOrder = order;
      await prefs.setStringList(_kFolderOrder, order);
    }
    if (data.connectionOrder case final order?
        when !listEquals(order, [for (final c in sortConnections([...connections])) c.id])) {
      connectionOrder = order;
      await prefs.setStringList(_kConnectionOrder, order);
    }
    notifyListeners();
  }

  /// Done once the saved state (theme, connections, settings) is read. The
  /// app waits for it before its window is shown, so the first frame is not
  /// drawn in the defaults and then repainted.
  late final Future<void> ready;

  final _storage = StorageService();

  /// Copies of the saved connections, taken daily and before big changes.
  final BackupService backups = BackupService();

  /// The saved connections could not be read at start. Nothing is saved
  /// over them until a backup is restored (see [StorageService.loadFailed]).
  bool get storageLoadFailed => _storage.loadFailed;

  /// SSH tabs ticked for typing into several sessions at once: what is typed
  /// into one goes to all of them, while at least two are ticked.
  final Set<String> broadcastTabIds = {};

  bool isBroadcasting(String tabId) => broadcastTabIds.contains(tabId);

  /// Ticks or unticks [tabId] for typing into several sessions at once.
  void toggleBroadcast(String tabId) {
    final tab = tabs.where((t) => t.id == tabId).firstOrNull;
    final session = tab?.controller;
    if (tab == null || session is! PtySessionController) return;
    if (broadcastTabIds.remove(tabId)) {
      session.onTyped = null;
    } else {
      broadcastTabIds.add(tabId);
      session.onTyped = (data) => _broadcastFrom(tabId, data);
    }
    notifyListeners();
  }

  void _leaveBroadcast(OpenTab tab) {
    if (!broadcastTabIds.remove(tab.id)) return;
    final session = tab.controller;
    if (session is PtySessionController) session.onTyped = null;
  }

  void _broadcastFrom(String sourceId, String data) {
    if (broadcastTabIds.length < 2 || !broadcastTabIds.contains(sourceId)) return;
    for (final t in tabs) {
      if (t.id == sourceId || !broadcastTabIds.contains(t.id)) continue;
      final session = t.controller;
      if (session is PtySessionController) session.receiveTyped(data);
    }
  }

  /// Connections starred from their menu, in the order they were starred.
  List<String> favoriteConnectionIds = [];

  bool isFavorite(String connectionId) => favoriteConnectionIds.contains(connectionId);

  /// The starred connections that still exist.
  List<SavedConnection> get favoriteConnections => [
        for (final id in favoriteConnectionIds) ?connections.where((c) => c.id == id).firstOrNull,
      ];

  Future<void> toggleFavorite(String connectionId) async {
    if (!favoriteConnectionIds.remove(connectionId)) favoriteConnectionIds.add(connectionId);
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_kFavorites, favoriteConnectionIds);
  }

  /// A folder or connection to show in the connection list: its folders are
  /// opened, it is selected and scrolled to (see ConnectionTree).
  final revealRequest = ValueNotifier<String?>(null);

  void reveal(String id) {
    if (!sidebarVisible) setSidebarVisible(true);
    revealRequest.value = null;
    revealRequest.value = id;
  }

  /// Shared user names and passwords (Settings > Connections).
  List<CredentialProfile> credentialProfiles = [];

  CredentialProfile? profileOf(SavedConnection conn) {
    final id = conn.credentialProfileId;
    if (id == null) return null;
    return [for (final l in allLists) ...l.profiles].where((p) => p.id == id).firstOrNull;
  }

  /// [conn] as it logs in: with its profile's user name and password when it
  /// uses one, and as it is otherwise. The saved connection is not changed.
  SavedConnection resolved(SavedConnection conn) {
    final profile = profileOf(conn);
    if (profile == null) return conn;
    return _applyProfile(SavedConnection.fromJson(conn.toJson()), profile);
  }

  SavedConnection _applyProfile(SavedConnection conn, CredentialProfile profile) {
    // A switch can override the shared enable password without changing its login.
    if (conn.protocol == ConnectionProtocol.ssh && conn.enablePassword.isEmpty) {
      conn.enablePassword = profile.enablePassword;
    }
    return conn
      ..password = profile.password
      ..rememberPassword = true
      ..username = profile.username
      ..sshIdentity = conn.protocol == ConnectionProtocol.ssh ? profile.sshIdentity : null;
  }

  Future<void> upsertProfile(CredentialProfile profile) async {
    final i = credentialProfiles.indexWhere((p) => p.id == profile.id);
    if (i == -1) {
      credentialProfiles.add(profile);
    } else {
      final previous = credentialProfiles[i];
      profile.enablePasswordCleared = profile.enablePassword.isEmpty &&
          (previous.enablePassword.isNotEmpty || previous.enablePasswordCleared);
      credentialProfiles[i] = profile;
    }
    await _storage.saveProfiles(credentialProfiles);
    notifyListeners();
  }

  /// Connections using the profile keep working: each takes its user name
  /// and password as its own.
  Future<void> deleteProfile(String id) async {
    final profile = credentialProfiles.where((p) => p.id == id).firstOrNull;
    if (profile == null) return;
    await backups.backUp(BackupReason.beforeDelete);
    var changed = false;
    for (final c in connections) {
      if (c.credentialProfileId != id) continue;
      _applyProfile(c, profile).credentialProfileId = null;
      changed = true;
    }
    credentialProfiles.removeWhere((p) => p.id == id);
    await _storage.saveProfiles(credentialProfiles);
    if (changed) await _storage.saveConnections(connections);
    notifyListeners();
  }

  /// From now on, the login question of connection [id] is answered yes by
  /// itself (see SavedConnection.answerLoginQuestionYes).
  Future<void> _rememberLoginYes(String id) async {
    final conn = connections.where((c) => c.id == id).firstOrNull;
    if (conn == null || conn.answerLoginQuestionYes) return;
    conn.answerLoginQuestionYes = true;
    await _storage.saveConnections(connections);
    notifyListeners();
  }

  /// How many saved connections log in with profile [id].
  int profileUseCount(String id) => connections.where((c) => c.credentialProfileId == id).length;

  /// The day's backup, taken in the background after the start.
  Future<void> dailyBackup = Future.value();
  final HostnameDetectionLog _hostnameLog;
  final Map<String, HostnameDiscovery> _hostnameWatchers = {};

  List<ConnectionFolder> folders = [];
  List<SavedConnection> connections = [];

  /// Split-view arrangements saved into folders, each with its connections.
  List<SavedLayout> layouts = [];
  final List<OpenTab> tabs = [];
  int activeTabIndex = -1;

  /// The pane last used inside a split; commands target that pane.
  String? focusedCommandTabId;

  /// The welcome screen is showing over open sessions (the home button left
  /// of the tabs). The sessions keep running; any tab, or a new one, brings
  /// them back.
  bool homeShown = false;

  void showHome() {
    if (tabs.isEmpty || homeShown) return;
    homeShown = true;
    notifyListeners();
  }

  /// Time connected today, for the welcome screen: the connections that
  /// ended today. Kept with its date, so a new day starts again from zero.
  Duration _endedToday = Duration.zero;
  String _timeDay = '';
  static const _kTimeToday = 'commands.timeToday';

  static String _dayOf(DateTime t) =>
      '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';

  /// Adds a finished connection's time to today's.
  // shortcut: a connection that crosses midnight counts wholly to the day it
  // ends on; split it at midnight if the per-day figure has to be exact.
  @visibleForTesting
  void addTimeToday(Duration d) {
    final today = _dayOf(DateTime.now());
    _endedToday = (_timeDay == today ? _endedToday : Duration.zero) + d;
    _timeDay = today;
    final value = '$_timeDay ${_endedToday.inSeconds}';
    unawaited(SharedPreferences.getInstance().then((p) => p.setString(_kTimeToday, value)));
    notifyListeners();
  }

  /// Today's connected time at [now]: ended connections plus live ones.
  Duration timeTodayAt(DateTime now) {
    var total = _timeDay == _dayOf(now) ? _endedToday : Duration.zero;
    for (final tab in tabs) {
      if (tab.sessionLive) total += tab.sessionDurationAt(now) ?? Duration.zero;
    }
    return total;
  }

  OpenTab? get commandTab {
    final visible = tabIdsInLayout(paneLayout);
    for (final tab in tabs) {
      if (tab.id == focusedCommandTabId && visible.contains(tab.id)) return tab;
    }
    if (activeTabIndex < 0 || activeTabIndex >= tabs.length) return null;
    return tabs[activeTabIndex];
  }

  void focusCommandTab(String id) => focusedCommandTabId = id;

  SavedConnection? get commandConnection {
    final id = commandTab?.connectionId;
    if (id == null) return null;
    for (final connection in connections) {
      if (connection.id == id) return connection;
    }
    return null;
  }

  String? get commandPassword {
    final connection = commandConnection;
    if (connection == null) return null;
    final login = resolved(connection);
    return login.rememberPassword && login.password.isNotEmpty ? login.password : null;
  }

  bool canRunCommand(AppCommandId id) {
    final tab = commandTab;
    final controller = tab?.controller;
    return switch (id) {
      AppCommandId.copyName || AppCommandId.copyAddress => tab != null,
      AppCommandId.copyPassword => commandPassword != null,
      AppCommandId.typePassword => !homeShown &&
          controller is PtySessionController &&
          controller.status == SessionStatus.running && commandPassword != null,
      _ => true,
    };
  }

  /// Explicit overrides; an empty string means the shortcut was removed.
  final Map<AppCommandId, String> _commandHotkeys = {};
  static const _kCommandHotkeys = 'commands.hotkeys';

  Hotkey? hotkeyFor(AppCommandId id) {
    final override = _commandHotkeys[id];
    if (override != null) return Hotkey.decode(override);
    final fallback = AppCommand.of(id).defaultHotkey;
    // Before the sidebar command existed, its default could have been used
    // as a custom binding for another command.
    if (id == AppCommandId.toggleSidebar &&
        fallback != null &&
        _commandHotkeys.values.contains(fallback.encode())) {
      return null;
    }
    return fallback;
  }

  AppCommandId? commandFor(KeyEvent event, HardwareKeyboard keyboard) {
    for (final command in AppCommand.all) {
      if (hotkeyFor(command.id)?.matches(event, keyboard, includeRepeats: true) ?? false) return command.id;
    }
    return null;
  }

  /// Returns false when a shortcut belongs to another command or a built-in terminal shortcut.
  Future<bool> setCommandHotkey(AppCommandId id, Hotkey? hotkey) async {
    if (hotkey != null) {
      if (!hotkey.hasModifier) return false;
      for (final command in AppCommand.all) {
        if (command.id != id && hotkeyFor(command.id) == hotkey) return false;
      }
      // Keep Ctrl+K available for resetting search. Terminal find and password
      // fill are handled directly by the terminal.
      const reserved = [
        Hotkey(LogicalKeyboardKey.keyK, control: true),
        Hotkey(LogicalKeyboardKey.keyF, control: true, shift: true),
        Hotkey(LogicalKeyboardKey.keyY, control: true, shift: true),
      ];
      if (reserved.contains(hotkey) && !(id == AppCommandId.quickSearch &&
          hotkey == const Hotkey(LogicalKeyboardKey.keyK, control: true))) return false;
    }
    _commandHotkeys[id] = hotkey?.encode() ?? '';
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kCommandHotkeys, jsonEncode({for (final e in _commandHotkeys.entries) e.key.name: e.value}));
    return true;
  }

  Future<void> resetCommandHotkey(AppCommandId id) async {
    _commandHotkeys.remove(id);
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kCommandHotkeys, jsonEncode({for (final e in _commandHotkeys.entries) e.key.name: e.value}));
  }

  ThemeMode themeMode = ThemeMode.light;
  /// Betas are offered only when this is turned on in Settings, a beta
  /// install included.
  ReleaseChannel updateChannel = ReleaseChannel.stable;

  /// Saved once the user picks a theme in Settings. Until then the default
  /// above applies, so changing that default changes what a fresh install
  /// (or anyone who never chose) sees.
  static const _kThemeMode = 'commands.themeMode';
  static const _kUpdateChannel = 'commands.update.channel';
  static const _kLanguage = 'commands.language';
  static const _kPowerSaver = 'commands.powerSaver';
  static const _kPowerSaverMode = 'commands.powerSaverMode';
  static const _kFolderOrder = 'commands.folderOrder';
  static const _kConnectionOrder = 'commands.connectionOrder';
  static const _kRecentConnections = 'commands.recentConnections';
  static const _kFavorites = 'commands.favorites';
  static const _kSidebarWidth = 'commands.sidebarWidth';
  static const _kSidebarVisible = 'commands.sidebarVisible';
  static const _kExpandedSidebarFolders = 'commands.expandedSidebarFolders';
  static const _kCustomLayouts = 'commands.customLayouts';
  static const _kRecordSerialSessions = 'commands.recordSerialSessions';
  static const _kHighlightKeywords = 'commands.highlightKeywords';
  static const _kColorRules = 'commands.terminalColorRules';

  /// Layouts drawn in Split view > Custom, offered next to the presets.
  List<CustomLayout> customLayouts = [];

  /// Adds [layout], or replaces the one with its id.
  Future<void> saveCustomLayout(CustomLayout layout) async {
    final i = customLayouts.indexWhere((l) => l.id == layout.id);
    if (i == -1) {
      customLayouts = [...customLayouts, layout];
    } else {
      customLayouts = [...customLayouts]..[i] = layout;
    }
    notifyListeners();
    await _saveCustomLayouts();
  }

  Future<void> deleteCustomLayout(String id) async {
    customLayouts = [for (final l in customLayouts) if (l.id != id) l];
    notifyListeners();
    await _saveCustomLayouts();
  }

  static CustomLayout? _readCustomLayout(String raw) {
    try {
      return CustomLayout.fromJson(jsonDecode(raw));
    } catch (_) {
      return null;
    }
  }

  Future<void> _saveCustomLayouts() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_kCustomLayouts, [for (final l in customLayouts) jsonEncode(l.toJson())]);
  }
  static const _kTerminalBg = 'commands.terminalBg';
  static const _kTerminalFg = 'commands.terminalFg';
  static const _kTerminalFont = 'commands.terminalFont';
  static const _kTerminalFontSize = 'commands.terminalFontSize';
  static const defaultTerminalBackground = Color(0xFF14161A);
  static const defaultTerminalForeground = Color(0xFFE8E6E1);
  Color terminalBackground = defaultTerminalBackground;
  Color terminalForeground = defaultTerminalForeground;

  /// The terminal's 16 ANSI colours from a catalogue theme; null for the
  /// CommandS defaults.
  List<Color>? terminalAnsi;

  static const _kThemeId = 'commands.themeId';
  static const _kThemeFollowsSystem = 'commands.themeFollowsSystem';
  static const _kImportedThemes = 'commands.importedThemes';
  static const _kKeepTerminalColors = 'commands.keepTerminalColors';
  static const _kTerminalAnsi = 'commands.terminalAnsi';
  static const _kTerminalFromTheme = 'commands.terminalFromTheme';
  static const maxImportedThemes = 50;

  /// The theme an install that has never opened Settings > Theme starts on:
  /// CommandS Dark.
  static const defaultThemeId = 'builtin:commands';

  /// CommandS Light, which took the place of the classic Light theme.
  static const lightThemeId = 'builtin:commands-light';

  /// The catalogue or imported theme in use. Null only while loading: the
  /// classic Light and Dark themes are gone, and a choice of either is moved
  /// to CommandS Light or CommandS Dark.
  String? themeId;
  List<ThemePreset> importedThemes = [];

  /// "Same as the computer": CommandS Dark while the system is dark,
  /// CommandS Light while it is light. Off unless picked; any other theme
  /// stays as chosen whatever the system does.
  bool themeFollowsSystem = false;

  /// The system's light or dark mode, kept current by the app's root widget.
  Brightness platformBrightness = ui.PlatformDispatcher.instance.platformBrightness;

  /// The CommandS theme that matches the system's mode.
  String get systemThemeId => platformBrightness == Brightness.dark ? defaultThemeId : lightThemeId;

  /// When on, choosing a theme leaves the SSH terminal's colours alone.
  bool keepTerminalColors = false;

  /// Whether the terminal's colours came from a theme rather than the user,
  /// so going back to classic Light or Dark can undo them without touching
  /// colours the user picked.
  bool _terminalFromTheme = false;

  List<ThemePreset> get allThemes => [...builtInThemes, ...importedThemes];

  ThemePreset? get activeTheme {
    final id = themeId;
    if (id == null) return null;
    for (final t in allThemes) {
      if (t.id == id) return t;
    }
    return null;
  }

  /// The SSH terminal's font family; null means the platform default
  /// (Consolas on Windows, Menlo on macOS).
  String? terminalFontFamily;
  static const double defaultTerminalFontSize = 13;
  double terminalFontSize = defaultTerminalFontSize;

  Future<void> _dailyBackups() async {
    final others = [for (final w in workspaces.all) if (w != workspaces.current) (_stamp(w), await workspaces.listsOf(w))];
    await backups.dailyIfDue();
    for (final (of, lists) in others) {
      await backups.dailyIfDue(of: of, lists: lists);
    }
  }

  Future<void> _load() async {
    // Has to run before anything is read: on macOS this is where a 1.0.23
    // install's saved connections come from (see MacPrefsMigration).
    await MacPrefsMigration.run();
    await workspaces.load();
    await _loadOthers();
    folders = await _storage.loadFolders();
    connections = await _storage.loadConnections();
    layouts = await _storage.loadLayouts();
    credentialProfiles = await _storage.loadProfiles();
    // Only a store that was read is worth a copy. It is not waited for: a
    // backup never holds up the start.
    if (!_storage.loadFailed) dailyBackup = _dailyBackups();
    // Sync starts after the start-up saves below, in the background.
    if (!_storage.loadFailed) unawaited(ready.then((_) => sync?.start()));
    final deduped = _dedupeExisting();
    final rescued = _rescueUnreachable();
    final changed = deduped || rescued;
    if (changed) {
      await _storage.saveFolders(folders);
    }
    if (rescued) await _storage.saveLayouts(layouts);
    // Also what moves passwords saved in plain text by an older version into
    // encrypted form, on the first start after updating.
    if (changed || _storage.needsPasswordMigration) {
      await _storage.saveConnections(connections);
    }
    final prefs = await SharedPreferences.getInstance();
    _loadListOrder(prefs);
    final time = (prefs.getString(_kTimeToday) ?? '').split(' ');
    if (time.length == 2) {
      _timeDay = time[0];
      _endedToday = Duration(seconds: int.tryParse(time[1]) ?? 0);
    }
    sidebarWidth = (prefs.getDouble(_kSidebarWidth) ?? defaultSidebarWidth).clamp(minSidebarWidth, maxSidebarWidth);
    sidebarVisible = prefs.getBool(_kSidebarVisible) ?? true;
    await _loadSettings(prefs);
  }

  /// Reads what Settings holds: at start, and after another computer's
  /// changes were stored ([synced]), when one may also be back at its default.
  Future<void> _loadSettings(SharedPreferences prefs, {bool synced = false}) async {
    _recordSerialSessions = prefs.getBool(_kRecordSerialSessions) ?? false;
    KeywordHighlighter.enabled = prefs.getBool(_kHighlightKeywords) ?? true;
    _colorRules = TerminalColorRule.decode(prefs.getStringList(_kColorRules) ?? []).toList();
    _commandHotkeys.clear();
    try {
      final saved = jsonDecode(prefs.getString(_kCommandHotkeys) ?? '{}') as Map<String, dynamic>;
      for (final command in AppCommand.all) {
        final value = saved[command.id.name];
        if (value is String && (value.isEmpty || Hotkey.decode(value) != null)) {
          _commandHotkeys[command.id] = value;
        }
      }
    } catch (_) {
      // An unreadable optional setting leaves the default shortcuts intact.
    }
    customLayouts = [
      for (final raw in prefs.getStringList(_kCustomLayouts) ?? const <String>[]) ?_readCustomLayout(raw),
    ];
    updateChannel = releaseChannelFromString(prefs.getString(_kUpdateChannel));
    final bg = prefs.getInt(_kTerminalBg);
    final fg = prefs.getInt(_kTerminalFg);
    terminalBackground = bg == null ? defaultTerminalBackground : Color(bg);
    terminalForeground = fg == null ? defaultTerminalForeground : Color(fg);
    terminalAnsi = null;
    final ansi = prefs.getStringList(_kTerminalAnsi);
    if (ansi != null && ansi.length == 16) {
      final parsed = [for (final v in ansi) int.tryParse(v)];
      if (!parsed.contains(null)) terminalAnsi = [for (final v in parsed) Color(v!)];
    }
    _terminalFromTheme = prefs.getBool(_kTerminalFromTheme) ?? false;
    keepTerminalColors = prefs.getBool(_kKeepTerminalColors) ?? false;
    importedThemes = [
      for (final raw in prefs.getStringList(_kImportedThemes) ?? const <String>[]) ?_readTheme(raw),
    ];
    themeId = prefs.getString(_kThemeId);
    if (activeTheme == null) themeId = null;
    themeFollowsSystem = prefs.getBool(_kThemeFollowsSystem) ?? false;
    final font = prefs.getString(_kTerminalFont);
    terminalFontFamily = font == null || font.trim().isEmpty ? null : font;
    terminalFontSize = prefs.getDouble(_kTerminalFontSize) ?? defaultTerminalFontSize;
    // beta.4 kept a plain switch: on stays on, anything else follows the
    // system.
    powerSaverMode = PowerSaverMode.fromName(prefs.getString(_kPowerSaverMode)) ??
        (prefs.getBool(_kPowerSaver) == true ? PowerSaverMode.on : PowerSaverMode.system);
    final language = AppLanguage.fromCode(prefs.getString(_kLanguage));
    if (language != currentLanguage) {
      currentLanguage = language;
      WidgetsBinding.instance.addPostFrameCallback((_) => rebuildAllWidgets());
    }
    switch (prefs.getString(_kThemeMode)) {
      case 'light':
        themeMode = ThemeMode.light;
      case 'dark':
        themeMode = ThemeMode.dark;
    }
    // Neither key was ever written, so Settings > Theme was never opened --
    // a fresh install, or an existing one that always ran on the implicit
    // Light default. Those start on the CommandS theme instead, chrome and
    // terminal both, exactly as choosing it would set them; a deleted or
    // unreadable catalogue leaves the classic default alone rather than
    // throwing.
    if (!prefs.containsKey(_kThemeMode) && !prefs.containsKey(_kThemeId)) {
      ThemePreset? commandS;
      for (final t in builtInThemes) {
        if (t.id == defaultThemeId) commandS = t;
      }
      if (commandS != null) {
        themeId = commandS.id;
        themeMode = commandS.dark ? ThemeMode.dark : ThemeMode.light;
        terminalBackground = commandS.terminalBackground;
        terminalForeground = commandS.terminalForeground;
        terminalAnsi = commandS.ansi;
        _terminalFromTheme = true;
      }
    } else if (themeId == null) {
      // The classic Light or Dark theme (now gone), or a theme that no longer
      // exists: CommandS Light or Dark takes its place. Only the app's look
      // moves; the terminal keeps the colours it had.
      themeId = prefs.getString(_kThemeMode) == 'light' ? lightThemeId : defaultThemeId;
      if (activeTheme == null) {
        themeId = null;
      } else {
        await prefs.setString(_kThemeId, themeId!);
      }
    }
    // The system may have changed mode while the app was closed.
    if (themeFollowsSystem && (themeId != systemThemeId || synced && _terminalFromTheme)) {
      final theme = _theme(systemThemeId);
      if (theme != null) await _applyTheme(theme);
    }
    notifyListeners();
  }

  /// Sets the SSH terminal font. A null or blank [family] goes back to the
  /// platform default; [size] is clamped to what stays readable.
  Future<void> setTerminalFont({String? family, double? size, bool resetFamily = false}) async {
    if (resetFamily) {
      terminalFontFamily = null;
    } else if (family != null) {
      terminalFontFamily = family.trim().isEmpty ? null : family.trim();
    }
    if (size != null) terminalFontSize = size.clamp(8, 32).toDouble();
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    if (terminalFontFamily == null) {
      await prefs.remove(_kTerminalFont);
    } else {
      await prefs.setString(_kTerminalFont, terminalFontFamily!);
    }
    await prefs.setDouble(_kTerminalFontSize, terminalFontSize);
  }

  Future<void> setTerminalColors({Color? background, Color? foreground}) async {
    if (background != null) terminalBackground = background;
    if (foreground != null) terminalForeground = foreground;
    // Picked by hand: these are the user's colours now.
    _terminalFromTheme = false;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kTerminalBg, terminalBackground.toARGB32());
    await prefs.setInt(_kTerminalFg, terminalForeground.toARGB32());
    await prefs.setBool(_kTerminalFromTheme, false);
    notifyListeners();
  }

  static ThemePreset? _readTheme(String raw) {
    try {
      return ThemePreset.parse(raw);
    } on FormatException {
      return null;
    }
  }

  Future<void> _saveTerminalColors(SharedPreferences prefs) async {
    await prefs.setInt(_kTerminalBg, terminalBackground.toARGB32());
    await prefs.setInt(_kTerminalFg, terminalForeground.toARGB32());
    final ansi = terminalAnsi;
    if (ansi == null) {
      await prefs.remove(_kTerminalAnsi);
    } else {
      await prefs.setStringList(_kTerminalAnsi, [for (final c in ansi) '${c.toARGB32()}']);
    }
    await prefs.setBool(_kTerminalFromTheme, _terminalFromTheme);
  }

  /// Switches the app to a catalogue or imported theme. Its terminal colours
  /// come with it unless [keepTerminalColors] is on; either way they can be
  /// changed by hand afterwards.
  Future<void> selectTheme(String id) async {
    final theme = _theme(id);
    if (theme == null) return;
    if (themeFollowsSystem) {
      themeFollowsSystem = false;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kThemeFollowsSystem, false);
    }
    await _applyTheme(theme);
  }

  /// Picks "Same as the computer" and switches to the matching CommandS
  /// theme now.
  Future<void> followSystemTheme() async {
    themeFollowsSystem = true;
    final theme = _theme(systemThemeId);
    if (theme != null && theme.id != themeId) {
      await _applyTheme(theme);
    } else {
      notifyListeners();
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kThemeFollowsSystem, true);
  }

  /// The system switched between light and dark. Only "Same as the
  /// computer" follows it.
  Future<void> setPlatformBrightness(Brightness brightness) async {
    platformBrightness = brightness;
    if (!themeFollowsSystem || themeId == systemThemeId) return;
    final theme = _theme(systemThemeId);
    if (theme != null) await _applyTheme(theme);
  }

  ThemePreset? _theme(String id) {
    for (final t in allThemes) {
      if (t.id == id) return t;
    }
    return null;
  }

  Future<void> _applyTheme(ThemePreset theme) async {
    themeId = theme.id;
    themeMode = theme.dark ? ThemeMode.dark : ThemeMode.light;
    if (!keepTerminalColors) {
      terminalBackground = theme.terminalBackground;
      terminalForeground = theme.terminalForeground;
      terminalAnsi = theme.ansi;
      _terminalFromTheme = true;
    }
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kThemeId, theme.id);
    await prefs.setString(_kThemeMode, theme.dark ? 'dark' : 'light');
    if (!keepTerminalColors) await _saveTerminalColors(prefs);
  }

  Future<void> setKeepTerminalColors(bool keep) async {
    keepTerminalColors = keep;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kKeepTerminalColors, keep);
  }

  /// Adds a theme from the text of a theme file and returns it. One with the
  /// same name replaces the earlier import. Throws [FormatException] with a
  /// message for the user when the file is not a valid theme.
  Future<ThemePreset> importTheme(String source) async {
    final theme = ThemePreset.parse(source);
    final others = [for (final t in importedThemes) if (t.id != theme.id) t];
    if (others.length >= maxImportedThemes) {
      throw const FormatException('Too many imported themes; remove one first.');
    }
    importedThemes = [...others, theme];
    notifyListeners();
    await _saveImportedThemes();
    return theme;
  }

  /// Removing the theme in use moves to CommandS Light or Dark, whichever
  /// matches it.
  Future<void> removeImportedTheme(String id) async {
    final removed = importedThemes.where((t) => t.id == id).firstOrNull;
    importedThemes = [for (final t in importedThemes) if (t.id != id) t];
    final wasActive = themeId == id;
    if (wasActive) themeId = removed?.dark == false ? lightThemeId : defaultThemeId;
    notifyListeners();
    await _saveImportedThemes();
    if (wasActive) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kThemeId, themeId!);
    }
  }

  Future<void> _saveImportedThemes() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
      _kImportedThemes,
      [for (final t in importedThemes) jsonEncode(t.toJson())],
    );
  }

  /// One-time repair for data written before RDM imports used stable ids:
  /// every re-import used to mint fresh random ids, so importing the same
  /// export twice quietly duplicated every folder and connection. Merges
  /// folders that share a name+parent and connections that share a
  /// host+port+protocol, keeping the first of each and re-pointing anything
  /// that referenced a dropped duplicate. Returns true if it changed anything.
  bool _dedupeExisting() {
    var changed = false;

    final folderIdRemap = <String, String>{};
    final keptFolders = <String, ConnectionFolder>{};
    final orderedFolderKeys = <String>[];
    for (final f in folders) {
      final key = '${f.parentId ?? ''}\u0000${f.name.trim().toLowerCase()}';
      final existing = keptFolders[key];
      if (existing == null) {
        keptFolders[key] = f;
        orderedFolderKeys.add(key);
        folderIdRemap[f.id] = f.id;
      } else {
        folderIdRemap[f.id] = existing.id;
        changed = true;
      }
    }
    if (changed) {
      folders = [for (final k in orderedFolderKeys) keptFolders[k]!];
      for (final f in folders) {
        if (f.parentId != null && folderIdRemap.containsKey(f.parentId)) {
          f.parentId = folderIdRemap[f.parentId];
        }
      }
    }

    final keptConnections = <String, SavedConnection>{};
    final orderedConnKeys = <String>[];
    for (final c in connections) {
      if (folderIdRemap.containsKey(c.folderId)) {
        final remapped = folderIdRemap[c.folderId];
        if (remapped != c.folderId) {
          c.folderId = remapped;
          changed = true;
        }
      }
      final key = connectionIdentity(c);
      final existing = keptConnections[key];
      if (existing == null) {
        keptConnections[key] = c;
        orderedConnKeys.add(key);
      } else {
        // Keep whichever copy actually has a remembered password.
        if (!existing.rememberPassword && c.rememberPassword) {
          keptConnections[key] = c;
        }
        changed = true;
      }
    }
    if (orderedConnKeys.length != connections.length) {
      connections = [for (final k in orderedConnKeys) keptConnections[k]!];
    }

    return changed;
  }

  /// Applies and remembers [mode]. The theme only used to live for the
  /// session, which was fine for a header toggle but not for something set
  /// on a Settings page.
  /// The language of the app's own text; sessions and their output are not
  /// touched. Every screen redraws in it at once, nothing is closed.
  AppLanguage get language => currentLanguage;

  Future<void> setLanguage(AppLanguage value) async {
    currentLanguage = value;
    notifyListeners();
    WidgetsBinding.instance.addPostFrameCallback((_) => rebuildAllWidgets());
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kLanguage, value.name);
  }

  /// Power saver: off, on, or the same as the computer's own energy saver
  /// (the default). While it is in effect the welcome screen's blinking
  /// cursor and pulsing dot stay still, lit. Either way they stop while the
  /// window is not in front.
  PowerSaverMode powerSaverMode = PowerSaverMode.system;

  /// The computer's power state, as last read (`SystemPower`); null until
  /// then, and on a system that does not say.
  PowerState? systemPower;

  /// Whether power saver is in effect now.
  bool get powerSaver => switch (powerSaverMode) {
        PowerSaverMode.off => false,
        PowerSaverMode.on => true,
        PowerSaverMode.system => systemPower?.energySaver ?? false,
      };

  Future<void> setPowerSaverMode(PowerSaverMode mode) async {
    if (powerSaverMode == mode) return;
    powerSaverMode = mode;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kPowerSaverMode, mode.name);
  }

  /// Told by `SystemPower` when the computer's power state changes.
  void setSystemPower(PowerState state) {
    systemPower = state;
    notifyListeners();
  }

  Future<void> setUpdateChannel(ReleaseChannel channel) async {
    updateChannel = channel;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kUpdateChannel, channel.name);
  }

  // ---- Folders ----

  Future<void> addFolder(String name, {String? parentId, FolderKind? kind}) async {
    final folder = ConnectionFolder(name: name, parentId: parentId, kind: kind);
    folders.add(folder);
    try {
      await _storage.saveFolders(folders);
    } catch (_) {
      folders.remove(folder);
      notifyListeners();
      rethrow;
    }
    notifyListeners();
  }

  Future<void> renameFolder(String id, String newName) async {
    final f = folders.firstWhere((e) => e.id == id);
    f.name = newName;
    await _storage.saveFolders(folders);
    notifyListeners();
  }

  /// The colours an ordinary folder can be given, picked to stay readable on
  /// every theme. The kinds' blue, orange and green are not among them.
  static const folderColors = <int>[
    0xFFB57CF0, // purple
    0xFF2BB5A0, // teal
    0xFFE0B03A, // yellow
    0xFFE5585D, // red
    0xFFE36BA8, // pink
    0xFF8C8C96, // grey
  ];

  /// Gives an ordinary folder [color], or none. A kind's colour is not taken
  /// as a plain colour: picking one makes the folder that kind, so a blue
  /// folder always means network gear.
  Future<void> setFolderColor(String id, int? color) async {
    final f = folders.where((e) => e.id == id).firstOrNull;
    if (f == null) return;
    final kind = FolderKind.ofColor(color);
    f.kind = kind;
    f.color = kind == null ? color : null;
    await _storage.saveFolders(folders);
    notifyListeners();
  }

  /// Gives every folder in [ids] the same look in one go, saved once: a
  /// [kind], else a plain [color] (a kind's colour still makes that kind),
  /// else none.
  Future<void> setFoldersStyle(Iterable<String> ids, {FolderKind? kind, int? color}) async {
    final wanted = ids.toSet();
    final k = kind ?? FolderKind.ofColor(color);
    for (final f in folders.where((f) => wanted.contains(f.id))) {
      f.kind = k;
      f.color = k == null ? color : null;
    }
    await _storage.saveFolders(folders);
    notifyListeners();
  }

  /// Makes a folder network, firewall or system ([kind]), or an ordinary one
  /// with no colour (null).
  Future<void> setFolderKind(String id, FolderKind? kind) async {
    final f = folders.where((e) => e.id == id).firstOrNull;
    if (f == null) return;
    f.kind = kind;
    f.color = null;
    await _storage.saveFolders(folders);
    notifyListeners();
  }

  /// The kind of folder [folderId], or of the nearest folder above it that
  /// has one or a colour: a colour picked nearer wins, as it does on screen.
  FolderKind? folderKindOf(String? folderId) {
    final seen = <String>{};
    var id = folderId;
    while (id != null && seen.add(id)) {
      final folder = folders.where((f) => f.id == id).firstOrNull;
      if (folder == null) return null;
      if (folder.kind != null) return folder.kind;
      if (folder.color != null) return null;
      id = folder.parentId;
    }
    return null;
  }

  /// The colour of folder [folderId], or of the nearest folder above it that
  /// has one: a customer's colour carries to the folders inside it.
  Color? folderColorOf(String? folderId) {
    final seen = <String>{};
    var id = folderId;
    while (id != null && seen.add(id)) {
      final folder = folders.where((f) => f.id == id).firstOrNull;
      if (folder == null) return null;
      if (folder.shownColor case final c?) return Color(c);
      id = folder.parentId;
    }
    return null;
  }

  /// The folder colour of the connection behind [tab], if any.
  Color? tabColorOf(OpenTab tab) {
    final id = tab.connectionId;
    if (id == null) return null;
    final conn = connections.where((c) => c.id == id).firstOrNull;
    return conn == null ? null : folderColorOf(conn.folderId);
  }

  Future<void> deleteFolder(String id) async {
    await backups.backUp(BackupReason.beforeDelete);
    folders.removeWhere((e) => e.id == id);
    // Children lose their folder, they are not deleted.
    for (final c in connections) {
      if (c.folderId == id) c.folderId = null;
    }
    for (final f in folders) {
      if (f.parentId == id) f.parentId = null;
    }
    for (final l in layouts) {
      if (l.folderId == id) l.folderId = null;
    }
    folderOrder = folderOrder.where((e) => e != id).toList();
    await _storage.saveFolders(folders);
    await _storage.saveConnections(connections);
    await _storage.saveLayouts(layouts);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_kFolderOrder, folderOrder);
    sync?.localChanged();
    notifyListeners();
  }

  Future<void> moveConnectionToFolder(String connectionId, String? folderId) {
    final c = connections.firstWhere((e) => e.id == connectionId);
    return moveConnectionsToFolders({c: folderId});
  }

  /// Move existing records in one save, preserving their order and identity.
  Future<void> moveConnectionsToFolders(Map<SavedConnection, String?> destinations) async {
    if (destinations.isEmpty) return;
    final previous = {for (final c in destinations.keys) c: c.folderId};
    destinations.forEach((c, folderId) => c.folderId = folderId);
    try {
      await _storage.saveConnections(connections);
    } catch (_) {
      for (final c in previous.keys) {
        if (c.folderId == destinations[c]) c.folderId = previous[c];
      }
      notifyListeners();
      rethrow;
    }
    notifyListeners();
  }

  // ---- Connection order ----

  /// Connection ids in the order the user arranged them by dragging. Ones not
  /// in it (never dragged, or new) come after, by name.
  List<String> connectionOrder = [];

  /// Sorts [list] (connections sharing a folder) by [connectionOrder], then
  /// name.
  List<SavedConnection> sortConnections(List<SavedConnection> list) {
    final rank = {for (var i = 0; i < connectionOrder.length; i++) connectionOrder[i]: i};
    return list
      ..sort((a, b) {
        final ra = rank[a.id], rb = rank[b.id];
        if (ra != null && rb != null) return ra.compareTo(rb);
        if (ra != null) return -1;
        if (rb != null) return 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
  }

  /// Puts the connections [ids] in [folderId] (null: top level), in front of
  /// [before], or at the end when [before] is null.
  Future<void> placeConnections(List<String> ids, String? folderId, {String? before}) async {
    final picked = connections.where((c) => ids.contains(c.id)).toList();
    if (picked.isEmpty) return;
    final changedFolder = picked.any((c) => c.folderId != folderId);
    // Together, in the order they were showing in.
    final moved = sortConnections(picked).map((c) => c.id).toList();
    for (final c in picked) {
      c.folderId = folderId;
    }
    final siblings = sortConnections(connections.where((c) => c.folderId == folderId).toList())
        .map((c) => c.id)
        .where((id) => !moved.contains(id))
        .toList();
    final at = before == null ? siblings.length : siblings.indexOf(before);
    siblings.insertAll(at < 0 ? siblings.length : at, moved);
    // The whole level is written out, so its order no longer depends on names.
    connectionOrder = [...connectionOrder.where((id) => !siblings.contains(id)), ...siblings];
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_kConnectionOrder, connectionOrder);
    sync?.localChanged();
    if (changedFolder) await _storage.saveConnections(connections);
  }

  /// Sorts selected connections by name within each folder, keeping the
  /// other connections in their places and preserving each folder assignment.
  Future<void> sortConnectionsByName(Iterable<String> ids) => sortConnectionsBy(ids, TreeSort.nameAscending);

  /// Sorts selected connections by numeric IP within each folder. Hostnames
  /// follow IP addresses in their current order; unselected slots stay put.
  Future<void> sortConnectionsByIp(Iterable<String> ids) => sortConnectionsBy(ids, TreeSort.ipAddress);

  /// Sorts the connections [ids] by [by] among themselves, folder by folder:
  /// the chosen ones take the places they held, in the new order, and every
  /// other connection stays where it was. Ties keep their current order.
  Future<void> sortConnectionsBy(Iterable<String> ids, TreeSort by) async {
    final chosen = ids.toSet();
    final folderIds = {for (final c in connections) if (chosen.contains(c.id)) c.folderId};
    var order = [...connectionOrder];
    for (final folderId in folderIds) {
      final level = sortConnections(connections.where((c) => c.folderId == folderId).toList());
      final picked = level.where((c) => chosen.contains(c.id)).toList();
      if (picked.length < 2) continue;
      final compare = _connectionComparator(by, picked);
      final originalIndex = {for (var i = 0; i < picked.length; i++) picked[i].id: i};
      picked.sort((a, b) {
        final c = compare(a, b);
        return c != 0 ? c : originalIndex[a.id]!.compareTo(originalIndex[b.id]!);
      });
      var next = 0;
      final arranged = [for (final c in level) chosen.contains(c.id) ? picked[next++].id : c.id];
      order = [...order.where((id) => !arranged.contains(id)), ...arranged];
    }
    if (listEquals(order, connectionOrder)) return;
    connectionOrder = order;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_kConnectionOrder, connectionOrder);
    sync?.localChanged();
  }

  static int Function(SavedConnection, SavedConnection) _connectionComparator(
    TreeSort by,
    List<SavedConnection> picked,
  ) {
    switch (by) {
      case TreeSort.nameAscending:
        return (a, b) => compareTurkish(a.name, b.name);
      case TreeSort.nameDescending:
        return (a, b) => compareTurkish(b.name, a.name);
      case TreeSort.deviceType:
        // Grouped by kind in the order the kinds are listed; unknown last.
        int rank(SavedConnection c) => c.device?.index ?? DeviceKind.values.length;
        return (a, b) {
          final kind = rank(a).compareTo(rank(b));
          return kind != 0 ? kind : compareTurkish(a.name, b.name);
        };
      case TreeSort.ipAddress:
        final addresses = {for (final c in picked) c.id: InternetAddress.tryParse(c.host.trim())};
        return (a, b) {
          final left = addresses[a.id], right = addresses[b.id];
          // Host names follow the addresses, in their current order.
          if (left == null || right == null) {
            if (left == null && right != null) return 1;
            if (right == null && left != null) return -1;
            return 0;
          }
          final family = (left.type == InternetAddressType.IPv4 ? 0 : 1)
              .compareTo(right.type == InternetAddressType.IPv4 ? 0 : 1);
          if (family != 0) return family;
          for (var i = 0; i < left.rawAddress.length; i++) {
            final octet = left.rawAddress[i].compareTo(right.rawAddress[i]);
            if (octet != 0) return octet;
          }
          return 0;
        };
    }
  }

  /// Sorts everything directly inside [folderId] (null: the top level):
  /// its connections by [by], and, for the name orders, its subfolders too.
  Future<void> sortFolderContents(String? folderId, TreeSort by) async {
    await sortConnectionsBy(connections.where((c) => c.folderId == folderId).map((c) => c.id), by);
    if (by == TreeSort.nameAscending || by == TreeSort.nameDescending) {
      await sortFoldersByName(
        folders.where((f) => f.parentId == folderId).map((f) => f.id),
        descending: by == TreeSort.nameDescending,
      );
    }
  }

  /// Sorts the whole list by [by]: the connections of every folder, and for
  /// the name orders the folders of every level too.
  Future<void> sortWholeList(TreeSort by) async {
    await sortConnectionsBy(connections.map((c) => c.id), by);
    if (by == TreeSort.nameAscending || by == TreeSort.nameDescending) {
      await sortFoldersByName(folders.map((f) => f.id), descending: by == TreeSort.nameDescending);
    }
  }

  // ---- Folder order and sidebar width ----

  /// Folder ids in the order the user arranged them by dragging. Folders not
  /// in it (never dragged, or new) come after, by name.
  List<String> folderOrder = [];

  /// Sorts [list] (folders sharing a parent) by [folderOrder], then name.
  List<ConnectionFolder> sortFolders(List<ConnectionFolder> list) {
    final rank = {for (var i = 0; i < folderOrder.length; i++) folderOrder[i]: i};
    return list
      ..sort((a, b) {
        final ra = rank[a.id], rb = rank[b.id];
        if (ra != null && rb != null) return ra.compareTo(rb);
        if (ra != null) return -1;
        if (rb != null) return 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
  }

  /// Puts the folders [ids] under [parentId] (null: top level), in front of
  /// [before], or at the end when [before] is null. A folder is never put
  /// inside itself.
  Future<void> placeFolders(List<String> ids, String? parentId, {String? before}) async {
    for (final id in ids) {
      await moveFolderToFolder(id, parentId);
    }
    final moved = ids.where((id) => folders.any((f) => f.id == id && f.parentId == parentId)).toList();
    if (moved.isEmpty) return;
    final siblings = sortFolders(folders.where((f) => f.parentId == parentId).toList())
        .map((f) => f.id)
        .where((id) => !moved.contains(id))
        .toList();
    final at = before == null ? siblings.length : siblings.indexOf(before);
    siblings.insertAll(at < 0 ? siblings.length : at, moved);
    // The whole level is written out, so its order no longer depends on names.
    folderOrder = [...folderOrder.where((id) => !siblings.contains(id)), ...siblings];
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_kFolderOrder, folderOrder);
    sync?.localChanged();
  }

  /// Sorts the folders [ids] by name, Turkish alphabet, among themselves:
  /// each level keeps its other folders where they were, and the chosen
  /// ones take the places they held, now in A-Z order. Parents do not change.
  Future<void> sortFoldersByName(Iterable<String> ids, {bool descending = false}) async {
    final chosen = ids.toSet();
    final parents = {for (final f in folders) if (chosen.contains(f.id)) f.parentId};
    var order = [...folderOrder];
    for (final parent in parents) {
      final level = sortFolders(folders.where((f) => f.parentId == parent).toList());
      final picked = level.where((f) => chosen.contains(f.id)).toList()
        ..sort((a, b) => descending ? compareTurkish(b.name, a.name) : compareTurkish(a.name, b.name));
      if (picked.length < 2) continue;
      var next = 0;
      final arranged = [for (final f in level) chosen.contains(f.id) ? picked[next++].id : f.id];
      order = [...order.where((id) => !arranged.contains(id)), ...arranged];
    }
    if (listEquals(order, folderOrder)) return;
    folderOrder = order;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_kFolderOrder, folderOrder);
    sync?.localChanged();
  }

  /// The connections in [folderId] and its subfolders, in the order the
  /// tree shows them: each folder's subfolders first, then its own
  /// connections.
  List<SavedConnection> connectionsUnder(String folderId) {
    final out = <SavedConnection>[];
    final seen = <String>{};
    void walk(String id) {
      if (!seen.add(id)) return;
      for (final sub in sortFolders(folders.where((f) => f.parentId == id).toList())) {
        walk(sub.id);
      }
      out.addAll(sortConnections(connections.where((c) => c.folderId == id).toList()));
    }

    walk(folderId);
    return out;
  }

  /// Opens every connection in [folderId] and its subfolders, each in a tab
  /// of its own. Returns how many were opened.
  ///
  /// The tabs are made in one go and only the first is shown: switching the
  /// screen to each in turn mounted and dropped one Remote Desktop pane after
  /// another while their sessions were still being created.
  Future<int> openFolder(String folderId) async {
    final all = connectionsUnder(folderId);
    if (all.isEmpty) return 0;
    final opened = [for (final conn in all) _openTab(conn)];
    activeTabIndex = tabs.indexOf(opened.first);
    paneLayout = PaneLeaf(opened.first.id);
    activeGroupId = null;
    notifyListeners();
    return all.length;
  }

  /// Brings back to the top level whatever the tree cannot reach: a folder,
  /// connection or layout whose folder does not exist, and folders inside
  /// one another in a loop (an edited or damaged import file), where the
  /// first folder of the loop is moved out. The tree is walked from the top,
  /// so these were stored but never shown. True if anything moved.
  bool _rescueUnreachable() {
    var changed = false;
    final ids = {for (final f in folders) f.id};
    for (final f in folders) {
      if (f.parentId != null && !ids.contains(f.parentId)) {
        f.parentId = null;
        changed = true;
      }
    }
    final byId = {for (final f in folders) f.id: f};
    for (final f in folders) {
      final seen = <String>{};
      var cursor = f.parentId;
      while (cursor != null && seen.add(cursor)) {
        if (cursor == f.id) {
          f.parentId = null;
          changed = true;
          break;
        }
        cursor = byId[cursor]?.parentId;
      }
    }
    for (final c in connections) {
      if (c.folderId != null && !ids.contains(c.folderId)) {
        c.folderId = null;
        changed = true;
      }
    }
    for (final l in layouts) {
      if (l.folderId != null && !ids.contains(l.folderId)) {
        l.folderId = null;
        changed = true;
      }
    }
    return changed;
  }

  /// [folderId] and every folder inside it, at any depth.
  Set<String> folderTree(String folderId) {
    final out = {folderId};
    var grew = true;
    while (grew) {
      grew = false;
      for (final f in folders) {
        if (f.parentId != null && out.contains(f.parentId) && out.add(f.id)) grew = true;
      }
    }
    return out;
  }

  /// Deletes the folders [folderIds] with everything inside them -- folders
  /// at any depth, their connections and saved layouts -- and the
  /// connections and layouts [connectionIds] and [layoutIds]. Open tabs stay
  /// open. One save at the end.
  Future<void> deleteItems({
    Iterable<String> folderIds = const [],
    Iterable<String> connectionIds = const [],
    Iterable<String> layoutIds = const [],
  }) async {
    await backups.backUp(BackupReason.beforeDelete);
    final goneFolders = <String>{for (final id in folderIds) ...folderTree(id)};
    final goneConnections = {
      ...connectionIds,
      for (final c in connections) if (c.folderId != null && goneFolders.contains(c.folderId)) c.id,
    };
    final goneLayouts = {
      ...layoutIds,
      for (final l in layouts) if (l.folderId != null && goneFolders.contains(l.folderId)) l.id,
    };
    for (final id in goneConnections) {
      _hostnameWatchers.remove(id)?.dispose();
    }
    folders.removeWhere((f) => goneFolders.contains(f.id));
    connections.removeWhere((c) => goneConnections.contains(c.id));
    layouts.removeWhere((l) => goneLayouts.contains(l.id));
    folderOrder = folderOrder.where((id) => !goneFolders.contains(id)).toList();
    connectionOrder = connectionOrder.where((id) => !goneConnections.contains(id)).toList();
    await _storage.saveFolders(folders);
    await _storage.saveConnections(connections);
    await _storage.saveLayouts(layouts);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_kFolderOrder, folderOrder);
    sync?.localChanged();
    await prefs.setStringList(_kConnectionOrder, connectionOrder);
    sync?.localChanged();
    notifyListeners();
  }

  static const double defaultSidebarWidth = 260;
  static const double minSidebarWidth = 200;
  static const double maxSidebarWidth = 640;

  /// The connections panel's width, dragged at its right edge.
  double sidebarWidth = defaultSidebarWidth;

  void setSidebarWidth(double width, {bool save = false}) {
    sidebarWidth = width.clamp(minSidebarWidth, maxSidebarWidth);
    notifyListeners();
    if (save) {
      SharedPreferences.getInstance().then((p) => p.setDouble(_kSidebarWidth, sidebarWidth));
    }
  }

  /// Whether the connections panel is shown. Kept across restarts.
  bool sidebarVisible = true;

  /// The account panel, shown in the sidebar in place of the connections.
  /// Not saved: the app always opens on the connections.
  bool accountPanelOpen = false;

  void setAccountPanelOpen(bool open) {
    if (accountPanelOpen == open) return;
    accountPanelOpen = open;
    if (open && !sidebarVisible) setSidebarVisible(true);
    notifyListeners();
  }

  void setSidebarVisible(bool visible) {
    if (sidebarVisible == visible) return;
    sidebarVisible = visible;
    notifyListeners();
    SharedPreferences.getInstance().then((p) => p.setBool(_kSidebarVisible, visible));
  }

  /// Folder expansion is saved independently of the sidebar's visibility.
  Set<String> _expandedSidebarFolders = const {};
  Set<String> get expandedSidebarFolders => _expandedSidebarFolders;

  void setExpandedSidebarFolders(Iterable<String> folderIds) {
    final expanded = Set<String>.unmodifiable(folderIds);
    if (setEquals(expanded, _expandedSidebarFolders)) return;
    _expandedSidebarFolders = expanded;
    unawaited(SharedPreferences.getInstance().then(
      (prefs) => prefs.setStringList(_kExpandedSidebarFolders, expanded.toList()),
    ));
    notifyListeners();
  }

  Future<void> moveFolderToFolder(String folderId, String? parentId) async {
    if (folderId == parentId) return;
    // Never let a folder become its own descendant.
    var cursor = parentId;
    while (cursor != null) {
      if (cursor == folderId) return;
      cursor = folders
          .firstWhere(
            (f) => f.id == cursor,
            orElse: () => ConnectionFolder(id: '', name: '', parentId: null),
          )
          .parentId;
    }
    final f = folders.firstWhere((e) => e.id == folderId);
    f.parentId = parentId;
    await _storage.saveFolders(folders);
    notifyListeners();
  }

  // ---- Connections ----

  /// The same identity used when cleaning up old duplicate connections.
  static String connectionIdentity(SavedConnection c) =>
      '${c.host.trim().toLowerCase()}\u0000${c.port}\u0000${c.protocol.name}\u0000${c.username.trim().toLowerCase()}';

  /// Saves a batch of new connections with a single write.
  Future<void> addConnections(List<SavedConnection> entries) async {
    connections.addAll(entries);
    try {
      await _storage.saveConnections(connections);
    } catch (_) {
      connections.removeWhere(entries.contains);
      notifyListeners();
      rethrow;
    }
    notifyListeners();
  }

  Future<void> upsertConnection(SavedConnection conn) async {
    final old = connections.where((e) => e.id == conn.id).firstOrNull;
    if (old != null && (old.host != conn.host || !conn.autoNamePending)) {
      _hostnameWatchers.remove(conn.id)?.dispose();
    }
    connections.removeWhere((e) => e.id == conn.id);
    connections.add(conn);
    await _storage.saveConnections(connections);
    notifyListeners();
  }

  Future<void> deleteConnection(String id) async {
    await backups.backUp(BackupReason.beforeDelete);
    _hostnameWatchers.remove(id)?.dispose();
    connections.removeWhere((e) => e.id == id);
    await _storage.saveConnections(connections);
    notifyListeners();
  }

  Future<void> renameConnection(String id, String newName) async {
    final c = connections.firstWhere((e) => e.id == id);
    _hostnameWatchers.remove(id)?.dispose();
    c.name = newName;
    c.autoNamePending = false;
    await _storage.saveConnections(connections);
    notifyListeners();
  }

  Future<SavedConnection> cloneConnection(String id) async {
    final source = connections.firstWhere((e) => e.id == id);
    final copy = SavedConnection(
      name: '${source.name}_clone',
      host: source.host,
      port: source.port,
      username: source.username,
      rememberPassword: source.rememberPassword,
      password: source.password,
      enablePassword: source.enablePassword,
      credentialProfileId: source.credentialProfileId,
      sshAlgorithms: source.sshAlgorithms,
      sshIdentity: source.sshIdentity,
      sshForwardAgent: source.sshForwardAgent,
      folderId: source.folderId,
      protocol: source.protocol,
      domain: source.domain,
      rdpClipboard: source.rdpClipboard,
      rdpWallpaper: source.rdpWallpaper,
      device: source.device,
      deviceManual: source.deviceManual,
    );
    connections.add(copy);
    await _storage.saveConnections(connections);
    notifyListeners();
    return copy;
  }

  // ---- Import / Export ----

  /// [connectionIds] restricts the export to a chosen subset (from the
  /// selection dialog); folders are included whenever they contain at least
  /// one exported connection or a kept sub-folder. Null exports everything.
  ({List<ConnectionFolder> folders, List<SavedConnection> connections}) _selectSubset(
    SyncData from,
    Set<String>? connectionIds,
  ) {
    final SyncData(:folders, :connections) = from;
    if (connectionIds == null) return (folders: folders, connections: connections);
    final selectedConnections = connections.where((c) => connectionIds.contains(c.id)).toList();
    final neededFolderIds = <String>{};
    void includeChain(String? folderId) {
      if (folderId == null || !neededFolderIds.add(folderId)) return;
      String? parentId;
      for (final f in folders) {
        if (f.id == folderId) {
          parentId = f.parentId;
          break;
        }
      }
      includeChain(parentId);
    }

    for (final c in selectedConnections) {
      includeChain(c.folderId);
    }
    final selectedFolders = folders.where((f) => neededFolderIds.contains(f.id)).toList();
    return (folders: selectedFolders, connections: selectedConnections);
  }

  /// A copy of [c] without its secrets, unless [passwordIds] includes it.
  /// Null [passwordIds] keeps everything (a backup of one's own data).
  /// [c] as the file holds it. Credential profiles are not exported, so a
  /// connection using one takes its user name (and, with passwords, its
  /// password) as its own: another computer has no such profile to look up.
  SavedConnection _forExport(SavedConnection c, Set<String>? passwordIds) {
    final withPassword = passwordIds == null || passwordIds.contains(c.id);
    final copy = SavedConnection.fromJson(resolved(c).toJson())
      ..password = resolved(c).password
      ..credentialProfileId = null;
    if (!withPassword) {
      copy.password = '';
      copy.rememberPassword = false;
      copy.enablePassword = '';
    } else if (!copy.rememberPassword) {
      copy.password = '';
    }
    return copy;
  }

  ({List<ConnectionFolder> folders, List<SavedConnection> connections}) _exportSubset(
    SyncData from,
    Set<String>? connectionIds,
    Set<String>? passwordIds,
  ) {
    final subset = _selectSubset(from, connectionIds);
    return (
      folders: subset.folders,
      connections: [for (final c in subset.connections) _forExport(c, passwordIds)],
    );
  }

  /// The saved layouts that go along with [subset]: those whose every
  /// connection is exported. One whose folder is not part of the export
  /// lands at the top level.
  List<SavedLayout> _exportLayouts(
    SyncData from,
    ({List<ConnectionFolder> folders, List<SavedConnection> connections}) subset,
  ) {
    final exported = {for (final c in subset.connections) c.id};
    final folderIds = {for (final f in subset.folders) f.id};
    return [
      for (final l in from.layouts)
        if (l.connectionIds.any((id) => id != null) &&
            l.connectionIds.every((id) => id == null || exported.contains(id)))
          SavedLayout(
            id: l.id,
            name: l.name,
            preset: l.preset,
            connectionIds: l.connectionIds,
            folderId: folderIds.contains(l.folderId) ? l.folderId : null,
            shape: l.shape,
          ),
    ];
  }

  /// Exports the workspace in use, or the one whose lists are [from].
  String exportAll({SyncData? from, Set<String>? connectionIds, Set<String>? passwordIds}) {
    final source = from ?? _open;
    final subset = _exportSubset(source, connectionIds, passwordIds);
    return _storage.exportJson(
        folders: subset.folders, connections: subset.connections, layouts: _exportLayouts(source, subset));
  }

  String exportAllXml({SyncData? from, Set<String>? connectionIds, Set<String>? passwordIds}) {
    final source = from ?? _open;
    final subset = _exportSubset(source, connectionIds, passwordIds);
    return _storage.exportXml(
        folders: subset.folders, connections: subset.connections, layouts: _exportLayouts(source, subset));
  }

  String exportAllCsv({SyncData? from, Set<String>? connectionIds, Set<String>? passwordIds}) {
    final source = from ?? _open;
    final subset = _exportSubset(source, connectionIds, passwordIds);
    return _storage.exportCsv(folders: subset.folders, connections: subset.connections);
  }

  /// Upserts a parsed folder/connection set by id — used for CommandS's own
  /// JSON/XML import once the user has picked which of the parsed entries to
  /// keep. Ids round-trip through our own export, so re-importing the same
  /// file updates in place instead of duplicating.
  Future<void> importParsed(
    List<ConnectionFolder> parsedFolders,
    List<SavedConnection> parsedConnections, {
    List<SavedLayout> parsedLayouts = const [],
  }) async {
    await backups.backUp(BackupReason.beforeImport);
    for (final f in parsedFolders) {
      final i = folders.indexWhere((e) => e.id == f.id);
      if (i == -1) {
        folders.add(f);
      } else {
        folders[i].name = f.name;
        folders[i].parentId = f.parentId;
      }
    }
    for (final c in parsedConnections) {
      final i = connections.indexWhere((e) => e.id == c.id);
      if (i == -1) {
        connections.add(c);
      } else {
        _keepLocalLogin(connections[i], c);
        connections[i] = c;
      }
    }
    // Layouts, keeping only panes whose connection now exists here; one left
    // with nothing to open is not worth importing.
    final known = {for (final c in connections) c.id};
    for (final l in parsedLayouts) {
      l.connectionIds = [for (final id in l.connectionIds) known.contains(id) ? id : null];
      if (l.connectionIds.every((id) => id == null)) continue;
      if (l.folderId != null && !folders.any((f) => f.id == l.folderId)) l.folderId = null;
      layouts.removeWhere((e) => e.id == l.id);
      layouts.add(l);
    }
    _rescueUnreachable();
    await _storage.saveFolders(folders);
    await _storage.saveConnections(connections);
    await _storage.saveLayouts(layouts);
    notifyListeners();
  }

  /// A file imported without passwords would otherwise wipe the ones this
  /// computer remembers for the same entry. What the file leaves empty is
  /// taken from [existing], but only while the entry still goes to the same
  /// place: a file that points a known entry at another host or user must
  /// not take the saved login along.
  void _keepLocalLogin(SavedConnection existing, SavedConnection incoming) {
    final login = resolved(existing);
    final samePlace = existing.host == incoming.host &&
        existing.port == incoming.port &&
        existing.protocol == incoming.protocol &&
        (incoming.username.isEmpty || login.username == incoming.username);
    if (!samePlace) return;
    final bringsLogin = incoming.password.isNotEmpty || incoming.credentialProfileId != null;
    if (!bringsLogin) {
      if (incoming.username.isEmpty) incoming.username = existing.username;
      incoming
        ..password = existing.password
        ..rememberPassword = existing.rememberPassword
        ..credentialProfileId = existing.credentialProfileId;
    }
    if (incoming.enablePassword.isEmpty) incoming.enablePassword = existing.enablePassword;
  }

  /// Ids in [result] come from the RDM export itself (see rdm_import.dart),
  /// so re-importing the same file updates matching entries in place instead
  /// of duplicating them. A locally-remembered password survives a re-import
  /// even though RDM never supplies one.
  Future<void> importRdm(RdmImportResult result) async {
    await backups.backUp(BackupReason.beforeImport);
    for (final f in result.folders) {
      final i = folders.indexWhere((e) => e.id == f.id);
      if (i == -1) {
        folders.add(f);
      } else {
        folders[i].name = f.name;
        folders[i].parentId = f.parentId;
      }
    }
    for (final c in result.connections) {
      final i = connections.indexWhere((e) => e.id == c.id);
      if (i == -1) {
        connections.add(c);
      } else {
        final existing = connections[i];
        // The password stays only while it still goes to the same place: a
        // file that points a known entry at another host must not take the
        // saved password along.
        final samePlace = existing.host == c.host &&
            existing.port == c.port &&
            existing.protocol == c.protocol &&
            existing.username == c.username;
        if (samePlace) {
          c.password = existing.password;
          c.rememberPassword = existing.rememberPassword;
        }
        connections[i] = c;
      }
    }
    final rescued = _rescueUnreachable();
    await _storage.saveFolders(folders);
    await _storage.saveConnections(connections);
    if (rescued) await _storage.saveLayouts(layouts);
    notifyListeners();
  }

  // ---- Tabs / sessions ----

  /// What the terminal area currently tiles — a single pane by default;
  /// dragging a tab chip onto another pane's edge splits it. Null means "just
  /// show the active tab", the common case, without a tree to walk.
  PaneNode? paneLayout;

  /// Always opens a tab — returns null once the tab is
  /// up; only used to report a same-tick failure (e.g. an unsafe host).
  Future<String?> openConnection(SavedConnection conn) async {
    openConnectionTab(conn);
    return null;
  }

  /// Opens and selects a tab, returning the exact tab created for this call.
  OpenTab openConnectionTab(SavedConnection conn) {
    final tab = _openTab(conn);
    _noteRecent(conn);
    activeTabIndex = tabs.length - 1;
    // A freshly opened connection takes over the view; Split view in the
    // tab bar puts it back alongside others.
    paneLayout = PaneLeaf(tab.id);
    activeGroupId = null;
    notifyListeners();
    return tab;
  }

  /// The names of folder [folderId] and the folders above it, outermost
  /// first, as the connection list shows them.
  List<String> folderNamesOf(String? folderId) {
    final folders = [for (final l in allLists) ...l.folders];
    final names = <String>[];
    final seen = <String>{};
    var id = folderId;
    while (id != null && seen.add(id)) {
      final folder = folders.where((f) => f.id == id).firstOrNull;
      if (folder == null) break;
      names.insert(0, folder.name);
      id = folder.parentId;
    }
    return names;
  }

  /// Saved connections opened most recently, newest first, by id. Shown on
  /// the welcome panel; ids of deleted connections are skipped when read.
  List<String> recentConnectionIds = [];
  static const maxRecentConnections = 6;

  /// The saved connections in [recentConnectionIds] that still exist.
  List<SavedConnection> get recentConnections => [
        for (final id in recentConnectionIds) ?connections.where((c) => c.id == id).firstOrNull,
      ];

  /// Puts a saved connection at the front of [recentConnectionIds]. Quick
  /// connections, which are not saved, are not remembered.
  void _noteRecent(SavedConnection conn) {
    if (!connections.any((c) => c.id == conn.id)) return;
    recentConnectionIds = [
      conn.id,
      ...recentConnectionIds.where((id) => id != conn.id && connections.any((c) => c.id == id)),
    ].take(maxRecentConnections).toList();
    unawaited(SharedPreferences.getInstance().then((p) => p.setStringList(_kRecentConnections, recentConnectionIds)));
  }

  int _tabSerial = 0;

  /// Creates a tab for [conn] without changing what is on screen.
  OpenTab _openTab(SavedConnection saved) {
    final conn = resolved(saved);
    final ssh = conn.protocol == ConnectionProtocol.ssh;
    final SessionController controller = conn.protocol == ConnectionProtocol.serial
        ? (SerialSessionController(
            port: conn.host,
            baud: conn.port,
            title: conn.name,
            recordByDefault: conn.recordSessionByDefault || recordSerialSessions,
          )
          ..logName = conn.name
          ..logFolders = folderNamesOf(conn.folderId))
        : conn.protocol == ConnectionProtocol.rdp
        // The embedding controller talks to a win32-only method channel
        // (windows/runner/rdp_plugin.cpp); anywhere else that channel does not
        // exist, which is what opening an RDP connection on macOS used to
        // fail on.
        ? (Platform.isWindows ? RdpSessionController(conn) : MacRdpSessionController(conn))
        : (PtySessionController(
            host: conn.host,
            port: conn.port,
            protocol: conn.protocol,
            username: conn.username,
            password: conn.rememberPassword ? conn.password : '',
            enablePassword: ssh ? conn.enablePassword : '',
            sshAlgorithms: conn.sshAlgorithms,
            sshIdentity: conn.sshIdentity,
            sshForwardAgent: conn.sshForwardAgent,
            tabTitle: conn.name,
            recordByDefault: conn.recordSessionByDefault,
          )
          ..logName = conn.name
          ..logFolders = folderNamesOf(conn.folderId));
    final tab = OpenTab(
      // Unique even when a layout opens several tabs within one microsecond.
      id: '${conn.id}-${DateTime.now().microsecondsSinceEpoch}-${_tabSerial++}',
      controller: controller,
      connectionId: conn.id,
      onStatusChanged: notifyListeners,
      onSessionEnded: addTimeToday,
    );
    if (controller is PtySessionController) {
      controller
        ..device = conn.device
        ..onDeviceDetected = (kind) => _deviceDetected(conn.id, kind);
    }
    if (controller is PtySessionController && controller.isSsh) {
      controller.answerLoginQuestionYes = conn.answerLoginQuestionYes;
      // Only a saved connection can remember the answer.
      if (connections.any((c) => c.id == conn.id)) {
        controller.onLoginAnswerRemembered = () => _rememberLoginYes(conn.id);
      }
      if (conn.autoNamePending && !_hostnameWatchers.containsKey(conn.id)) {
        _hostnameWatchers[conn.id] = HostnameDiscovery(
          output: controller.outputStream,
          status: controller.statusStream,
          onResult: (result) {
            _hostnameWatchers.remove(conn.id);
            _hostnameResult(conn.id, conn.host, controller, result);
          },
        );
      }
    }
    tabs.add(tab);
    homeShown = false;
    return tab;
  }

  /// A session worked out what it is connected to: kept for the
  /// connection's logo, unless one was picked by hand.
  Future<void> _deviceDetected(String connectionId, DeviceKind kind) async {
    final i = connections.indexWhere((c) => c.id == connectionId);
    if (i < 0) {
      // Quick connections can also acquire a set of terminal colours.
      if (_colorRules.isNotEmpty) notifyListeners();
      return;
    }
    final c = connections[i];
    if (c.deviceManual || c.device == kind) return;
    c.device = kind;
    await _storage.saveConnections(connections);
    notifyListeners();
  }

  Future<void> _hostnameResult(
    String connectionId,
    String openedHost,
    PtySessionController controller,
    HostnameDiscoveryResult result,
  ) async {
    final i = connections.indexWhere((c) => c.id == connectionId);
    if (i < 0) return;
    final c = connections[i];
    if (!c.autoNamePending || c.host != openedHost || c.protocol != ConnectionProtocol.ssh) return;
    c.autoNamePending = false;
    if (result.hostname != null) {
      c.name = result.hostname!;
      controller.tabTitle = c.name;
    } else {
      try {
        await _hostnameLog.record(
          connectionId: connectionId,
          reason: result.reason,
          outputChars: result.outputChars,
          device: c.device?.name,
        );
      } catch (error) {
        debugPrint('Could not write hostname diagnostics: $error');
      }
    }
    await _storage.saveConnections(connections);
    notifyListeners();
  }

  // ---- Saved layouts ----

  /// Saves the arrangement in [tabIds] (one per pane, reading order) as a
  /// layout in [folderId]. Panes holding a quick connection cannot be
  /// reopened later, so they are saved empty.
  Future<SavedLayout> saveLayout({
    required String name,
    required String? folderId,
    SplitPreset? preset,
    ZoneNode? shape,
    required List<String?> tabIds,
  }) async {
    assert(preset != null || shape != null);
    final byTab = {for (final t in tabs) t.id: t.connectionId};
    final layout = SavedLayout(
      name: name,
      folderId: folderId,
      // A custom shape is kept whole in the layout; an older version reads
      // the preset name only and falls back to side by side.
      preset: shape != null ? 'custom' : preset!.name,
      shape: shape?.toJson(),
      connectionIds: [for (final id in tabIds) id == null ? null : byTab[id]],
    );
    layouts.add(layout);
    await _storage.saveLayouts(layouts);
    notifyListeners();
    return layout;
  }

  /// Opens [layout]: each of its connections in a tab -- reusing a tab that
  /// is already open for that connection rather than opening a second
  /// session -- arranged as saved. Connections deleted since it was saved
  /// leave their pane out. Returns how many panes were filled.
  int openLayout(SavedLayout layout) {
    final preset =
        SplitPreset.values.where((p) => p.name == layout.preset).firstOrNull ?? SplitPreset.sideBySide;
    final shape = layout.shape == null ? null : ZoneNode.fromJson(layout.shape);
    final count = shape == null ? preset.slots : zoneCount(shape);
    final used = <String>{};
    final slots = <String?>[];
    for (var i = 0; i < count; i++) {
      final connId = i < layout.connectionIds.length ? layout.connectionIds[i] : null;
      final conn = connId == null ? null : connections.where((c) => c.id == connId).firstOrNull;
      if (conn == null) {
        slots.add(null);
        continue;
      }
      final existing = tabs.where((t) => t.connectionId == conn.id && !used.contains(t.id)).firstOrNull;
      final tab = existing ?? _openTab(conn);
      used.add(tab.id);
      slots.add(tab.id);
    }
    final tree = shape == null ? buildLayout(preset, slots) : buildFromShape(shape, slots);
    if (tree == null) {
      notifyListeners();
      return 0;
    }
    applyLayout(tree, name: layout.name);
    return slots.whereType<String>().length;
  }

  Future<void> renameLayout(String id, String name) async {
    layouts.firstWhere((l) => l.id == id).name = name;
    await _storage.saveLayouts(layouts);
    notifyListeners();
  }

  Future<void> moveLayoutToFolder(String id, String? folderId) async {
    layouts.firstWhere((l) => l.id == id).folderId = folderId;
    await _storage.saveLayouts(layouts);
    notifyListeners();
  }

  /// Puts the folders, connections and layouts of [entry] back, and shows
  /// them. Open tabs stay as they are. Returns false if the backup could not
  /// be read; nothing changes then.
  Future<bool> restoreBackup(BackupEntry entry) async {
    // Into the workspace it was taken from, not over the one in use.
    if (workspaces.visible.any((w) => w.id == entry.workspaceId)) await switchWorkspace(entry.workspaceId!);
    if (!await backups.restore(entry)) return false;
    _storage.loadFailed = false;
    folders = await _storage.loadFolders();
    connections = await _storage.loadConnections();
    layouts = await _storage.loadLayouts();
    credentialProfiles = await _storage.loadProfiles();
    if (_rescueUnreachable()) {
      await _storage.saveFolders(folders);
      await _storage.saveConnections(connections);
      await _storage.saveLayouts(layouts);
    }
    notifyListeners();
    return !_storage.loadFailed;
  }

  Future<void> deleteLayout(String id) async {
    await backups.backUp(BackupReason.beforeDelete);
    layouts.removeWhere((l) => l.id == id);
    await _storage.saveLayouts(layouts);
    notifyListeners();
  }

  /// Quick-connect for RDP: a one-off session with nothing saved. No
  /// credentials are passed, so the Remote Desktop client asks for them
  /// itself, the same way the SSH quick-connect falls back to a `login as:`
  /// prompt.
  void openQuickRdp({required String host, required int port}) {
    openConnection(SavedConnection(name: host, host: host, port: port, protocol: ConnectionProtocol.rdp));
  }

  void openQuickTelnet({required String host, required int port}) {
    openConnection(SavedConnection(name: host, host: host, port: port, protocol: ConnectionProtocol.telnet));
  }

  /// What a tab opened from quick connect was connected to, as an unsaved
  /// connection (host, port and protocol filled in) for its "Save
  /// connection" entry. Null for a tab that already is a saved connection.
  SavedConnection? unsavedConnectionOf(OpenTab tab) {
    final id = tab.connectionId;
    if (id != null && connections.any((c) => c.id == id)) return null;
    final c = tab.controller;
    if (c is PtySessionController) {
      return SavedConnection(
        name: c.host, host: c.host, port: c.port, protocol: c.protocol,
        sshAlgorithms: c.sshAlgorithms,
        sshIdentity: c.sshIdentity,
        sshForwardAgent: c.sshForwardAgent,
      );
    }
    final SavedConnection? rdp = c is RdpSessionController
        ? c.conn
        : c is MacRdpSessionController
        ? c.conn
        : null;
    if (rdp == null) return null;
    return SavedConnection(name: rdp.host, host: rdp.host, port: rdp.port, protocol: ConnectionProtocol.rdp);
  }

  /// After a quick connection was saved from its tab: the tab now counts as
  /// that connection (its dot in the tree, saved layouts) and takes its name.
  void linkTabToConnection(String tabId, SavedConnection conn) {
    for (final t in tabs) {
      if (t.id != tabId) continue;
      t.connectionId = conn.id;
      final c = t.controller;
      if (c is PtySessionController) c.tabTitle = conn.name;
      if (c is RdpSessionController) c.tabTitle = conn.name;
      if (c is MacRdpSessionController) c.tabTitle = conn.name;
    }
    notifyListeners();
  }

  // Patterns may contain private device names, so keep them local.
  List<TerminalColorRule> _colorRules = [];

  List<TerminalColorRule> colorRulesFor(DeviceKind device) =>
      _colorRules.where((rule) => rule.device == device).toList();

  List<TerminalColorRule> activeColorRules(OpenTab tab) {
    if (_colorRules.isEmpty) return const [];
    final saved = connections.where((c) => c.id == tab.connectionId).firstOrNull;
    final session = tab.controller;
    final device = saved?.device ?? (session is PtySessionController ? session.device : null);
    return _colorRules.where((rule) => rule.device == device && rule.enabled).toList();
  }

  Future<void> setColorRules(DeviceKind device, List<TerminalColorRule> rules) async {
    _colorRules = [
      ..._colorRules.where((rule) => rule.device != device),
      ...rules.where((rule) => rule.device == device && rule.valid),
    ];
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_kColorRules, _colorRules.map((rule) => rule.encode()).toList());
  }

  /// Interface states in colour (up green, down red), Settings > Terminal.
  bool get highlightKeywords => KeywordHighlighter.enabled;

  Future<void> setHighlightKeywords(bool enabled) async {
    KeywordHighlighter.enabled = enabled;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kHighlightKeywords, enabled);
  }

  bool _recordSerialSessions = false;
  bool get recordSerialSessions => _recordSerialSessions;

  Future<void> setRecordSerialSessions(bool enabled) async {
    if (_recordSerialSessions == enabled) return;
    _recordSerialSessions = enabled;
    for (final tab in tabs) {
      if (tab.controller case final SerialSessionController serial) {
        serial.recordByDefault = enabled;
      }
    }
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kRecordSerialSessions, enabled);
  }

  /// Opens a serial console (quick connect, Serial): [port] is COM3 on
  /// Windows, a /dev path on macOS.
  void openSerial({required String port, int baud = SerialSessionController.defaultBaud}) {
    final controller = SerialSessionController(port: port, baud: baud, recordByDefault: recordSerialSessions);
    final tab = OpenTab(
      id: 'serial-${DateTime.now().microsecondsSinceEpoch}-${_tabSerial++}',
      controller: controller,
      onStatusChanged: notifyListeners,
      onSessionEnded: addTimeToday,
    );
    tabs.add(tab);
    homeShown = false;
    activeTabIndex = tabs.length - 1;
    paneLayout = PaneLeaf(tab.id);
    activeGroupId = null;
    notifyListeners();
  }

  void openBlankHostOnly({required String host, required int port}) {
    final controller = PtySessionController(host: host, port: port);
    final tab = OpenTab(
      id: 'blank-${DateTime.now().microsecondsSinceEpoch}-${_tabSerial++}',
      controller: controller,
      onStatusChanged: notifyListeners,
      onSessionEnded: addTimeToday,
    );
    tabs.add(tab);
    homeShown = false;
    activeTabIndex = tabs.length - 1;
    paneLayout = PaneLeaf(tab.id);
    activeGroupId = null;
    notifyListeners();
  }

  // ---- Split groups ----

  final List<TabGroup> groups = [];

  /// The group on screen, if the tab area is showing one.
  String? activeGroupId;
  int _groupSerial = 0;

  TabGroup? groupOf(String tabId) => groups.where((g) => g.tabIds.contains(tabId)).firstOrNull;

  TabGroup? get activeGroup => groups.where((g) => g.id == activeGroupId).firstOrNull;

  /// Shows [group]'s split again, as it was left.
  void activateGroup(String id) {
    final g = groups.where((g) => g.id == id).firstOrNull;
    if (g == null) return;
    activeGroupId = g.id;
    paneLayout = g.layout;
    homeShown = false;
    final index = tabs.indexWhere((t) => t.id == g.tabIds.first);
    if (index != -1) activeTabIndex = index;
    notifyListeners();
  }

  // ---- Dragging tabs ----

  /// The plain tab being dragged, or null. Offers the drop targets in the
  /// tab area. A split's tab can be reordered but not split further, so it
  /// does not set this.
  String? draggingTabId;

  /// A tab's drag began or ended. Embedded RDP sessions step aside meanwhile:
  /// each is a native window over its pane, which would hide the drop targets
  /// and keep the drag from reaching Flutter.
  void setTabDrag({required bool active, String? tabId}) {
    RdpTabDrag.set(active);
    final next = active ? tabId : null;
    if (draggingTabId == next) return;
    draggingTabId = next;
    notifyListeners();
  }

  /// Moves the tabs [ids] together, keeping their order, in front of
  /// [beforeTabId], or to the end when it is null.
  void moveTabs(List<String> ids, String? beforeTabId) {
    final activeId = activeTabIndex >= 0 && activeTabIndex < tabs.length ? tabs[activeTabIndex].id : null;
    final moved = tabs.where((t) => ids.contains(t.id)).toList();
    if (moved.isEmpty) return;
    tabs.removeWhere((t) => ids.contains(t.id));
    final at = beforeTabId == null ? tabs.length : tabs.indexWhere((t) => t.id == beforeTabId);
    tabs.insertAll(at < 0 ? tabs.length : at, moved);
    if (activeId != null) activeTabIndex = tabs.indexWhere((t) => t.id == activeId);
    notifyListeners();
  }

  /// Whether the tab [tabId] can be dropped next to the pane showing
  /// [targetTabId]. Limited to what the Split view dialog can show.
  ///
  /// The tab on screen can be dropped on its own pane too: it moves to that
  /// side, and the next plain tab takes the other half. One already in the
  /// split moves to its new place.
  bool canDropTabBeside(String tabId, String targetTabId) {
    // A split's panes were laid out in Split View: a tab dragged onto one
    // never splits it further. Only its empty panes take a tab.
    if (paneLayout is PaneSplit) return false;
    final onScreen = tabIdsInLayout(paneLayout);
    if (!onScreen.contains(targetTabId)) return false;
    if (tabId == targetTabId) return onScreen.length == 1 && _partnerFor(tabId) != null;
    final after = onScreen.contains(tabId) ? onScreen.length : onScreen.length + 1;
    return after <= maxSplitPanes;
  }

  /// Splits the pane showing [targetTabId], putting [tabId] on [side] of it.
  void dropTabBeside(String tabId, String targetTabId, PaneSide side) {
    if (!canDropTabBeside(tabId, targetTabId)) return;
    var target = targetTabId;
    PaneNode base;
    if (tabId == targetTabId) {
      target = _partnerFor(tabId)!;
      base = PaneLeaf(target);
    } else {
      base = removeFromLayout(paneLayout, tabId)!;
    }
    applyLayout(insertBeside(base, target, tabId, side), editActive: activeGroupId != null);
  }

  /// The plain tab next to [tabId] (after it, else before), to share the
  /// screen with it.
  String? _partnerFor(String tabId) {
    final i = tabs.indexWhere((t) => t.id == tabId);
    final plain = [
      ...tabs.skip(i + 1),
      ...tabs.take(i < 0 ? 0 : i).toList().reversed,
    ].where((t) => groupOf(t.id) == null);
    return plain.firstOrNull?.id;
  }

  /// Takes one session out of its split, back to a tab of its own. The rest of
  /// the split stays on screen; a split left with one session is no longer one.
  void takeOutOfSplit(String tabId) {
    final g = groupOf(tabId);
    if (g == null) return;
    final wasActive = activeGroupId == g.id;
    final rest = g.tabIds.where((id) => id != tabId).toList();
    _takeFromGroups([tabId]);
    if (wasActive) {
      if (groups.contains(g)) {
        activeGroupId = g.id;
        paneLayout = g.layout;
      } else {
        activeGroupId = null;
        paneLayout = rest.isEmpty ? null : PaneLeaf(rest.first);
      }
    }
    notifyListeners();
  }

  /// Arranges the tab area as [preset] with [tabId] in [slot]. The other panes
  /// take what is on screen, then the other plain tabs; tabs that do not fit
  /// stay open behind their own chips.
  void dropTabInPreset(String tabId, SplitPreset preset, int slot) {
    final others = [
      ...tabIdsInLayoutOrdered(paneLayout),
      ...tabs.where((t) => groupOf(t.id) == null).map((t) => t.id),
    ].where((id) => id != tabId).toSet().toList();
    final slots = List<String?>.filled(preset.slots, null);
    slots[slot] = tabId;
    var next = 0;
    for (var i = 0; i < slots.length && next < others.length; i++) {
      if (slots[i] == null) slots[i] = others[next++];
    }
    applyLayout(buildLayout(preset, slots), editActive: activeGroupId != null);
  }

  /// Takes [tabIds] out of every group but [except], leaving an empty pane in
  /// each one's place; a group left with a single session is no longer a
  /// split and goes back to being a plain tab.
  void _takeFromGroups(Iterable<String> tabIds, {TabGroup? except}) {
    for (final g in [...groups]) {
      if (identical(g, except)) continue;
      // Asked before removing: removeFromLayout edits the tree in place and
      // can hand back the same root, so comparing roots afterwards missed a
      // change (a split with an empty pane left holding one session).
      if (!tabIds.any(g.tabIds.contains)) continue;
      // The session's pane stays, empty: the split keeps the shape it was
      // given (a pane next to it growing over the space moved the others
      // around). A split left with one session is no split any more.
      PaneNode? rest = g.layout;
      for (final id in tabIds) {
        rest = emptyPaneOf(rest, id);
      }
      // A split stays one, with its panes where they are, until its last
      // session goes: closing all but one does not jump to full screen.
      if (rest == null || tabIdsInLayout(rest).isEmpty) {
        groups.remove(g);
        if (activeGroupId == g.id) activeGroupId = null;
      } else {
        g.layout = rest;
      }
    }
  }

  /// Puts the session [tabId] in the empty pane [emptyId] of the split on
  /// screen. Coming from another pane of that split, it leaves that pane
  /// empty in turn; coming from elsewhere, it leaves its old split.
  void dropTabInEmptyPane(String emptyId, String tabId) {
    var layout = paneLayout;
    if (layout == null) return;
    if (tabIdsInLayout(layout).contains(tabId)) {
      layout = emptyPaneOf(layout, tabId);
    } else {
      _takeFromGroups([tabId], except: activeGroup);
    }
    applyLayout(fillEmptyPane(layout, emptyId, tabId), editActive: activeGroupId != null);
  }

  /// Opens [conn] straight into the empty pane [emptyId] of the split on
  /// screen, as if its new tab had been dropped there.
  void openConnectionInEmptyPane(String emptyId, SavedConnection conn) {
    final tab = _openTab(conn);
    _noteRecent(conn);
    dropTabInEmptyPane(emptyId, tab.id);
  }

  /// Whether the session [tabId] can swap places with the one in the pane
  /// [targetTabId]: both are in the split on screen.
  bool canSwapPanes(String tabId, String targetTabId) {
    if (tabId == targetTabId) return false;
    final onScreen = tabIdsInLayout(paneLayout);
    return onScreen.contains(tabId) && onScreen.contains(targetTabId);
  }

  /// Swaps the panes of two sessions of the split on screen; the layout and
  /// every other pane stay as they are.
  void swapPanes(String tabId, String targetTabId) {
    if (!canSwapPanes(tabId, targetTabId)) return;
    final swapped = mapPanes(paneLayout, (p) {
      if (p is PaneLeaf && p.tabId == tabId) return PaneLeaf(targetTabId);
      if (p is PaneLeaf && p.tabId == targetTabId) return PaneLeaf(tabId);
      return p;
    });
    applyLayout(swapped, editActive: activeGroupId != null);
  }

  /// Splits the group back into plain tabs; the sessions stay open.
  void ungroup(String id) {
    final g = groups.where((g) => g.id == id).firstOrNull;
    if (g == null) return;
    groups.remove(g);
    if (activeGroupId == id) {
      activeGroupId = null;
      paneLayout = PaneLeaf(g.tabIds.first);
    }
    notifyListeners();
  }

  /// Closes every session in the group.
  void closeGroup(String id) {
    final g = groups.where((g) => g.id == id).firstOrNull;
    if (g == null) return;
    for (final tabId in g.tabIds) {
      final index = tabs.indexWhere((t) => t.id == tabId);
      if (index != -1) closeTab(index);
    }
  }

  void closeTab(int index) {
    final tab = tabs.removeAt(index);
    tab.endSession(DateTime.now());
    _leaveBroadcast(tab);
    tab.controller.dispose();
    final group = groupOf(tab.id);
    if (group != null) {
      final wasActive = activeGroupId == group.id;
      _takeFromGroups([tab.id]);
      if (wasActive) {
        final still = groups.contains(group);
        // Its last session closed: the split is gone, the next tab shows.
        paneLayout = still ? group.layout : withoutEmptyPanes(removeFromLayout(paneLayout, tab.id));
        if (still) activeGroupId = group.id;
      }
    } else {
      paneLayout = withoutEmptyPanes(removeFromLayout(paneLayout, tab.id));
    }
    if (activeTabIndex >= tabs.length) activeTabIndex = tabs.length - 1;
    if (tabs.isEmpty) homeShown = false;
    if (paneLayout == null && tabs.isNotEmpty) {
      final next = tabs[activeTabIndex];
      final g = groupOf(next.id);
      if (g != null) {
        activeGroupId = g.id;
        paneLayout = g.layout;
      } else {
        activeGroupId = null;
        paneLayout = PaneLeaf(next.id);
      }
    }
    notifyListeners();
  }

  void setActiveTab(int index) {
    activeTabIndex = index;
    homeShown = false;
    // A tab in a split brings its split back; any other tab is shown on its
    // own, leaving the split to return to from its own tab.
    final g = groupOf(tabs[index].id);
    if (g != null) {
      activeGroupId = g.id;
      paneLayout = g.layout;
    } else {
      activeGroupId = null;
      paneLayout = PaneLeaf(tabs[index].id);
    }
    notifyListeners();
  }

  /// Shows [layout], as arranged in the Split view dialog or opened from a
  /// saved layout. More than one session makes it a group, shown as one
  /// tab: [editActive] (Split view) reworks the group on screen, otherwise
  /// a group of exactly these sessions is reused or a new one made. Null
  /// (nothing placed) leaves things alone.
  void applyLayout(PaneNode? layout, {String? name, bool editActive = false}) {
    if (layout == null) return;
    final ids = tabIdsInLayoutOrdered(layout);
    if (ids.isEmpty) return;
    final index = tabs.indexWhere((t) => t.id == ids.first);
    if (index != -1) activeTabIndex = index;
    if (ids.length < 2 && layout is! PaneSplit) {
      // One pane: the session is a plain tab again.
      final editing = editActive ? activeGroup : null;
      if (editing != null) groups.remove(editing);
      _takeFromGroups(ids);
      activeGroupId = null;
      paneLayout = withoutEmptyPanes(layout);
      notifyListeners();
      return;
    }
    var group = editActive ? activeGroup : null;
    group ??= groups
        .where((g) => g.tabIds.toSet().containsAll(ids) && g.tabIds.length == ids.length)
        .firstOrNull;
    if (group == null) {
      group = TabGroup(id: 'group-${_groupSerial++}', layout: layout, name: name);
      groups.add(group);
    } else {
      group.layout = layout;
      if (name != null) group.name = name;
    }
    _takeFromGroups(ids, except: group);
    activeGroupId = group.id;
    paneLayout = layout;
    notifyListeners();
  }
}

/// The orders the tree can put connections (and, by name, folders) in.
enum TreeSort { nameAscending, nameDescending, ipAddress, deviceType }

/// How power saver is chosen in Settings > General.
enum PowerSaverMode {
  off,
  on,

  /// Follows the computer's own energy saver.
  system;

  static PowerSaverMode? fromName(String? name) => PowerSaverMode.values.where((m) => m.name == name).firstOrNull;
}
