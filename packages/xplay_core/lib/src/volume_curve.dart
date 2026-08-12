import 'dart:math' as math;

import 'package:meta/meta.dart';

/// Maps the volume slider to actual output amplitude.
///
/// A linear slider feels wrong because hearing is roughly logarithmic: the
/// bottom half of a linear slider does almost nothing audible, then everything
/// happens in the last 20%. This maps the slider onto a decibel scale so that
/// equal slider movements produce equal *perceived* loudness changes across the
/// whole travel.
///
/// With the default 60 dB range, the midpoint of the slider sits at -30 dB,
/// which is roughly a third of the perceived loudness of full scale — a strong,
/// deliberate curve rather than a token one.
@immutable
class VolumeCurve {
  const VolumeCurve({this.dynamicRangeDb = 60.0})
      : assert(dynamicRangeDb > 0, 'dynamic range must be positive');

  /// How many decibels the full slider travel covers.
  ///
  /// Larger values make the curve steeper: 40 dB is gentle, 60 dB is the
  /// default, 80 dB gives very fine control at low volumes.
  final double dynamicRangeDb;

  /// Gentler curve, closer to a hardware potentiometer.
  static const VolumeCurve gentle = VolumeCurve(dynamicRangeDb: 40);

  /// The default: strong logarithmic response.
  static const VolumeCurve standard = VolumeCurve();

  /// Very steep, for listening at low levels late at night.
  static const VolumeCurve fine = VolumeCurve(dynamicRangeDb: 80);

  /// Converts a slider position in `0.0..1.0` to a linear amplitude multiplier
  /// in `0.0..1.0`.
  ///
  /// A slider of exactly 0 gives true silence, not merely -60 dB.
  double amplitudeFor(double slider) {
    final clamped = slider.clamp(0.0, 1.0);
    if (clamped <= 0) return 0;
    if (clamped >= 1) return 1;
    return math.pow(10, (clamped - 1) * dynamicRangeDb / 20).toDouble();
  }

  /// Inverse of [amplitudeFor]: recovers the slider position that produced a
  /// given amplitude. Used when restoring saved volume.
  double sliderFor(double amplitude) {
    final clamped = amplitude.clamp(0.0, 1.0);
    if (clamped <= 0) return 0;
    if (clamped >= 1) return 1;
    return (20 * (math.log(clamped) / math.ln10) / dynamicRangeDb + 1)
        .clamp(0.0, 1.0);
  }

  /// Attenuation in decibels at [slider], where 0 dB is full scale.
  ///
  /// Returns [double.negativeInfinity] at true silence.
  double decibelsFor(double slider) {
    final clamped = slider.clamp(0.0, 1.0);
    if (clamped <= 0) return double.negativeInfinity;
    return (clamped - 1) * dynamicRangeDb;
  }

  /// What to print next to the slider, e.g. `-18 dB`.
  String formatDecibels(double slider) {
    final db = decibelsFor(slider);
    if (db == double.negativeInfinity) return 'Muted';
    if (db >= -0.05) return '0 dB';
    return '${db.toStringAsFixed(db > -10 ? 1 : 0)} dB';
  }

  /// Percentage to print for users who prefer a plain number.
  int percentFor(double slider) => (slider.clamp(0.0, 1.0) * 100).round();

  /// Amplitude scaled to the 0-100 range that most audio backends expect.
  ///
  /// Not every backend takes a plain amplitude percentage — libmpv, for one,
  /// cubes it — so a backend with its own curve has to undo that itself rather
  /// than use this.
  double backendVolumeFor(double slider) => amplitudeFor(slider) * 100;
}
