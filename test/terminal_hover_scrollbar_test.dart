import 'package:commands/widgets/edge_hover_scrollbar.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';

void main() {
  testWidgets('terminal thumb appears at the right edge and can scroll', (
    tester,
  ) async {
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    final terminal = Terminal();
    for (var i = 0; i < 120; i++) {
      terminal.write('line $i\r\n');
    }

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 320,
              height: 240,
              child: EdgeHoverScrollbar(
                controller: scroll,
                color: Colors.white,
                showScrollJumps: true,
                child: TerminalView(terminal, scrollController: scroll),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(scroll.hasClients, isTrue);
    expect(scroll.position.maxScrollExtent, greaterThan(0));

    final scrollbar = find.byType(RawScrollbar);
    final rect = tester.getRect(find.byType(EdgeHoverScrollbar));
    Color thumbColor() => tester.widget<RawScrollbar>(scrollbar).thumbColor!;
    expect(thumbColor(), Colors.transparent);

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset(rect.center.dx, rect.center.dy));
    await tester.pump();
    expect(thumbColor(), Colors.transparent);

    await mouse.moveTo(Offset(rect.right - 10, rect.center.dy));
    await tester.pump();
    expect(thumbColor().a, greaterThan(0));
    expect(tester.widget<RawScrollbar>(scrollbar).thickness, 4);

    scroll.jumpTo(scroll.position.minScrollExtent);
    await tester.pump();
    await mouse.moveTo(Offset(rect.right - 5, rect.top + 12));
    await tester.pump();
    await mouse.down(Offset(rect.right - 5, rect.top + 12));
    await tester.pump();
    await mouse.moveBy(const Offset(0, 100));
    await tester.pump();
    await mouse.up();
    await tester.pump();
    expect(scroll.offset, greaterThan(0));

    await mouse.moveTo(rect.center);
    await tester.pump();
    expect(thumbColor(), Colors.transparent);
    await mouse.removePointer();
  });

  testWidgets(
    'hover reveals jumps for scrollback without stealing terminal focus',
    (tester) async {
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      final focus = FocusNode();
      addTearDown(focus.dispose);
      final input = <String>[];
      final terminal = Terminal(onOutput: input.add);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EdgeHoverScrollbar(
              controller: scroll,
              color: Colors.white,
              showScrollJumps: true,
              child: TerminalView(
                terminal,
                scrollController: scroll,
                focusNode: focus,
                autofocus: true,
                hardwareKeyboardOnly: true,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(focus.hasFocus, isTrue);

      final rect = tester.getRect(find.byType(EdgeHoverScrollbar));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: rect.centerRight - const Offset(5, 0));
      await tester.pump();
      final top = find.byTooltip('Scroll to top');
      final bottom = find.byTooltip('Scroll to bottom');
      expect(top, findsNothing);
      expect(bottom, findsNothing);

      for (var i = 0; i < 120; i++) {
        terminal.write('line $i\r\n');
      }
      await tester.pumpAndSettle();
      expect(top, findsOneWidget);
      expect(bottom, findsOneWidget);
      expect(scroll.offset, scroll.position.maxScrollExtent);

      Future<void> click(Finder button) async {
        final center = tester.getCenter(button);
        await mouse.moveTo(center);
        await tester.pump();
        await mouse.down(center);
        await tester.pump();
        await mouse.up();
        await tester.pumpAndSettle();
      }

      await click(top);
      expect(scroll.offset, scroll.position.minScrollExtent);
      terminal.write('a new line\r\n');
      await tester.pumpAndSettle();
      expect(scroll.offset, scroll.position.minScrollExtent);

      await click(bottom);
      expect(scroll.offset, scroll.position.maxScrollExtent);
      terminal.write('the latest line\r\n');
      await tester.pumpAndSettle();
      expect(scroll.offset, scroll.position.maxScrollExtent);
      expect(focus.hasFocus, isTrue);
      expect(input, isEmpty);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(input, isNotEmpty);

      await mouse.moveTo(rect.center);
      await tester.pumpAndSettle();
      expect(top, findsNothing);
      expect(bottom, findsNothing);
      await mouse.removePointer();
    },
  );

  testWidgets('on a desktop platform, only our thumb shows -- not a second, plain one', (
    tester,
  ) async {
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    final terminal = Terminal();
    for (var i = 0; i < 120; i++) {
      terminal.write('line $i\r\n');
    }

    await tester.pumpWidget(
      MaterialApp(
        // MaterialScrollBehavior wraps every Scrollable in its own Scrollbar
        // on desktop platforms; without suppressing it, the terminal pane
        // showed both that one and EdgeHoverScrollbar's RawScrollbar
        // stacked on the same controller.
        theme: ThemeData(platform: TargetPlatform.windows),
        home: Scaffold(
          body: SizedBox(
            width: 320,
            height: 240,
            child: EdgeHoverScrollbar(
              controller: scroll,
              color: Colors.white,
              child: TerminalView(terminal, scrollController: scroll),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(RawScrollbar), findsOneWidget);
    expect(find.byType(Scrollbar), findsNothing, reason: 'the framework\'s own auto scrollbar must be off here');
  });
}
