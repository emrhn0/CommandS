import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../l10n/strings.dart';
import '../providers/app_state.dart';
import '../services/sync/sync_service.dart';
import '../services/workspace_store.dart';
import '../theme/app_theme.dart';
import 'app_dialog.dart';
import 'app_select.dart';
import 'context_menu.dart';

/// What a workspace's tile can show, by the name it is saved under.
const workspaceIcons = <String, (IconData, String)>{
  'server': (Icons.dns_outlined, 'Server'),
  'work': (Icons.work_outline_rounded, 'Work'),
  'home': (Icons.home_outlined, 'Home'),
  'building': (Icons.apartment_rounded, 'Company'),
  'lab': (Icons.science_outlined, 'Lab'),
  'network': (Icons.hub_outlined, 'Network'),
  'star': (Icons.star_outline_rounded, 'Star'),
};

const workspaceColors = <String, (Color, String)>{
  'blue': (Color(0xFF378ADD), 'Blue'),
  'purple': (Color(0xFF7F77DD), 'Purple'),
  'teal': (Color(0xFF1D9E75), 'Teal'),
  'orange': (Color(0xFFE07B39), 'Orange'),
  'pink': (Color(0xFFD4537E), 'Pink'),
  'yellow': (Color(0xFFC9962B), 'Yellow'),
};

String workspaceName(Workspace w) => w.name.isEmpty ? tr('My workspace') : w.name;

/// The workspace's icon on its colour, tinted to sit on any theme.
class WorkspaceTile extends StatelessWidget {
  const WorkspaceTile({super.key, required this.icon, required this.color, this.size = 26});

  final String icon;
  final String color;
  final double size;

  @override
  Widget build(BuildContext context) {
    final base = (workspaceColors[color] ?? workspaceColors.values.first).$1;
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: base.withValues(alpha: dark ? 0.26 : 0.18),
        borderRadius: BorderRadius.circular(size * 0.27),
      ),
      child: Icon(
        (workspaceIcons[icon] ?? workspaceIcons.values.first).$1,
        size: size * 0.6,
        color: Color.lerp(base, dark ? Colors.white : Colors.black, dark ? 0.45 : 0.4),
      ),
    );
  }
}

/// Picks the workspace a list is of, wherever folders and connections are
/// shown outside the sidebar. Not there while there is only one.
class WorkspaceSelect extends StatefulWidget {
  const WorkspaceSelect({super.key, required this.value, required this.onChanged, this.label});

  final Workspace value;

  /// Called again once the items of a workspace never opened on this computer
  /// have arrived.
  final ValueChanged<Workspace> onChanged;
  final String? label;

  @override
  State<WorkspaceSelect> createState() => _WorkspaceSelectState();
}

class _WorkspaceSelectState extends State<WorkspaceSelect> {
  bool _busy = false;
  bool _failed = false;

  Future<void> _pick(AppState app, Workspace w) async {
    setState(() {
      _busy = true;
      _failed = false;
    });
    widget.onChanged(w);
    var ok = false;
    try {
      ok = await app.bringWorkspace(w);
    } catch (e) {
      debugPrint('A workspace could not be brought here: ${e.runtimeType}');
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _failed = !ok;
    });
    widget.onChanged(w);
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final shown = app.workspaces.visible;
    if (shown.length < 2) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.label case final label?)
            Padding(
              padding: const EdgeInsets.only(left: 1, bottom: 4),
              child: Text(label, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500)),
            ),
          IgnorePointer(
            ignoring: _busy,
            child: AppSelect<String>(
              key: const Key('workspace-select'),
              value: widget.value.id,
              onChanged: (id) => _pick(app, shown.firstWhere((w) => w.id == id)),
              items: [
                for (final w in shown)
                  AppSelectItem(w.id, workspaceName(w), leading: WorkspaceTile(icon: w.icon, color: w.color, size: 20)),
              ],
            ),
          ),
          if (_busy) const LinearProgressIndicator(minHeight: 2),
          if (_failed)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                tr('This workspace could not be brought to this computer, so nothing changed. Check your connection and try again.'),
                style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.error),
              ),
            ),
        ],
      ),
    );
  }
}

