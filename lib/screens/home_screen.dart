import 'dart:async' show unawaited;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:xterm/xterm.dart' show TerminalView;

import '../app_version.dart';
import '../providers/app_state.dart';
import '../services/app_commands.dart';
import '../services/pty_session.dart';
import '../theme/app_mark.dart';
import '../theme/app_theme.dart';

import '../widgets/account_menu.dart';
import '../widgets/connection_tree.dart';
import '../widgets/command_palette.dart';
import '../widgets/custom_title_bar.dart';
import '../widgets/new_connection_dialog.dart';
import '../widgets/quick_connect_bar.dart';
import '../widgets/terminal_tabs.dart';
import '../widgets/update_dialog.dart';
import '../widgets/workspace_switcher.dart';
import 'settings_screen.dart';
import '../widgets/app_dialog.dart';
import '../widgets/quick_search.dart';
import '../l10n/strings.dart';

const double _collapsedSidebarWidth = 30;
const double _sidebarGripWidth = 7;

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  @override
  void initState() {
    super.initState();
    // Saved connections that could not be read are not saved over (see
    // StorageService.loadFailed); say so once, and offer the backups.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && context.read<AppState>().storageLoadFailed) _offerRestore();
    });
    HardwareKeyboard.instance.addHandler(_onKey);
    FocusManager.instance.addEarlyKeyEventHandler(_onSidebarKey);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    FocusManager.instance.removeEarlyKeyEventHandler(_onSidebarKey);
    super.dispose();
  }

  /// The default Ctrl+K searches outside a terminal. Inside one it belongs
  /// to the session; Ctrl+Shift+K remains its search shortcut.
  bool _onKey(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? true)) return false;
    final keyboard = HardwareKeyboard.instance;
    final app = context.read<AppState>();
    final command = app.commandFor(event, keyboard);
    if (command == null || command == AppCommandId.toggleSidebar || !app.canRunCommand(command)) return false;
    if (command == AppCommandId.quickSearch && event.logicalKey == LogicalKeyboardKey.keyK &&
        !keyboard.isShiftPressed) {
      final focused = FocusManager.instance.primaryFocus?.context;
      if (focused != null && focused.findAncestorWidgetOfExactType<TerminalView>() != null) return false;
    }
    unawaited(_runCommand(command));
    return true;
  }

  // Catch this key before xterm turns it into input for the remote machine.
  KeyEventResult _onSidebarKey(KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? true)) {
      return KeyEventResult.ignored;
    }
    final app = context.read<AppState>();
    final keyboard = HardwareKeyboard.instance;
    final hotkey = app.hotkeyFor(AppCommandId.toggleSidebar);
    if (hotkey?.matches(event, keyboard, includeRepeats: true) != true) {
      return KeyEventResult.ignored;
    }
    if (event is KeyDownEvent) {
      if (app.commandFor(event, keyboard) != AppCommandId.toggleSidebar) {
        return KeyEventResult.ignored;
      }
      unawaited(_runCommand(AppCommandId.toggleSidebar));
    }
    return KeyEventResult.handled;
  }

  Future<void> _runCommand(AppCommandId id) async {
    if (!mounted) return;
    final app = context.read<AppState>();
    if (!app.canRunCommand(id)) return;
    switch (id) {
      case AppCommandId.palette:
        final chosen = await showCommandPalette(context);
        if (chosen != null && mounted) await _runCommand(chosen);
      case AppCommandId.quickSearch:
        // Where the mouse is, so the eye need not travel to the title bar.
        await showQuickSearch(context, at: lastPointerPosition);
      case AppCommandId.settings:
        await showSettings(context);
      case AppCommandId.toggleSidebar:
        app.setSidebarVisible(!app.sidebarVisible);
      case AppCommandId.copyName:
        final tab = app.commandTab!;
        await Clipboard.setData(ClipboardData(text: app.commandConnection?.name ?? tab.controller.tabTitle ?? tab.controller.host));
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Connection name copied'))));
      case AppCommandId.copyAddress:
        await Clipboard.setData(ClipboardData(text: app.commandTab!.controller.host));
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Host address copied'))));
      case AppCommandId.copyPassword:
        await Clipboard.setData(ClipboardData(text: app.commandPassword!));
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Host password copied'))));
      case AppCommandId.typePassword:
        (app.commandTab!.controller as PtySessionController).sendInput(app.commandPassword!);
    }
  }

  Future<void> _offerRestore() async {
    final open = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AppDialog(
        title: tr('Your connections could not be read'),
        icon: Icons.warning_amber_rounded,
        width: 460,
        body: Text(
          tr('The saved connections are still there but could not be read, so nothing is saved over them. '
              'Restore the latest backup from Settings > Connections.'),
          style: const TextStyle(fontSize: 13, height: 1.45),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(false), child: Text(tr('Later'))),
          ElevatedButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(tr('Open backups')),
          ),
        ],
      ),
    );
    if (open == true && mounted) await showSettings(context, page: SettingsPage.connections);
  }

  @override
  Widget build(BuildContext context) {
    final width = context.select<AppState, double>((a) => a.sidebarWidth);
    final sidebarVisible = context.select<AppState, bool>((a) => a.sidebarVisible);
    return Scaffold(
      // Remembers where the mouse is, for Ctrl+K to open there.
      body: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerHover: (e) => lastPointerPosition = e.position,
        onPointerMove: (e) => lastPointerPosition = e.position,
        onPointerDown: (e) => lastPointerPosition = e.position,
        child: LayoutBuilder(
          builder: (context, bounds) {
            final sidebarSpace = bounds.maxWidth - 340 - _sidebarGripWidth;
            // The panel's fixed rows need 253 px on Windows, a little less on macOS.
            final sidebarFits = sidebarSpace >= AppState.minSidebarWidth &&
                bounds.maxHeight >= 260;
            final showSidebar = sidebarVisible && sidebarFits;
            // At the size of a title strip, there is no room for pane
            // controls. The session controllers keep running in AppState.
            final showBody = bounds.maxWidth >= 250 && bounds.maxHeight >= 140;
            return Stack(
              children: [
                _buildLayout(
                  context,
                  width: showSidebar ? width.clamp(0.0, sidebarSpace) : 0,
                  sidebarVisible: showSidebar,
                  showBody: showBody,
                  showSearch: bounds.maxWidth >= 460,
                  // A very short window keeps its height for the list.
                  showWorkspace: bounds.maxHeight >= 400,
                ),
                if (showBody && !showSidebar)
                  Positioned(
                    top: 0, bottom: 0, left: 0,
                    child: _CollapsedSidebarRail(canExpand: sidebarFits),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildLayout(
    BuildContext context, {
    required double width,
    required bool sidebarVisible,
    required bool showBody,
    required bool showSearch,
    required bool showWorkspace,
  }) {
    return SizedBox.expand(
      child: Column(
        children: [
          CustomTitleBar(
            showLeadingBranding: sidebarVisible,
            center: showSearch
                ? const _TitleSearchBox()
                : showBody ? const SizedBox.shrink() : null,
          ),
          if (showBody) Expanded(
            child: Row(
              children: [
                if (sidebarVisible) SizedBox(
                  width: width,
                  child: Column(
                    children: [
                      // The account panel takes the connections' place, header and all.
                      if (context.watch<AppState>().accountPanelOpen) ...[
                        Container(
                          height: 32,
                          padding: const EdgeInsets.only(left: 8, right: 4),
                          decoration: BoxDecoration(
                            border: Border(bottom: BorderSide(color: Theme.of(context).dividerColor)),
                          ),
                          child: Row(
                            children: [
                              Expanded(child: _SidebarCaption(tr('Account'))),
                              _HeaderIcon(
                                key: const Key('account-panel-close'),
                                icon: Icons.close,
                                tooltip: tr('Close'),
                                onTap: () => context.read<AppState>().setAccountPanelOpen(false),
                              ),
                            ],
                          ),
                        ),
                        const Expanded(child: SingleChildScrollView(child: AccountCard())),
                      ] else ...[
                      if (showWorkspace) const WorkspaceSwitcher(),
                      Container(
                        height: 32,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        decoration: BoxDecoration(
                          border: Border(bottom: BorderSide(color: Theme.of(context).dividerColor)),
                        ),
                        child: Row(
                          children: [
                            // The panel's name, or in its place the update
                            // on offer, once a newer release has been found.
                            Expanded(child: UpdateNote(otherwise: _SidebarCaption(tr('Connections')))),
                            const SizedBox(width: 8),
                            // A small button: the list below is what the panel is for.
                            Tooltip(
                              message: tr('New Connection'),
                              child: ElevatedButton.icon(
                                key: const Key('sidebar-new-connection'),
                                style: ElevatedButton.styleFrom(
                                  padding: const EdgeInsets.symmetric(horizontal: 9),
                                  minimumSize: const Size(0, UpdateNote.actionHeight),
                                  fixedSize: const Size.fromHeight(UpdateNote.actionHeight),
                                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                                ),
                                onPressed: () => showNewConnectionDialog(context),
                                icon: const Icon(Icons.add, size: 14),
                                label: Text(tr('New'), style: const TextStyle(fontSize: 12)),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const Expanded(child: ConnectionTree()),
                      const QuickConnectBar(),
                      ],
                      // Hiding the panel and Settings sit at its foot, out
                      // of the title bar.
                      Container(
                        key: const Key('sidebar-footer'),
                        height: 30,
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        decoration: BoxDecoration(
                          border: Border(top: BorderSide(color: Theme.of(context).dividerColor)),
                        ),
                        child: Row(
                          children: [
                            _HeaderIcon(
                              key: const Key('sidebar-toggle'),
                              icon: Icons.keyboard_double_arrow_left_rounded,
                              tooltip: tr('Hide Sidebar'),
                              onTap: () => context.read<AppState>().setSidebarVisible(false),
                            ),
                            const Spacer(),
                            // Theme, terminal colours, import/export and
                            // updates all live on the Settings page.
                            _HeaderIcon(
                              key: const Key('sidebar-settings'),
                              icon: Icons.settings_outlined,
                              tooltip: tr('Settings'),
                              onTap: () => showSettings(context),
                            ),
                            const AccountButton(),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                if (sidebarVisible) const _SidebarResizer(),
                if (!sidebarVisible) const SizedBox(width: _collapsedSidebarWidth),
                // Sessions take whatever the panel leaves: terminals re-wrap
                // and RDP sessions resize to the new pane.
                Expanded(child: TerminalTabsArea(sidebarVisible: sidebarVisible)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// The connections panel's right edge: drag to make it wider or narrower
/// (long names stop being cut off), double-click to go back to the default.
class _SidebarResizer extends StatefulWidget {
  const _SidebarResizer();

  @override
  State<_SidebarResizer> createState() => _SidebarResizerState();
}

class _SidebarResizerState extends State<_SidebarResizer> {
  bool _hover = false;
  bool _dragging = false;

  @override
  Widget build(BuildContext context) {
    final app = context.read<AppState>();
    final theme = Theme.of(context);
    final active = _hover || _dragging;
    return MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onHorizontalDragStart: (_) => setState(() => _dragging = true),
        onHorizontalDragUpdate: (d) => app.setSidebarWidth(app.sidebarWidth + d.delta.dx),
        onHorizontalDragEnd: (_) {
          setState(() => _dragging = false);
          app.setSidebarWidth(app.sidebarWidth, save: true);
        },
        onDoubleTap: () => app.setSidebarWidth(AppState.defaultSidebarWidth, save: true),
        // A wider grip than the 1px line it draws, so it is easy to catch.
        child: SizedBox(
          width: _sidebarGripWidth,
          child: Center(
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 120),
              width: active ? 3 : 1,
              color: active ? theme.colorScheme.primary.withValues(alpha: 0.5) : theme.dividerColor,
            ),
          ),
        ),
      ),
    );
  }
}

/// Small fixed-size icon button that never claims Material's 48px tap
/// target — keeps the 32px header row from overflowing.
class _HeaderIcon extends StatelessWidget {
  const _HeaderIcon({super.key, required this.icon, required this.tooltip, required this.onTap});
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        child: Padding(padding: const EdgeInsets.all(5), child: Icon(icon, size: 15)),
      ),
    );
  }
}

/// The search box in the middle of the title bar: a click turns it into the
/// search field, the same size and place, with the results under it.
class _TitleSearchBox extends StatefulWidget {
  const _TitleSearchBox();

  static final _boxKey = GlobalKey();

  /// Opens quick search in the title bar's box; in the middle of the screen
  /// only if the box is not on screen.
  static Future<void> open(BuildContext context) {
    final box = _boxKey.currentContext?.findRenderObject() as RenderBox?;
    final anchor = box != null && box.attached ? box.localToGlobal(Offset.zero) & box.size : null;
    return showQuickSearch(context, anchor: anchor);
  }

  @override
  State<_TitleSearchBox> createState() => _TitleSearchBoxState();
}

class _TitleSearchBoxState extends State<_TitleSearchBox> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final accent = Theme.of(context).colorScheme.primary;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        key: const Key('quick-search-button'),
        onTap: () => _TitleSearchBox.open(context),
        child: AnimatedContainer(
          key: _TitleSearchBox._boxKey,
          duration: const Duration(milliseconds: 120),
          width: 300,
          height: 23,
          padding: const EdgeInsets.symmetric(horizontal: 9),
          decoration: BoxDecoration(
            color: _hover ? palette.panelAlt : palette.panel,
            border: Border.all(color: _hover ? accent.withValues(alpha: 0.45) : palette.border),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Row(
            children: [
              Icon(Icons.search, size: 14, color: palette.textDim),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  tr('Search connections and folders'),
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: palette.textDim),
                ),
              ),
              Text(Platform.isMacOS ? '⌘K' : 'Ctrl K', style: TextStyle(fontSize: 10.5, color: palette.textDim.withValues(alpha: 0.8))),
            ],
          ),
        ),
      ),
    );
  }
}

/// The sidebar header's name for the list, in small capitals.
class _SidebarCaption extends StatelessWidget {
  const _SidebarCaption(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(left: 2),
      child: Text(
        upper(text),
        key: const Key('sidebar-caption'),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        softWrap: false,
        style: TextStyle(fontSize: 11, letterSpacing: 0.6, color: AppPalette.of(context).textDim),
      ),
    );
  }
}

/// The app's mark at the top of the hidden panel's strip. A beta adds an
/// amber BETA tag under it; a normal release shows the mark alone.
class RailBrand extends StatelessWidget {
  const RailBrand({super.key, required this.beta});

  final bool beta;

  /// The tag's colour: amber reads on every accent and theme.
  static const tagColor = Color(0xFFFFC857);
  static const _size = 16.0;

  /// The widest the tag may get, so it stays inside the 30 px strip.
  static const tagMaxWidth = 22.0;

  @override
  Widget build(BuildContext context) {
    if (!beta) return const AppMark(size: _size);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const AppMark(size: _size),
        const SizedBox(height: 3),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: tagMaxWidth),
          // Shrinks the text rather than let a wider font spill past the strip.
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Container(
              key: const Key('sidebar-beta-mark'),
              padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 1),
              decoration: BoxDecoration(color: tagColor, borderRadius: BorderRadius.circular(3)),
              child: const Text(
                'BETA',
                maxLines: 1,
                style: TextStyle(fontSize: 7, height: 1.1, fontWeight: FontWeight.w800, letterSpacing: 0.3, color: Color(0xFF3A2600)),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Keeps Settings and the show button available when the panel is hidden.
class _CollapsedSidebarRail extends StatelessWidget {
  const _CollapsedSidebarRail({required this.canExpand});

  final bool canExpand;

  @override
  Widget build(BuildContext context) {
    final divider = Theme.of(context).dividerColor;
    return Container(
      key: const Key('sidebar-rail'),
      width: _collapsedSidebarWidth,
      decoration: BoxDecoration(border: Border(right: BorderSide(color: divider))),
      child: Column(
        children: [
          Padding(
            // On macOS, leave room for the native window controls.
            padding: EdgeInsets.only(left: 4, top: Platform.isMacOS ? kTitleBarHeight + 10 : 10),
            child: Semantics(
              label: appName,
              excludeSemantics: true,
              child: const RailBrand(key: Key('sidebar-compact-branding'), beta: buildChannel == ReleaseChannel.beta),
            ),
          ),
          const Padding(padding: EdgeInsets.only(top: 10), child: WorkspaceRailButton()),
          const Spacer(),
          SizedBox(height: 30, child: Center(child: AccountButton(inRail: true, canExpand: canExpand))),
          SizedBox(
            height: 30,
            child: Align(
              alignment: Alignment.centerRight,
              child: _HeaderIcon(
                key: const Key('sidebar-settings'),
                icon: Icons.settings_outlined,
                tooltip: tr('Settings'),
                onTap: () => showSettings(context),
              ),
            ),
          ),
          if (canExpand) Container(
            height: 30,
            alignment: Alignment.centerLeft,
            padding: const EdgeInsets.only(left: 4),
            decoration: BoxDecoration(border: Border(top: BorderSide(color: divider))),
            child: _HeaderIcon(
              key: const Key('sidebar-toggle'),
              icon: Icons.keyboard_double_arrow_right_rounded,
              tooltip: tr('Show Sidebar'),
              onTap: () => context.read<AppState>().setSidebarVisible(true),
            ),
          ),
        ],
      ),
    );
  }
}
