import 'package:flutter/material.dart';

import '../l10n/strings.dart';
import '../theme/app_theme.dart';

/// A thin scroll thumb that appears only near the view's right edge.
class EdgeHoverScrollbar extends StatefulWidget {
  const EdgeHoverScrollbar({
    super.key,
    required this.controller,
    required this.color,
    required this.child,
    this.showScrollJumps = false,
  });

  final ScrollController controller;
  final Color color;
  final Widget child;

  /// Show buttons that jump to either end of the scrollable content.
  final bool showScrollJumps;

  @override
  State<EdgeHoverScrollbar> createState() => _EdgeHoverScrollbarState();
}

class _EdgeHoverScrollbarState extends State<EdgeHoverScrollbar> {
  static const double _edgeWidth = 24;
  static const double _jumpEdgeWidth = 44;
  static const double _jumpSize = 26;
  bool _nearEdge = false;
  bool _canScroll = false;

  void _setNearEdge(bool value) {
    if (_nearEdge == value) return;
    setState(() => _nearEdge = value);
  }

  bool _updateScrollRange(ScrollMetricsNotification notification) {
    final metrics = notification.metrics;
    final canScroll = metrics.maxScrollExtent > metrics.minScrollExtent;
    if (canScroll != _canScroll) setState(() => _canScroll = canScroll);
    return false;
  }

  void _jump({required bool toTop}) {
    if (!widget.controller.hasClients) return;
    final position = widget.controller.position;
    if (!position.hasContentDimensions) return;
    position.jumpTo(
      toTop ? position.minScrollExtent : position.maxScrollExtent,
    );
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final edgeWidth = widget.showScrollJumps ? _jumpEdgeWidth : _edgeWidth;
        void checkEdge(PointerEvent event) {
          _setNearEdge(
            event.localPosition.dx >= constraints.maxWidth - edgeWidth,
          );
        }

        final scrollbar = RawScrollbar(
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
          // Suppress the framework's second scrollbar on desktop.
          child: ScrollConfiguration(
            behavior: ScrollConfiguration.of(context)
                .copyWith(scrollbars: false),
            child: widget.child,
          ),
        );
        return MouseRegion(
          onEnter: checkEdge,
          onHover: checkEdge,
          onExit: (_) => _setNearEdge(false),
          child: widget.showScrollJumps
              ? Stack(
                  fit: StackFit.expand,
                  children: [
                    NotificationListener<ScrollMetricsNotification>(
                      onNotification: _updateScrollRange,
                      child: scrollbar,
                    ),
                    if (_nearEdge && _canScroll)
                      Positioned(
                        right: 12,
                        bottom: 8,
                        child: _jumpButtons(context),
                      ),
                  ],
                )
              : scrollbar,
        );
      },
    );
  }

  Widget _jumpButtons(BuildContext context) {
    final palette = AppPalette.of(context);
    return ExcludeFocus(
      // Clicking a scroll jump should leave the keyboard with the terminal.
      child: Material(
        color: palette.panel,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(kControlRadius),
          side: BorderSide(color: palette.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: IconButtonTheme(
          data: IconButtonThemeData(
            style: IconButton.styleFrom(
              foregroundColor: palette.textDim,
              fixedSize: const Size.square(_jumpSize),
              minimumSize: Size.zero,
              padding: EdgeInsets.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(
                icon: const Icon(Icons.vertical_align_top, size: 16),
                tooltip: tr('Scroll to top'),
                onPressed: () => _jump(toTop: true),
              ),
              IconButton(
                icon: const Icon(Icons.vertical_align_bottom, size: 16),
                tooltip: tr('Scroll to bottom'),
                onPressed: () => _jump(toTop: false),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
