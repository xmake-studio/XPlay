import 'dart:math' as math;
import 'dart:typed_data';

import 'package:xplay_core/xplay_core.dart';

/// Synthesises the impulse response the reverb convolves with.
///
/// ## Why an impulse response at all
///
/// The obvious way to get a reverb out of a filter chain is a bank of echoes —
/// ffmpeg's `aecho`, chained a few times. It is one short string and no files.
/// It also sounds like echoes, because that is what it is: a handful of
/// discrete taps, sparse enough to count, and no amount of tuning turns a
/// dozen taps into the tens of thousands a room has.
///
/// A convolution against a real impulse response is the other approach, and it
/// is the one that sounds like a room, because an impulse response *is* what a
/// room does to a sound. Recorded ones would mean shipping audio files and
/// giving up every knob below. Synthesising one gives both: a tail with the
/// density of a room, and parameters that mean what they say.
///
/// ## What the synthesis does
///
/// A reverb tail is, to a very good approximation, noise with an envelope, and
/// the ear reads three things out of it:
///
///  * **How long it takes to die** — the envelope. [ReverbSettings.decaySeconds]
///    is the RT60, so the envelope is `exp(-ln(1000) * t / rt60)`, which is
///    exactly -60 dB at `t = rt60`.
///  * **How big the room is** — the early reflections, the first few discrete
///    bounces off nearby surfaces. Their spacing is the size cue, and it is a
///    far stronger one than the tail length: a long tail in a small room is a
///    tiled bathroom, not a cathedral. [ReverbSettings.size] sets their delays,
///    and the tail is faded in behind them over the same span, because a real
///    room takes time to build up a diffuse field.
///  * **What it is made of** — the treble decaying faster than the bass, which
///    every real space does and no undamped synthetic tail does. A one-pole
///    low-pass whose cutoff falls as the tail ages gives exactly that, at one
///    multiply-add per sample, and it is what stops the result sounding like a
///    spring.
///
/// [ReverbSettings.width] then decorrelates the two channels, which is what
/// makes a tail feel wide rather than pasted in the middle.
abstract final class ImpulseResponse {
  /// Sample rate of the generated file.
  ///
  /// The convolver resamples if the track disagrees, so this is a quality
  /// choice, not a compatibility one. 48 kHz costs nothing here and leaves the
  /// tail's top octave intact.
  static const int sampleRate = 48000;

  /// Hard ceiling on the generated length, in seconds.
  ///
  /// The convolution costs time proportional to this, and a tail past the RT60
  /// is below -60 dB and inaudible under music.
  static const double _tailMargin = 1.15;

  /// Number of discrete early reflections placed before the diffuse tail.
  static const int _earlyCount = 7;

  /// Builds the file the convolver reads, for [settings].
  ///
  /// Deterministic: the same settings always produce the same bytes, which is
  /// what lets the engine skip rewriting the file when nothing that matters
  /// changed.
  static GeneratedImpulse build(ReverbSettings settings) {
    final channels = samplesFor(settings);
    var peak = 0.0;
    for (final channel in channels) {
      for (final sample in channel) {
        peak = math.max(peak, sample.abs());
      }
    }
    return GeneratedImpulse(
      wav: _wav(channels, peak),
      gain: peak > 0 ? peak : 1.0,
      duration: Duration(
        microseconds: (channels[0].length / sampleRate * 1e6).round(),
      ),
    );
  }

  /// The raw stereo impulse, `[left, right]`, normalised to unit energy.
  ///
  /// Unit energy rather than unit peak: it means the wet signal comes out at
  /// roughly the loudness of the dry one whatever the decay is set to, so the
  /// mix slider keeps meaning the same thing when the room changes size.
  static List<Float64List> samplesFor(ReverbSettings settings) {
    final preDelay = (settings.preDelayMs / 1000 * sampleRate).round();
    final rt60 = settings.decaySeconds.clamp(
      ReverbSettings.minDecaySeconds,
      ReverbSettings.maxDecaySeconds,
    );
    final length = preDelay + (rt60 * _tailMargin * sampleRate).round() + 1;

    // Fixed seeds: two uncorrelated noise beds, plus one the channels share.
    // Reusing a single seed for both channels would put the whole tail in the
    // middle of the image.
    final shared = math.Random(0x5EED);
    final left = math.Random(0xA10E);
    final right = math.Random(0xB0B0);

    final out = [Float64List(length), Float64List(length)];

    // Decay per sample: -60 dB across rt60 samples.
    final decay = math.exp(-math.log(1000) / (rt60 * sampleRate));

    // How long the diffuse field takes to reach full strength. A big room
    // builds up slowly; a small one is dense almost immediately.
    final buildUp = (0.004 + 0.055 * settings.size) * sampleRate;

    // Damping as a one-pole coefficient that tightens as the tail ages, from
    // "open" at the start to "muffled" at the end. At damping 0 the filter is
    // left wide open and the tail keeps its treble.
    final dampStart = _onePole(18000 - 6000 * settings.damping);
    final dampEnd = _onePole(16000 - 14200 * settings.damping);
    final memory = [0.0, 0.0];

    var envelope = 1.0;
    for (var i = preDelay; i < length; i++) {
      final age = (i - preDelay) / (length - preDelay);
      final cutoff = dampStart + (dampEnd - dampStart) * age;
      // Squared, so the first few milliseconds ramp gently rather than
      // switching on: a linear onset is audible as a click on percussion.
      final onset = math.min(1.0, (i - preDelay) / buildUp);
      final gain = envelope * onset * onset;

      // Drawn once and used by both channels: that is what "shared" means, and
      // drawing it twice would leave width 0 as decorrelated as width 1.
      final common = _bipolar(shared);

      for (var channel = 0; channel < 2; channel++) {
        final independent = channel == 0 ? left : right;
        // width 0 leaves both channels on the shared bed (dead centre); width 1
        // gives each its own (fully decorrelated).
        final noise = (1 - settings.width) * common +
            settings.width * _bipolar(independent);
        memory[channel] += cutoff * (noise * gain - memory[channel]);
        out[channel][i] = memory[channel];
      }
      envelope *= decay;
    }

    _addEarlyReflections(out, settings, preDelay);
    _normalise(out);
    return out;
  }

