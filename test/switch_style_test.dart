import 'package:commands/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final theme in [AppTheme.dark(), AppTheme.light()]) {
    test('switches get no press or hover halo, only a focus ring (${theme.brightness.name})', () {
      final overlay = theme.switchTheme.overlayColor!;
      expect(overlay.resolve({WidgetState.pressed}), Colors.transparent);
      expect(overlay.resolve({WidgetState.hovered, WidgetState.selected}), Colors.transparent);
      expect(overlay.resolve({WidgetState.focused}), isNot(Colors.transparent));
    });

    test('a press tints the control instead of spreading a ripple (${theme.brightness.name})', () {
      expect(theme.splashFactory, NoSplash.splashFactory);
      expect(theme.highlightColor, isNot(Colors.transparent));
    });
  }
}
