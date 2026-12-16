import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../l10n/strings.dart';
import '../models/models.dart';
import '../providers/app_state.dart';
import '../services/terminal_appearance.dart';
import '../services/terminal_colors.dart';
import '../theme/app_theme.dart';
import 'app_dialog.dart';
import 'app_select.dart';
import 'color_picker_dialog.dart';
import 'device_icon.dart';

class TerminalColorsPanel extends StatefulWidget {
  const TerminalColorsPanel({super.key});

  @override
  State<TerminalColorsPanel> createState() => _TerminalColorsPanelState();
}

class _TerminalColorsPanelState extends State<TerminalColorsPanel> {
  late DeviceKind _device = DeviceKind.values.firstWhere(
    (d) => context.read<AppState>().colorRulesFor(d).isNotEmpty,
    orElse: () => DeviceKind.paloalto,
  );

  Future<void> _edit(AppState app, List<TerminalColorRule> rules, [int? index]) async {
    final result = await showDialog<TerminalColorRule>(
      context: context,
      builder: (_) => _RuleEditor(device: _device, rule: index == null ? null : rules[index], app: app),
    );
    if (result == null || !mounted) return;
    if (index == null) {
      rules.add(result);
    } else {
      rules[index] = result;
    }
    await app.setColorRules(_device, rules);
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final palette = AppPalette.of(context);
    final rules = app.colorRulesFor(_device);
    final counts = {for (final d in DeviceKind.values) d: app.colorRulesFor(d).length};
    final hint = TextStyle(fontSize: 12, color: palette.textDim);

    void move(int from, int to) {
      rules.insert(to, rules.removeAt(from));
      app.setColorRules(_device, rules);
    }

    Widget row(int i) {
      final rule = rules[i];
      final details = Row(
        children: [
          Switch(value: rule.enabled, onChanged: (_) => app.setColorRules(_device, rules..[i] = rule.toggle())),
          const SizedBox(width: 10),
          _ChipColor(Color(rule.color)),
          const SizedBox(width: 10),
          Expanded(
            child: InkWell(
              onTap: () => _edit(app, rules, i),
              child: Text(
                rule.pattern,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: defaultTerminalFont,
                  color: rule.enabled ? palette.text : palette.textDim,
                ),
              ),
            ),
          ),
        ],
      );
      final actions = Wrap(
        children: [
          IconButton(
            tooltip: tr('Move up'),
            icon: const Icon(Icons.arrow_upward, size: 16),
            onPressed: i == 0 ? null : () => move(i, i - 1),
          ),
          IconButton(
            tooltip: tr('Move down'),
            icon: const Icon(Icons.arrow_downward, size: 16),
            onPressed: i == rules.length - 1 ? null : () => move(i, i + 1),
          ),
          IconButton(
            tooltip: tr('Edit'),
            icon: const Icon(Icons.edit_outlined, size: 16),
            onPressed: () => _edit(app, rules, i),
          ),
          IconButton(
            tooltip: tr('Delete'),
            icon: const Icon(Icons.delete_outline, size: 17),
            onPressed: () async {
              final delete = await showDialog<bool>(
                context: context,
                builder: (ctx) => AppDialog(
                  title: tr('Delete rule?'),
                  body: Text(rule.pattern),
                  actions: [
                    TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Cancel'))),
                    FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Delete'))),
                  ],
                ),
              );
              if (delete == true && mounted) app.setColorRules(_device, rules..removeAt(i));
            },
          ),
        ],
      );
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: LayoutBuilder(
          builder: (context, constraints) => constraints.maxWidth < 420
              ? Column(crossAxisAlignment: CrossAxisAlignment.end, children: [details, actions])
              : Row(
                  children: [
                    Expanded(child: details),
                    actions,
                  ],
                ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(tr('Device rules'), style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
        const SizedBox(height: 6),
        Text(
          tr('Color matching text on each terminal line. The first matching rule wins when colors overlap.'),
          style: hint,
        ),
        const SizedBox(height: 18),
        Wrap(
          spacing: 12,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            SizedBox(
              width: 260,
              child: AppSelect<DeviceKind>(
                items: [
                  for (final d in DeviceKind.values)
                    AppSelectItem(
                      d,
                      counts[d] == 0 ? d.label : '${d.label}  (${counts[d]})',
                      leading: DeviceIcon(d),
                    ),
                ],
                value: _device,
                onChanged: (value) => setState(() => _device = value),
              ),
            ),
            FilledButton.icon(
              icon: const Icon(Icons.add, size: 16),
              label: Text(tr('Add rule')),
              onPressed: () => _edit(app, rules),
            ),
          ],
        ),
        const SizedBox(height: 16),
        const Divider(),
        if (rules.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 22),
            child: Text(tr('No rules for this device yet.'), style: hint, textAlign: TextAlign.center),
          ),
        for (var i = 0; i < rules.length; i++) ...[row(i), const Divider()],
        const SizedBox(height: 14),
        Text(tr('Rules are saved on this computer. Sample text is never saved.'), style: hint),
      ],
    );
  }
}