  /// The first few bounces, before the tail has become diffuse.
  ///
  /// Delays grow with the room: sound covers about 343 m in a second, so a
  /// 10 m wall is a 29 ms round trip and a 40 m one is 117 ms. The spacing is
  /// deliberately irregular — evenly spaced reflections comb-filter, and a comb
  /// filter on a full mix is heard as a metallic ring rather than as a room.
  static void _addEarlyReflections(
    List<Float64List> out,
    ReverbSettings settings,
    int preDelay,
  ) {
    // Room half-span in metres, and the round trip in seconds.
    final span = 2 * (2.5 + 37 * settings.size) / 343;
    // Irrational spacings, so no two reflections land on a common multiple.
    const spacings = [0.19, 0.31, 0.44, 0.57, 0.68, 0.83, 1.0];
    final random = math.Random(0xE4C1);

    for (var tap = 0; tap < _earlyCount; tap++) {
      // Later reflections have travelled further and lost more energy.
      final level = 0.7 * math.pow(0.78, tap).toDouble();
      for (var channel = 0; channel < 2; channel++) {
        // Each ear hears a given wall at a slightly different time. That
        // difference is most of what makes a room feel wide.
        final skew = 1 + settings.width * (random.nextDouble() - 0.5) * 0.22;
        final at = preDelay + (span * spacings[tap] * skew * sampleRate).round();
        if (at >= out[channel].length) continue;
        out[channel][at] += level * (random.nextBool() ? 1 : -1);
      }
    }
  }

  /// Scales both channels so the pair carries unit energy.
  static void _normalise(List<Float64List> out) {
    var energy = 0.0;
    for (final channel in out) {
      for (final sample in channel) {
        energy += sample * sample;
      }
    }
    if (energy <= 0) return;
    // Halved because the energy above is the sum over two channels.
    final scale = 1 / math.sqrt(energy / 2);
    for (final channel in out) {
      for (var i = 0; i < channel.length; i++) {
        channel[i] *= scale;
      }
    }
  }

  /// Noise in -1..1.
  static double _bipolar(math.Random random) => random.nextDouble() * 2 - 1;

  /// One-pole low-pass coefficient for a cutoff in Hz.
  static double _onePole(double hz) {
    final clamped = hz.clamp(200.0, sampleRate / 2 - 1000);
    return (1 - math.exp(-2 * math.pi * clamped / sampleRate)).clamp(0.0, 1.0);
  }

  /// 16-bit PCM WAV, interleaved stereo.
  ///
  /// 16 bits carries 96 dB, and the tail is defined as being 60 dB down at its
  /// end, so the quantisation floor sits well below anything audible.
  static Uint8List _wav(List<Float64List> channels, double peak) {
    final frames = channels[0].length;
    const headerBytes = 44;
    final dataBytes = frames * 2 * 2;
    final bytes = Uint8List(headerBytes + dataBytes);
    final view = ByteData.view(bytes.buffer);

    void ascii(int offset, String value) {
      for (var i = 0; i < value.length; i++) {
        bytes[offset + i] = value.codeUnitAt(i);
      }
    }

    ascii(0, 'RIFF');
    view.setUint32(4, 36 + dataBytes, Endian.little);
    ascii(8, 'WAVE');
    ascii(12, 'fmt ');
    view.setUint32(16, 16, Endian.little); // PCM header size
    view.setUint16(20, 1, Endian.little); // PCM
    view.setUint16(22, 2, Endian.little); // stereo
    view.setUint32(24, sampleRate, Endian.little);
    view.setUint32(28, sampleRate * 2 * 2, Endian.little); // byte rate
    view.setUint16(32, 4, Endian.little); // block align
    view.setUint16(34, 16, Endian.little); // bits per sample
    ascii(36, 'data');
    view.setUint32(40, dataBytes, Endian.little);

    // Peak-normalise into the 16-bit range. The energy normalisation above is
    // what keeps the *loudness* consistent; this only stops the file clipping,
    // and afir is told about the resulting gain so the two cancel.
    final scale = peak > 0 ? 32767 / peak : 0.0;

    var offset = headerBytes;
    for (var frame = 0; frame < frames; frame++) {
      for (final channel in channels) {
        view.setInt16(offset, (channel[frame] * scale).round(), Endian.little);
        offset += 2;
      }
    }
    return bytes;
  }

}

/// One synthesised impulse response, ready to hand to the convolver.
class GeneratedImpulse {
  const GeneratedImpulse({
    required this.wav,
    required this.gain,
    required this.duration,
  });

  /// A complete 16-bit stereo WAV file.
  final Uint8List wav;

  /// The gain that undoes [wav]'s peak normalisation.
  ///
  /// The file is written as loud as 16 bits allow, for the resolution. This
  /// puts the level back where the energy normalisation left it, so a given
  /// mix setting sounds the same whatever shape the tail has.
  final double gain;

  /// How long the tail runs. Only used for logging and tests.
  final Duration duration;
}
