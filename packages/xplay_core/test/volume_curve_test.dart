import 'package:test/test.dart';
import 'package:xplay_core/xplay_core.dart';

void main() {
  group('VolumeCurve', () {
    const curve = VolumeCurve.standard;

    test('endpoints are exact', () {
      expect(curve.amplitudeFor(0), 0);
      expect(curve.amplitudeFor(1), 1);
    });

    test('clamps out-of-range input', () {
      expect(curve.amplitudeFor(-0.5), 0);
      expect(curve.amplitudeFor(2), 1);
    });

    test('midpoint sits at half the dynamic range', () {
      // -30 dB with the default 60 dB range.
      expect(curve.decibelsFor(0.5), closeTo(-30, 0.001));
      expect(curve.amplitudeFor(0.5), closeTo(0.0316, 0.0005));
    });

    test('is strongly logarithmic, not linear', () {
      // A linear curve would put 0.25 at amplitude 0.25. The whole point is
      // that it lands far lower.
      expect(curve.amplitudeFor(0.25), lessThan(0.01));
    });

    test('sliderFor inverts amplitudeFor', () {
      for (final slider in [0.05, 0.2, 0.37, 0.5, 0.75, 0.99]) {
        expect(
          curve.sliderFor(curve.amplitudeFor(slider)),
          closeTo(slider, 1e-9),
          reason: 'round trip failed at $slider',
        );
      }
    });

    test('is monotonically increasing', () {
      var previous = -1.0;
      for (var i = 0; i <= 100; i++) {
        final amplitude = curve.amplitudeFor(i / 100);
        expect(amplitude, greaterThan(previous));
        previous = amplitude;
      }
    });

    test('a steeper range gives finer control at the bottom', () {
      expect(
        VolumeCurve.fine.amplitudeFor(0.5),
        lessThan(VolumeCurve.gentle.amplitudeFor(0.5)),
      );
    });

    test('formats decibels for display', () {
      expect(curve.formatDecibels(0), 'Muted');
      expect(curve.formatDecibels(1), '0 dB');
      expect(curve.formatDecibels(0.5), '-30 dB');
    });

    test('backend volume is a 0-100 amplitude percentage', () {
      expect(curve.backendVolumeFor(1), 100);
      expect(curve.backendVolumeFor(0), 0);
    });
  });
}
