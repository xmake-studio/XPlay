import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/playback/impulse_response.dart';
import 'package:xplay_core/xplay_core.dart';

/// Level in dB of the window starting [at] seconds in, 20 ms long.
double _levelDb(List<Float64List> channels, double at) {
  final start = (at * ImpulseResponse.sampleRate).round();
  final end = math.min(
    channels[0].length,
    start + (0.02 * ImpulseResponse.sampleRate).round(),
  );
  if (start >= end) return double.negativeInfinity;

  var energy = 0.0;
  for (final channel in channels) {
    for (var i = start; i < end; i++) {
      energy += channel[i] * channel[i];
    }
  }
  final rms = math.sqrt(energy / ((end - start) * channels.length));
  return rms <= 0 ? double.negativeInfinity : 20 * math.log(rms) / math.ln10;
}

void main() {
  group('ImpulseResponse', () {
    const settings = ReverbSettings(
      enabled: true,
      decaySeconds: 2.0,
      size: 0.5,
      damping: 0.5,
      preDelayMs: 20,
    );

    test('is silent until the pre-delay is up', () {
      final channels = ImpulseResponse.samplesFor(settings);
      final preDelay =
          (settings.preDelayMs / 1000 * ImpulseResponse.sampleRate).round();

      // The word has to arrive before its reflection does.
      for (var i = 0; i < preDelay; i++) {
        expect(channels[0][i], 0.0, reason: 'sample $i');
        expect(channels[1][i], 0.0, reason: 'sample $i');
      }
      expect(channels[0][preDelay + 2000], isNot(0.0));
    });

    test('decays by 60 dB over the decay time', () {
      final channels = ImpulseResponse.samplesFor(settings);
      final start = _levelDb(channels, settings.preDelayMs / 1000 + 0.05);
      final end = _levelDb(channels, settings.decaySeconds);

      // That is what RT60 means, and it is the one number a person setting a
      // reverb is entitled to trust. The window is 20 ms of noise, so a couple
      // of dB of scatter is expected.
      expect(start - end, closeTo(60, 6));
    });

    test('a longer decay really does ring for longer', () {
      final short = ImpulseResponse.samplesFor(
        settings.copyWith(decaySeconds: 1),
      );
      final long = ImpulseResponse.samplesFor(
        settings.copyWith(decaySeconds: 5),
      );
      expect(_levelDb(long, 1.5), greaterThan(_levelDb(short, 1.5) + 20));
      expect(long[0].length, greaterThan(short[0].length));
    });

    test('damping costs the tail its treble, and only the tail', () {
      double brightness(ReverbSettings settings, double at) {
        final channel = ImpulseResponse.samplesFor(settings)[0];
        final start = (at * ImpulseResponse.sampleRate).round();
        final end = math.min(channel.length, start + 4096);
        // Energy in the difference between neighbouring samples is a crude
        // high-pass: it rises with treble content and ignores the level.
        var high = 0.0;
        var total = 0.0;
        for (var i = start + 1; i < end; i++) {
          final delta = channel[i] - channel[i - 1];
          high += delta * delta;
          total += channel[i] * channel[i];
        }
        return total <= 0 ? 0 : high / total;
      }

      final open = settings.copyWith(damping: 0);
      final dark = settings.copyWith(damping: 1);
      expect(
        brightness(dark, 1.2),
        lessThan(brightness(open, 1.2)),
        reason: 'a damped tail must lose its top end as it ages',
      );
    });

    test('width decorrelates the channels', () {
      double correlation(ReverbSettings settings) {
        final channels = ImpulseResponse.samplesFor(settings);
        var dot = 0.0;
        var left = 0.0;
        var right = 0.0;
        for (var i = 0; i < channels[0].length; i++) {
          dot += channels[0][i] * channels[1][i];
          left += channels[0][i] * channels[0][i];
          right += channels[1][i] * channels[1][i];
        }
        return dot / math.sqrt(left * right);
      }

      // Wide is what makes a tail feel like a space rather than a layer.
      expect(correlation(settings.copyWith(width: 1)).abs(), lessThan(0.2));
      expect(correlation(settings.copyWith(width: 0)).abs(), greaterThan(0.6));
    });

    test('size moves the early reflections without moving the decay', () {
      // The size cue is the spacing of the first bounces. A long tail in a
      // small room is a bathroom; a short one in a big room is a field.
      double firstReflection(double size) {
        final channel = ImpulseResponse.samplesFor(
          settings.copyWith(size: size, decaySeconds: 2),
        )[0];
        final preDelay =
            (settings.preDelayMs / 1000 * ImpulseResponse.sampleRate).round();
        var peak = 0.0;
        var at = 0;
        for (var i = preDelay; i < preDelay + 24000; i++) {
          if (channel[i].abs() > peak) {
            peak = channel[i].abs();
            at = i;
          }
        }
        return (at - preDelay) / ImpulseResponse.sampleRate;
      }

      expect(firstReflection(1.0), greaterThan(firstReflection(0.1) * 3));
    });

    test('loudness holds still when the room changes', () {
      // Otherwise the mix slider means something different for every preset.
      double energy(ReverbSettings settings) {
        var total = 0.0;
        for (final channel in ImpulseResponse.samplesFor(settings)) {
          for (final sample in channel) {
            total += sample * sample;
          }
        }
        return total;
      }

      final small = energy(settings.copyWith(decaySeconds: 0.5, size: 0.1));
      final large = energy(settings.copyWith(decaySeconds: 6, size: 1));
      expect(large / small, closeTo(1, 0.02));
    });

    test('the same settings always produce the same file', () {
      // The engine skips rewriting the file when nothing that matters changed,
      // which is only safe because generation is deterministic.
      expect(
        ImpulseResponse.build(settings).wav,
        ImpulseResponse.build(settings).wav,
      );
    });

    test('writes a WAV the backend can actually open', () {
      final generated = ImpulseResponse.build(settings);
      final wav = generated.wav;
      final header = ByteData.view(wav.buffer);

      expect(String.fromCharCodes(wav.sublist(0, 4)), 'RIFF');
      expect(String.fromCharCodes(wav.sublist(8, 12)), 'WAVE');
      expect(header.getUint16(20, Endian.little), 1, reason: 'PCM');
      expect(header.getUint16(22, Endian.little), 2, reason: 'stereo');
      expect(
        header.getUint32(24, Endian.little),
        ImpulseResponse.sampleRate,
      );
      expect(header.getUint16(34, Endian.little), 16, reason: 'bit depth');
      // The declared data size has to match the bytes that follow it, or every
      // reader disagrees about where the file ends.
      expect(header.getUint32(40, Endian.little), wav.length - 44);
      expect(header.getUint32(4, Endian.little), wav.length - 8);
    });

    test('the stated gain undoes the file\'s normalisation', () {
      final generated = ImpulseResponse.build(settings);
      final samples = ImpulseResponse.samplesFor(settings);
      var peak = 0.0;
      for (final channel in samples) {
        for (final sample in channel) {
          peak = math.max(peak, sample.abs());
        }
      }
      expect(generated.gain, closeTo(peak, 1e-12));
    });

    test('never clips the 16-bit range it is written into', () {
      for (final preset in ReverbSettings.presets.values) {
        final wav = ImpulseResponse.build(preset).wav;
        final view = ByteData.view(wav.buffer);
        for (var offset = 44; offset < wav.length; offset += 2) {
          final sample = view.getInt16(offset, Endian.little);
          expect(sample, greaterThan(-32768));
          expect(sample, lessThanOrEqualTo(32767));
        }
      }
    });
  });
}