/// Where a workspace is kept and, for the one in use, how its sync is going.
String workspaceStatus(AppState app, Workspace w) {
  final sync = app.sync;
  if (w.account == null || (!w.attached && !(sync?.signedIn ?? false))) return tr('Only on this computer');
  if (sync == null || !sync.signedIn) return tr('Signed out, not syncing');
  if (sync.waitsForServer(w)) return tr('Not synced yet: waiting for the server');
  if (w != app.workspaces.current) {
    // Offline is offline for all of them, unless only the open one waits.
    final offline = sync.shownStatus == SyncStatus.offline && !sync.waitsForServer(app.workspaces.current);
    return offline ? tr('Offline') : tr('Synced with your account');
  }
  return switch (sync.shownStatus) {
    SyncStatus.upToDate => tr('Synced, up to date'),
    SyncStatus.offline => tr('Offline'),
    SyncStatus.needsKey || SyncStatus.confirmDeletes => tr('Waiting for you'),
    SyncStatus.storageError => tr('Sync is paused'),
    _ => tr('Synced with your account'),
  };
}

/// The workspace in use, at the top of the sidebar; a click lists them all.
class WorkspaceSwitcher extends StatefulWidget {
  const WorkspaceSwitcher({super.key});

  @override
  State<WorkspaceSwitcher> createState() => _WorkspaceSwitcherState();
}

class _WorkspaceSwitcherState extends State<WorkspaceSwitcher> {
  final _menu = MenuController();
  final _focus = FocusNode(debugLabel: 'WorkspaceSwitcher');
  bool _byMouse = false;

