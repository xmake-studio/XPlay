import 'package:flutter/material.dart';

/// A scrollbar wired to the scroll view it actually decorates.
///
/// A bare `Scrollbar` falls back to the [PrimaryScrollController], which on
/// Android is shared by every vertical list in the tree. XPlay keeps all four
/// screens alive in an `IndexedStack`, so several lists attach to that one
/// controller at once and the scrollbar asserts — "attached to more than one
/// ScrollPosition" — because it cannot tell which list it is meant to show.
/// Owning a controller per scroll view removes the ambiguity.
class XScrollbar extends StatefulWidget {
  const XScrollbar({required this.builder, super.key});

  /// Builds the scroll view, which must be given [ScrollController].
  final Widget Function(BuildContext context, ScrollController controller)
      builder;

  @override
  State<XScrollbar> createState() => _XScrollbarState();
}

class _XScrollbarState extends State<XScrollbar> {
  final ScrollController _controller = ScrollController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scrollbar(
        controller: _controller,
        child: widget.builder(context, _controller),
      );
}
