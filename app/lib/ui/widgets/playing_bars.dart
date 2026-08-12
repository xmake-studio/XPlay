import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/theme.dart';

/// The little equaliser bars that mark whatever is playing.
///
/// The one piece of motion the app allows besides scrolling, and it earns the
/// exception: bars that move say "this is playing right now" at a glance, while
/// the same three bars held still are indistinguishable from an icon.
///
/// [animate] is what stops them: paused, the bars freeze at a fixed height
/// rather than vanishing, so the marker still points at the right row.
///
/// Driven by an explicit controller with [AnimationBehavior.preserve]. The app
/// sets `MediaQuery.disableAnimations` globally, which otherwise makes Flutter
/// run a controller twenty times too fast rather than not at all — a blur, not
/// a still.
/// Whether the bars are allowed to run at all.
///
/// The widget-test harness sets this to false. A permanently repeating
/// animation means `pumpAndSettle` waits for a frame budget that never empties
/// and times out, so leaving it on would turn every test that opens a sheet
/// while something is playing into a thirty-second failure. Tests that are
/// about the animation turn it back on for their own duration.
@visibleForTesting
bool playingBarsAnimate = true;

class PlayingBars extends StatefulWidget {
  const PlayingBars({
    required this.animate,
    this.size = 16,
    this.color,
    super.key,
  });

  final bool animate;
  final double size;
  final Color? color;

  @override
  State<PlayingBars> createState() => _PlayingBarsState();
}

class _PlayingBarsState extends State<PlayingBars>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
    animationBehavior: AnimationBehavior.preserve,
  );

  /// Phase offsets, so the three bars are never in step with each other.
  static const List<double> _phases = [0, 0.42, 0.75];

  /// Heights held while paused, as a fraction of the box.
  static const List<double> _resting = [0.45, 0.8, 0.3];

  bool get _running => widget.animate && playingBarsAnimate;

  @override
  void initState() {
    super.initState();
    if (_running) _controller.repeat();
  }

  @override
  void didUpdateWidget(PlayingBars oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.animate == oldWidget.animate) return;
    if (_running) {
      _controller.repeat();
    } else {
      _controller.stop();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colour = widget.color ?? context.colors.accent;

    return SizedBox(
      width: widget.size,
      height: widget.size,
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, _) => CustomPaint(
          painter: _BarsPainter(
            colour: colour,
            heights: [
              for (var i = 0; i < _phases.length; i++)
                _running
                    ? playingBarHeightAt(_controller.value + _phases[i])
                    : _resting[i],
            ],
          ),
        ),
      ),
    );
  }

}

/// A bar's height at a point in the cycle, as a fraction of the box.
///
/// A sine, floored so a bar never disappears completely — three bars where one
/// has vanished reads as a rendering fault rather than as movement.
@visibleForTesting
double playingBarHeightAt(double t) {
  final wave = (math.sin(t * 2 * math.pi) + 1) / 2;
  return 0.22 + wave * 0.78;
}

class _BarsPainter extends CustomPainter {
  const _BarsPainter({required this.colour, required this.heights});

  final Color colour;
  final List<double> heights;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = colour;
    // Three bars and two gaps of half a bar each: 3w + 2(w/2) = 4w.
    final barWidth = size.width / 4;
    final gap = barWidth / 2;

    for (var i = 0; i < heights.length; i++) {
      final height = size.height * heights[i];
      final left = i * (barWidth + gap);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(left, size.height - height, barWidth, height),
          const Radius.circular(1),
        ),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_BarsPainter oldDelegate) =>
      oldDelegate.colour != colour ||
      !_sameHeights(oldDelegate.heights, heights);

  static bool _sameHeights(List<double> a, List<double> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