  /// The menu hands the focus back to the button, whose focus color would then
  /// stay on as if the mouse were over it. Only the keyboard needs it.
  void _closed() {
    if (!_byMouse) return;
    _byMouse = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.unfocus();
    });
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  Widget _label(AppState app, Workspace w, AppPalette palette) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(workspaceName(w),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12.5, height: 1.25, fontWeight: FontWeight.w600, color: palette.text)),
          Text(workspaceStatus(app, w),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, height: 1.25, fontWeight: FontWeight.w400, color: palette.textDim)),
        ],
      );

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    if (app.workspaces.all.isEmpty) return const SizedBox(height: 50);
    return ListenableBuilder(
      listenable: app.sync ?? const AlwaysStoppedAnimation(0),
      builder: (context, _) => Padding(
        padding: const EdgeInsets.fromLTRB(6, 6, 6, 6),
        child: LayoutBuilder(builder: (context, box) => _build(context, app, box.maxWidth)),
      ),
    );
  }

  Widget _build(BuildContext context, AppState app, double width) {
    final palette = AppPalette.of(context);
    final accent = Theme.of(context).colorScheme.primary;
    final current = app.workspaces.current;
    ButtonStyle row(bool selected) => ButtonStyle(
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          visualDensity: VisualDensity.standard,
          minimumSize: WidgetStatePropertyAll(Size(width - 10, 40)),
          maximumSize: WidgetStatePropertyAll(Size(width - 10, double.infinity)),
          padding: const WidgetStatePropertyAll(EdgeInsets.only(left: 7, right: 3)),
          shape: WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius: BorderRadius.circular(6))),
          backgroundColor: WidgetStatePropertyAll(selected ? accent.withValues(alpha: 0.10) : Colors.transparent),
          overlayColor: WidgetStatePropertyAll(accent.withValues(alpha: 0.10)),
        );
    return MenuAnchor(
      controller: _menu,
      childFocusNode: _focus,
      onClose: _closed,
      alignmentOffset: const Offset(0, 4),
      style: MenuStyle(
        backgroundColor: WidgetStatePropertyAll(palette.panel),
        surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
        shadowColor: WidgetStatePropertyAll(Colors.black.withValues(alpha: 0.45)),
        elevation: const WidgetStatePropertyAll(10),
        padding: const WidgetStatePropertyAll(EdgeInsets.all(4)),
        minimumSize: WidgetStatePropertyAll(Size(width, 0)),
        maximumSize: WidgetStatePropertyAll(Size(width, 420)),
        shape: WidgetStatePropertyAll(RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: BorderSide(color: palette.border),
        )),
      ),
      menuChildren: [
        for (final w in app.workspaces.visible)
          MenuItemButton(
            key: Key('workspace-${w.id}'),
            style: row(w == current),
            onPressed: () => app.switchWorkspace(w.id),
            child: Row(children: [
              WorkspaceTile(icon: w.icon, color: w.color),
              const SizedBox(width: 9),
              Expanded(child: _label(app, w, palette)),
              if (w == current) Icon(Icons.check_rounded, size: 15, color: palette.text),
              IconButton(
                key: Key('workspace-settings-${w.id}'),
                tooltip: tr('Workspace settings'),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(width: 26, height: 26),
                iconSize: 15,
                color: palette.textDim,
                icon: const Icon(Icons.settings_outlined),
                onPressed: () {
                  _menu.close();
                  showWorkspaceDialog(context, w);
                },
              ),
            ]),
          ),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 6),
          child: Divider(height: 1, color: palette.border),
        ),
        MenuItemButton(
          key: const Key('workspace-new'),
          style: row(false),
          onPressed: () => showWorkspaceDialog(context, null),
          child: Row(children: [
            SizedBox(width: 26, child: Icon(Icons.add_rounded, size: 18, color: palette.textDim)),
            const SizedBox(width: 9),
            Expanded(
              child: Text(tr('New workspace'),
                  overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12.5, color: palette.text)),
            ),
          ]),
        ),
      ],
      builder: (context, menu, _) => Material(
        color: palette.panelAlt,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: BorderSide(color: palette.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const Key('workspace-switcher'),
          focusNode: _focus,
          onTapDown: (_) => _byMouse = true,
          onTap: () => menu.isOpen ? menu.close() : menu.open(),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(7, 6, 6, 6),
            child: Row(children: [
              WorkspaceTile(icon: current.icon, color: current.color),
              const SizedBox(width: 9),
              Expanded(child: _label(app, current, palette)),
              Icon(Icons.unfold_more_rounded, size: 16, color: palette.textDim),
            ]),
          ),
        ),
      ),
    );
  }
}

/// The workspace in use on the collapsed rail. Its menu is a route, so an RDP
/// session beside it makes way for it.
class WorkspaceRailButton extends StatelessWidget {
  const WorkspaceRailButton({super.key});

  Future<void> _open(BuildContext context, AppState app) async {
    final box = context.findRenderObject() as RenderBox;
    final picked = await showContextMenu(
      context,
      anchor: box.localToGlobal(Offset(box.size.width, 0)) & Size.zero,
      actions: [
        for (final w in app.workspaces.visible)
          MenuAction(w.id, workspaceName(w), (workspaceIcons[w.icon] ?? workspaceIcons.values.first).$1,
              checked: w == app.workspaces.current),
        const MenuAction('settings', 'Workspace settings', Icons.settings_outlined, separatorBefore: true),
        const MenuAction('new', 'New workspace', Icons.add_rounded),
      ],
    );
    if (picked == null || !context.mounted) return;
    switch (picked) {
      case 'settings':
        await showWorkspaceDialog(context, app.workspaces.current);
      case 'new':
        await showWorkspaceDialog(context, null);
      default:
        await app.switchWorkspace(picked);
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    if (app.workspaces.all.isEmpty) return const SizedBox.shrink();
    final w = app.workspaces.current;
    return Tooltip(
      message: workspaceName(w),
      child: InkWell(
        key: const Key('workspace-rail'),
        borderRadius: BorderRadius.circular(7),
        onTap: () => _open(context, app),
        child: WorkspaceTile(icon: w.icon, color: w.color, size: 24),
      ),
    );
  }
}

/// A workspace's settings, or a new workspace when [workspace] is null.
Future<void> showWorkspaceDialog(BuildContext context, Workspace? workspace) =>
    showDialog<void>(context: context, builder: (_) => WorkspaceDialog(workspace: workspace));

class WorkspaceDialog extends StatefulWidget {
  const WorkspaceDialog({super.key, required this.workspace});