class _ChipColor extends StatelessWidget {
  const _ChipColor(this.color);
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
    width: 16,
    height: 16,
    decoration: BoxDecoration(
      color: color,
      borderRadius: BorderRadius.circular(4),
      border: Border.all(color: Theme.of(context).dividerColor),
    ),
  );
}

class _RuleEditor extends StatefulWidget {
  const _RuleEditor({required this.device, required this.app, this.rule});
  final AppState app;
  final DeviceKind device;
  final TerminalColorRule? rule;

  @override
  State<_RuleEditor> createState() => _RuleEditorState();
}

class _RuleEditorState extends State<_RuleEditor> {
  static const _prompt = r'^[\w.-]+@[\w.-]+[>#]';
  late final _pattern = TextEditingController(text: widget.rule?.pattern ?? _prompt);
  final _sample = TextEditingController(text: 'operator@DEVICE-01# show interface');
  late bool _caseSensitive = widget.rule?.caseSensitive ?? true;
  late Color _color = Color(widget.rule?.color ?? 0xff48d6b2);
  Timer? _debounce;
  ColorMatcher? _matcher;

  TerminalColorRule get _rule => TerminalColorRule(
    widget.device,
    _pattern.text,
    _color.toARGB32(),
    caseSensitive: _caseSensitive,
    enabled: widget.rule?.enabled ?? true,
  );

  @override
  void initState() {
    super.initState();
    _preview();
  }

  void _preview() {
    _debounce?.cancel();
    _matcher?.dispose();
    _matcher = null;
    if (!_rule.valid) return;
    _debounce = Timer(const Duration(milliseconds: 180), () {
      _matcher = ColorMatcher([_rule], () => setState(() {}))..match({_sample.text});
    });
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _matcher?.dispose();
    _pattern.dispose();
    _sample.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final app = widget.app;
    final text = _sample.text;
    final matches = _matcher?.colors[text];
    final valid = _rule.valid && _matcher?.failed != true;
    final spans = <TextSpan>[];
    var start = 0;
    for (final m in matches ?? const <ColorRange>[]) {
      spans.add(TextSpan(text: text.substring(start, m.start)));
      spans.add(
        TextSpan(
          text: text.substring(m.start, m.end),
          style: TextStyle(color: _color),
        ),
      );
      start = m.end;
    }
    spans.add(TextSpan(text: text.substring(start)));
    final mono = TextStyle(fontFamily: app.terminalFontFamily ?? defaultTerminalFont);
    return AppDialog(
      width: 510,
      title: '${widget.rule == null ? tr('Add rule') : tr('Edit rule')} · ${widget.device.label}',
      icon: Icons.format_color_text,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          LabeledField(
            label: 'Regular expression',
            child: TextField(
              controller: _pattern,
              style: mono,
              autofocus: true,
              onChanged: (_) => setState(_preview),
              decoration: InputDecoration(
                errorText: _matcher?.failed == true
                    ? tr('Matching took too long.')
                    : !valid && _pattern.text.isNotEmpty
                    ? tr('Invalid regular expression')
                    : null,
              ),
            ),
          ),
          Row(
            children: [
              Expanded(child: Text(tr('Match case'))),
              Switch(
                value: _caseSensitive,
                onChanged: (value) => setState(() {
                  _caseSensitive = value;
                  _preview();
                }),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(child: Text(tr('Text color'))),
              OutlinedButton.icon(
                icon: _ChipColor(_color),
                label: Text(colorToHex(_color), style: mono),
                onPressed: () async {
                  final color = await showColorPicker(context, initial: _color, title: tr('Pick a color'));
                  if (mounted && color != null) setState(() => _color = color);
                },
              ),
            ],
          ),
          const SizedBox(height: 16),
          const Divider(),
          const SizedBox(height: 14),
          LabeledField(
            label: 'Sample text',
            child: TextField(controller: _sample, style: mono, onChanged: (_) => setState(_preview)),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(child: Text(tr('Preview'))),
              if (matches != null && matches.isEmpty)
                Text(tr('No matches'), style: TextStyle(color: AppPalette.of(context).textDim)),
            ],
          ),
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: app.terminalBackground,
              borderRadius: BorderRadius.circular(kControlRadius),
              border: Border.all(color: Theme.of(context).dividerColor),
            ),
            child: Text.rich(
              TextSpan(children: spans),
              style: mono.copyWith(color: app.terminalForeground, fontSize: app.terminalFontSize),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('Cancel'))),
        FilledButton(onPressed: valid ? () => Navigator.pop(context, _rule) : null, child: Text(tr('Save'))),
      ],
    );
  }
}
