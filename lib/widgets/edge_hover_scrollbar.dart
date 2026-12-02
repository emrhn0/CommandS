import 'package:flutter/material.dart';

/// A thin scroll thumb that appears only near the view's right edge.
class EdgeHoverScrollbar extends StatefulWidget {
  const EdgeHoverScrollbar({
    super.key,
    required this.controller,
    required this.color,
    required this.child,
  });

  final ScrollController controller;
  final Color color;
  final Widget child;

  @override
  State<EdgeHoverScrollbar> createState() => _EdgeHoverScrollbarState();
}

class _EdgeHoverScrollbarState extends State<EdgeHoverScrollbar> {
  static const double _edgeWidth = 24;
  bool _nearEdge = false;

  void _setNearEdge(bool value) {
    if (_nearEdge == value) return;
    setState(() => _nearEdge = value);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        void checkEdge(PointerEvent event) {
          _setNearEdge(
            event.localPosition.dx >= constraints.maxWidth - _edgeWidth,
          );
        }

        return MouseRegion(
          onEnter: checkEdge,
          onHover: checkEdge,
          onExit: (_) => _setNearEdge(false),
          child: RawScrollbar(
            controller: widget.controller,
            thumbVisibility: true,
            interactive: _nearEdge,
            thumbColor: _nearEdge
                ? widget.color.withValues(alpha: 0.58)
                : Colors.transparent,
            thickness: 4,
            radius: const Radius.circular(2),
            minThumbLength: 24,
            mainAxisMargin: 4,
            crossAxisMargin: 3,
            // Desktop platforms draw a second, plain scrollbar over any
            // Scrollable on their own (MaterialScrollBehavior); it shared
            // the same controller and would draw a second thumb over this one.
            child: ScrollConfiguration(
              behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
              child: widget.child,
            ),
          ),
        );
      },
    );
  }
}
