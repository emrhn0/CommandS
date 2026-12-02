import 'package:commands/models/models.dart';
import 'package:commands/providers/app_state.dart';
import 'package:commands/widgets/connection_tree.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('tree and search share a thin hover thumb, wheel and thumb drag', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final app = AppState();
    await app.ready;
    addTearDown(app.dispose);
    app.connections.addAll([
      for (var i = 1; i <= 40; i++)
        SavedConnection(name: 'DEVICE-$i', host: '192.0.2.$i'),
    ]);
    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: app,
      child: MaterialApp(
        theme: ThemeData(platform: TargetPlatform.windows),
        home: const Scaffold(
          body: SizedBox(width: 320, height: 340, child: ConnectionTree()),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    final list = find.byWidgetPredicate((widget) => widget is ListView && widget.scrollDirection == Axis.vertical);
    final raw = find.byType(RawScrollbar);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: tester.getCenter(list));
    await tester.pump();

    for (final search in ['', 'DEVICE-']) {
      await tester.enterText(find.byType(TextField), search);
      await tester.pumpAndSettle();
      expect(raw, findsOneWidget, reason: 'only the custom scrollbar wraps the list');
      expect(find.descendant(of: raw, matching: find.byType(Scrollbar)), findsNothing);
      final bounds = tester.getRect(list);
      await mouse.moveTo(bounds.center);
      await tester.pump();
      RawScrollbar thumb() => tester.widget<RawScrollbar>(raw);
      final scroll = tester.widget<ListView>(list).controller!;
      expect(thumb().controller, same(scroll));
      expect(thumb().thumbColor, Colors.transparent);
      expect(thumb().thickness, 4);

      tester.binding.handlePointerEvent(PointerScrollEvent(
        position: bounds.center,
        scrollDelta: const Offset(0, 60),
      ));
      await tester.pumpAndSettle();
      expect(scroll.offset, greaterThan(0));
      expect(thumb().thumbColor, Colors.transparent);

      scroll.jumpTo(scroll.position.minScrollExtent);
      await tester.pump();
      final handle = Offset(bounds.right - 5, bounds.top + 16);
      await mouse.moveTo(handle);
      await tester.pumpAndSettle();
      expect(thumb().thumbColor!.a, greaterThan(0));
      await mouse.down(handle);
      await tester.pump();
      await mouse.moveBy(const Offset(0, 42));
      await tester.pump();
      await mouse.up();
      await tester.pumpAndSettle();
      expect(scroll.offset, greaterThan(0));
    }

    await tester.enterText(find.byType(TextField), 'NO-MATCH');
    await tester.pumpAndSettle();
    expect(raw, findsNothing);
    expect(find.text('No matches'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await mouse.removePointer();
    await tester.pumpWidget(const SizedBox());
  });
}