  final Workspace? workspace;

  @override
  State<WorkspaceDialog> createState() => _WorkspaceDialogState();
}

class _WorkspaceDialogState extends State<WorkspaceDialog> {
  late final AppState _app = context.read<AppState>();
  late final Workspace? _w = widget.workspace;
  late final _name = TextEditingController(text: _w == null ? '' : workspaceName(_w));
  late String _icon = _w?.icon ?? 'work';
  late String _color = _w?.color ?? 'purple';
  late final bool _signedIn = _app.sync?.signedIn ?? false;
  late final bool _wasSynced = _w?.attached ?? false;
  late bool _synced = _w == null ? _signedIn : _wasSynced;
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final name = _name.text.trim();
    if (name.isEmpty) return setState(() => _error = tr('Enter a name.'));
    if (_app.workspaces.visible.any((w) => w != _w && workspaceName(w).toLowerCase() == name.toLowerCase())) {
      return setState(() => _error = tr('A workspace with this name already exists.'));
    }
    final w = _w;
    if (w != null && _wasSynced && !_synced) {
      final ok = await showConfirmDialog(
        context,
        title: tr('Keep it only on this computer?'),
        message: tr('{name} is deleted from the server and stops syncing. Your other computers keep their own copy.',
            {'name': name}),
        confirmLabel: 'Stop syncing',
        icon: Icons.computer_outlined,
      );
      if (!ok || !mounted) return;
    }
    setState(() => _busy = true);
    try {
      if (w == null) {
        await _app.createWorkspace(name: name, icon: _icon, color: _color, synced: _synced);
      } else {
        await _app.editWorkspace(
          w.id,
          // The first one's name follows the language until it is changed.
          name: w.name.isEmpty && name == workspaceName(w) ? '' : name,
          icon: _icon,
          color: _color,
          synced: _synced == _wasSynced ? null : _synced,
        );
      }
      if (mounted) Navigator.pop(context);
    } on StateError {
      if (mounted) {
        setState(() => _error = tr('This workspace could not be brought to this computer, so nothing changed. '
            'Check your connection and try again.'));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete() async {
    final w = _w!;
    final ok = await showConfirmDialog(
      context,
      title: tr('Delete this workspace?'),
      message: _wasSynced
          ? tr('{name} and everything in it are deleted on all your computers. A backup is taken first.',
              {'name': workspaceName(w)})
          : tr('{name} and everything in it are deleted. A backup is taken first.', {'name': workspaceName(w)}),
      confirmLabel: 'Delete workspace',
      destructive: true,
    );
    if (!ok || !mounted) return;
    setState(() => _busy = true);
    try {
      await _app.deleteWorkspace(w.id);
      if (mounted) Navigator.pop(context);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _pick({
    required Key key,
    required String label,
    required bool selected,
    required VoidCallback onTap,
    required Widget child,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      selected: selected,
      label: tr(label),
      child: Tooltip(
        message: tr(label),
        child: InkWell(
          key: key,
          borderRadius: BorderRadius.circular(8),
          onTap: onTap,
          child: Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: selected ? scheme.primary : AppPalette.of(context).border,
                width: selected ? 2 : 1,
              ),
            ),
            child: Center(child: child),
          ),
        ),
      ),
    );
  }

  Widget _mode({
    required Key key,
    required bool synced,
    required IconData icon,
    required String title,
    required String subtitle,
    bool enabled = true,
  }) {
    final palette = AppPalette.of(context);
    final accent = Theme.of(context).colorScheme.primary;
    final selected = _synced == synced;
    return Semantics(
      selected: selected,
      child: Material(
        color: selected ? accent.withValues(alpha: 0.10) : Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: BorderSide(color: selected ? accent : palette.border, width: selected ? 1.5 : 1),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: key,
          onTap: enabled ? () => setState(() => _synced = synced) : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(children: [
              Icon(icon, size: 19, color: selected ? accent : palette.textDim),
              const SizedBox(width: 12),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(title,
                      style: TextStyle(
                          fontSize: 13, fontWeight: FontWeight.w600, color: enabled ? palette.text : palette.textDim)),
                  Text(subtitle, style: TextStyle(fontSize: 12, color: palette.textDim)),
                ]),
              ),
            ]),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final w = _w;
    final canSync = _signedIn || _wasSynced;
    return AppDialog(
      title: w == null ? tr('New workspace') : tr('Workspace settings'),
      icon: Icons.workspaces_outline,
      width: 440,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Padding(
              padding: const EdgeInsets.only(top: 20),
              child: WorkspaceTile(icon: _icon, color: _color, size: 36),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: LabeledField(
                label: 'Name',
                child: TextField(
                  key: const Key('workspace-name'),
                  controller: _name,
                  autofocus: w == null,
                  maxLength: 40,
                  decoration: InputDecoration(isDense: true, counterText: '', errorText: _error, errorMaxLines: 4),
                  onChanged: (_) {
                    if (_error != null) setState(() => _error = null);
                  },
                  onSubmitted: (_) => _save(),
                ),
              ),
            ),
          ]),
          const SizedBox(height: 4),
          LabeledField(
            label: 'Icon and color',
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Wrap(spacing: 7, runSpacing: 7, children: [
                for (final MapEntry(key: id, value: (icon, label)) in workspaceIcons.entries)
                  _pick(
                    key: Key('workspace-icon-$id'),
                    label: label,
                    selected: _icon == id,
                    onTap: () => setState(() => _icon = id),
                    child: Icon(icon, size: 18),
                  ),
              ]),
              const SizedBox(height: 8),
              Wrap(spacing: 7, runSpacing: 7, children: [
                for (final MapEntry(key: id, value: (color, label)) in workspaceColors.entries)
                  _pick(
                    key: Key('workspace-color-$id'),
                    label: label,
                    selected: _color == id,
                    onTap: () => setState(() => _color = id),
                    child: Container(
                      width: 18,
                      height: 18,
                      decoration: BoxDecoration(color: color, shape: BoxShape.circle),
                    ),
                  ),
              ]),
            ]),
          ),
          const SizedBox(height: 4),
          LabeledField(
            label: 'Where it is kept',
            child: Column(children: [
              _mode(
                key: const Key('workspace-synced'),
                synced: true,
                icon: Icons.cloud_outlined,
                title: tr('Synced with my account'),
                subtitle: canSync
                    ? tr('It is on every computer you sign in on.')
                    : tr('Sign in to your account first to sync it.'),
                enabled: canSync,
              ),
              const SizedBox(height: 8),
              _mode(
                key: const Key('workspace-local'),
                synced: false,
                icon: Icons.computer_outlined,
                title: tr('Only on this computer'),
                subtitle: tr('Nothing is sent to the server.'),
              ),
            ]),
          ),
          if (w != null && _app.workspaces.visible.length > 1)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                key: const Key('workspace-delete'),
                style: TextButton.styleFrom(foregroundColor: Theme.of(context).colorScheme.error),
                onPressed: _busy ? null : _delete,
                icon: const Icon(Icons.delete_outline, size: 16),
                label: Text(tr('Delete workspace')),
              ),
            ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('Cancel'))),
        ElevatedButton(
          key: const Key('workspace-save'),
          onPressed: _busy ? null : _save,
          child: Text(w == null ? tr('Create') : tr('Save')),
        ),
      ],
    );
  }
}
