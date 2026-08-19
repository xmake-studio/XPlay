import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/playback/dsp_filters.dart';
import 'package:xplay/playback/media_kit_engine.dart';
import 'package:xplay_core/xplay_core.dart';

EqualizerSettings _eq(Map<int, double> gains) => EqualizerSettings(
      enabled: true,
      bands: [
        for (final hz in EqualizerSettings.frequencies)
          EqBand(centerHz: hz, gainDb: gains[hz] ?? 0),
      ],
    );

void main() {
  group('DspFilters', () {
    test('bypasses everything at default settings', () {
      final chain = DspFilters.build(
        equalizer: EqualizerSettings.flat,
        tempo: TempoSettings.normal,
      );
      expect(chain.filters, isEmpty);
      expect(chain.speed, 1.0);
      expect(chain.pitchCorrection, isFalse);
    });

    test('emits one biquad per non-zero band, planar float first', () {
      final chain = DspFilters.build(
        equalizer: _eq({125: 6, 4000: -3}),
        tempo: TempoSettings.normal,
      );
      const graph = 'equalizer=f=125:t=q:w=0.900:g=6.00,'
          'equalizer=f=4000:t=q:w=1.100:g=-3.00';
      expect(
        chain.filters,
        'format=format=floatp,@dsp:lavfi=%${graph.length}%$graph',
      );
      expect(chain.speed, 1.0);
    });

    // The shipped libmpv has no `aresample`, so libavfilter cannot convert
    // formats for itself and the graph silently fails to configure without
    // this. Guarded by name because it is invisible until you listen.
    test('never hands lavfi a packed format', () {
      final chain = DspFilters.build(
        equalizer: _eq({1000: 4}),
        tempo: TempoSettings.normal,
      );
      expect(chain.filters, startsWith('format=format=floatp,@dsp:lavfi='));
    });

    // asetrate/atempo do not exist in this build: asking for them makes mpv
    // report "Audio filter initialized failed!" and drop the audio track.
    test('never asks for filters the backend does not have', () {
      final chain = DspFilters.build(
        equalizer: _eq({31: 8}),
        tempo: const TempoSettings(speed: 1.5, semitones: -5),
      );
      for (final absent in ['asetrate', 'atempo', 'aresample']) {
        expect(chain.filters, isNot(contains(absent)));
      }
    });

    test('pitch shift alone leaves tempo at one', () {
      const semitones = 4.0;
      final chain = DspFilters.build(
        equalizer: EqualizerSettings.flat,
        tempo: const TempoSettings(semitones: semitones),
      );
      final ratio = DspFilters.semitoneRatio(semitones);

      // Resampling is what shifts the pitch, so mpv must not spend the speed
      // property on its own stretcher.
      expect(chain.pitchCorrection, isFalse);
      expect(chain.speed, closeTo(ratio, 1e-9));
      expect(
        chain.filters,
        startsWith('scaletempo=scale=${(1 / ratio).toStringAsFixed(6)}'
            ':speed=none'),
      );
      // Net tempo is the product of the two, and must come back to 1.0.
      expect(chain.speed * (1 / ratio), closeTo(1.0, 1e-6));
    });

    // The whole point of the case split: a plain speed change is the common
    // one, and it is the only case that can reach scaletempo2, which is the
    // only stretcher here that does not chop audibly on music.
    test('a plain speed change is handed to mpv\'s own stretcher', () {
      for (final speed in [0.85, 0.5, 1.5, 2.0]) {
        final chain = DspFilters.build(
          equalizer: EqualizerSettings.flat,
          tempo: TempoSettings(speed: speed),
        );
        expect(chain.pitchCorrection, isTrue, reason: 'at ${speed}x');
        expect(chain.speed, closeTo(speed, 1e-9), reason: 'at ${speed}x');
        expect(
          chain.filters,
          isNot(contains('scaletempo')),
          reason: 'at ${speed}x mpv inserts scaletempo2 itself',
        );
      }
    });

    test('the equaliser survives the scaletempo2 path', () {
      final chain = DspFilters.build(
        equalizer: _eq({1000: 5}),
        tempo: const TempoSettings(speed: 0.85),
      );
      expect(chain.pitchCorrection, isTrue);
      expect(
        chain.filters,
        contains('equalizer=f=1000:t=q:w=1.100:g=5.00'),
      );
      expect(chain.filters, startsWith('format=format=floatp,@dsp:lavfi='));
    });

    test('the fallback stretcher is retuned away from its speech defaults', () {
      final chain = DspFilters.build(
        equalizer: EqualizerSettings.flat,
        tempo: const TempoSettings(speed: 0.85, semitones: 3),
      );
      // 60 ms grains at 20 % overlap are what the chopping was.
      expect(chain.filters, contains(':stride=24'));
      expect(chain.filters, contains(':overlap=0.6'));
      expect(chain.filters, contains(':search=28'));
    });

    test('speed without preserved pitch resamples instead of stretching', () {
      final chain = DspFilters.build(
        equalizer: EqualizerSettings.flat,
        tempo: const TempoSettings(speed: 0.8, preservePitch: false),
      );
      expect(chain.pitchCorrection, isFalse,
          reason: 'correction on would undo the tape effect');
      expect(chain.speed, closeTo(0.8, 1e-9));
      expect(chain.filters, isEmpty, reason: 'the tape effect needs no filter');
    });

    test('speed and pitch together still land on the requested tempo', () {
      const speed = 1.25;
      const semitones = -3.0;
      final chain = DspFilters.build(
        equalizer: EqualizerSettings.flat,
        tempo: const TempoSettings(speed: speed, semitones: semitones),
      );
      final ratio = DspFilters.semitoneRatio(semitones);
      final stretch = double.parse(
        RegExp(r'scaletempo=scale=([0-9.]+)').firstMatch(chain.filters)!.group(1)!,
      );

      // pitch is the resampling ratio; tempo is the product of both stages.
      expect(chain.speed, closeTo(ratio, 1e-9));
      expect(chain.speed * stretch, closeTo(speed, 1e-5));
    });

    test('the full backend stretches and shifts in one rubberband pass', () {
      final chain = DspFilters.build(
        equalizer: EqualizerSettings.flat,
        tempo: const TempoSettings(speed: 0.85, semitones: -2),
        backend: DspBackend.full,
      );
      final ratio = DspFilters.semitoneRatio(-2);

      // One stage, not a resampler plus a corrective stretch: mpv drives
      // rubberband with the playback speed, and rubberband carries the pitch.
      expect(chain.pitchCorrection, isTrue);
      expect(chain.speed, closeTo(0.85, 1e-9));
      expect(chain.filters, contains('rubberband=engine=finer'));
      expect(
        chain.filters,
        contains('pitch-scale=${ratio.toStringAsFixed(6)}'),
      );
      expect(chain.filters, isNot(contains('scaletempo')));
    });

    test('the full backend still resamples for the tape effect', () {
      final chain = DspFilters.build(
        equalizer: EqualizerSettings.flat,
        tempo: const TempoSettings(speed: 0.8, preservePitch: false),
        backend: DspBackend.full,
      );
      // Resampling is exact. Running rubberband here would add artefacts to
      // reproduce something a resampler already does perfectly.
      expect(chain.filters, isEmpty);
      expect(chain.speed, closeTo(0.8, 1e-9));
      expect(chain.pitchCorrection, isFalse);
    });

    test('rubberband keeps the stereo image together', () {
      final chain = DspFilters.build(
        equalizer: EqualizerSettings.flat,
        tempo: const TempoSettings(speed: 1.2),
        backend: DspBackend.full,
      );
      // mpv defaults to processing the channels apart, which smears a mix.
      expect(chain.filters, contains('channels=together'));
    });

    group('reverb', () {
      const impulse = ImpulseFile(path: r'C:\XPlay\ir.wav', gain: 0.5);
      const reverb = ReverbSettings(enabled: true, mix: 0.4);

      test('convolves against the generated impulse', () {
        final chain = DspFilters.build(
          equalizer: EqualizerSettings.flat,
          tempo: TempoSettings.normal,
          reverb: reverb,
          backend: DspBackend.full,
          impulse: impulse,
        );
        expect(chain.filters, contains('amovie='));
        expect(chain.filters, contains('afir=irnorm=-1'),
            reason: 'afir renormalising per room would undo the loudness work');
        // The weights are the mix: dry is 1 - mix, and wet is mix scaled by
        // the impulse's gain, which undoes its normalisation.
        expect(chain.filters, contains('weights=0.6000 0.200000'));
      });

      test('routes the music to afir\'s first pad, not the impulse', () {
        final chain = DspFilters.build(
          equalizer: EqualizerSettings.flat,
          tempo: TempoSettings.normal,
          reverb: reverb,
          backend: DspBackend.full,
          impulse: impulse,
        );
        // Getting these the wrong way round convolves the room with the song,
        // which is silence followed by a smear.
        expect(chain.filters, contains('[src][ir]afir='));
      });

      test('quotes the impulse path so the drive letter survives', () {
        final chain = DspFilters.build(
          equalizer: EqualizerSettings.flat,
          tempo: TempoSettings.normal,
          reverb: reverb,
          backend: DspBackend.full,
          impulse: impulse,
        );
        // An unescaped `C:` reads as the end of one filter option, and the
        // convolver then tries to open a file called `C`.
        // Twice, because libavfilter unescapes twice: once cutting the
        // filter's arguments out of the graph, once splitting them apart.
        expect(chain.filters, contains(r'amovie=C\\:/XPlay/ir.wav'));
      });

      test('is length-prefixed, so mpv does not chew on the brackets', () {
        final chain = DspFilters.build(
          equalizer: EqualizerSettings.flat,
          tempo: TempoSettings.normal,
          reverb: reverb,
          backend: DspBackend.full,
          impulse: impulse,
        );
        final match =
            RegExp(r'@dsp:lavfi=%(\d+)%(.*)$').firstMatch(chain.filters)!;
        expect(int.parse(match.group(1)!), match.group(2)!.length);
      });

      test('sits after the equaliser and after the stretcher', () {
        final chain = DspFilters.build(
          equalizer: _eq({1000: 4}),
          tempo: const TempoSettings(speed: 0.8),
          reverb: reverb,
          backend: DspBackend.full,
          impulse: impulse,
        );
        expect(
          chain.filters.indexOf('equalizer=f=1000'),
          lessThan(chain.filters.indexOf('afir=')),
        );
        // The stretcher goes last: mpv warns that a speed-changing filter
        // ahead of libavfilter "can cause desyncs".
        expect(
          chain.filters.indexOf('afir='),
          lessThan(chain.filters.indexOf('rubberband')),
        );
      });

      test('is left out entirely on the limited backend', () {
        final chain = DspFilters.build(
          equalizer: EqualizerSettings.flat,
          tempo: TempoSettings.normal,
          reverb: reverb,
          impulse: impulse,
        );
        expect(chain.filters, isEmpty);
      });

      test('is left out when no impulse has been written', () {
        final chain = DspFilters.build(
          equalizer: EqualizerSettings.flat,
          tempo: TempoSettings.normal,
          reverb: reverb,
          backend: DspBackend.full,
        );
        expect(chain.filters, isEmpty);
      });

      test('a switched-off reverb costs nothing', () {
        final chain = DspFilters.build(
          equalizer: EqualizerSettings.flat,
          tempo: TempoSettings.normal,
          reverb: reverb.copyWith(enabled: false),
          backend: DspBackend.full,
          impulse: impulse,
        );
        expect(chain.filters, isEmpty);
      });

      test('the dry signal goes around the convolver, not through it', () {
        final chain = DspFilters.build(
          equalizer: EqualizerSettings.flat,
          tempo: TempoSettings.normal,
          reverb: reverb,
          backend: DspBackend.full,
          impulse: impulse,
        );
        // afir's own `dry` option is a gain on the wet signal, not a bypass:
        // with `wet=0` it emits silence. Measured, not assumed.
        expect(chain.filters, contains('asplit=2[dry][src]'));
        expect(chain.filters, contains('[dry][wet]amix=inputs=2'));
        expect(chain.filters, contains('normalize=0'),
            reason: 'amix would otherwise rescale the weights to sum to one');
      });
    });

    test('semitoneRatio is exact at the octave', () {
      expect(DspFilters.semitoneRatio(0), 1.0);
      expect(DspFilters.semitoneRatio(12), closeTo(2.0, 1e-12));
      expect(DspFilters.semitoneRatio(-12), closeTo(0.5, 1e-12));
    });

    test('a switched-off equaliser costs nothing, whatever its gains', () {
      final chain = DspFilters.build(
        equalizer: EqualizerSettings(enabled: false, bands: _eq({62: 9}).bands),
        tempo: TempoSettings.normal,
      );
      expect(chain.filters, isEmpty);
      expect(chain.speed, 1.0);
    });

    test('an enabled but flat equaliser is still bypassed', () {
      final chain = DspFilters.build(
        equalizer: _eq(const {}),
        tempo: TempoSettings.normal,
      );
      expect(chain.filters, isEmpty);
    });

    test('bands sitting at zero are left out of the chain', () {
      final chain = DspFilters.build(
        equalizer: _eq({31: 5, 500: 0.02, 16000: -4}),
        tempo: TempoSettings.normal,
      );
      // 0.02 dB is inaudible, and a unity biquad still costs CPU and phase.
      expect(chain.filters, isNot(contains('f=500')));
      expect(chain.filters, contains('f=31'));
      expect(chain.filters, contains('f=16000'));
    });

    test('low bands are widened so the response has no gaps', () {
      final stages = DspFilters.equalizerStages(
        _eq({31: 3, 125: 3, 4000: 3}),
      );
      expect(stages[0], contains('w=0.700'));
      expect(stages[1], contains('w=0.900'));
      expect(stages[2], contains('w=1.100'));
    });

    test('equaliser, speed and pitch compose in the order mpv needs', () {
      final chain = DspFilters.build(
        equalizer: _eq({1000: 6}),
        tempo: const TempoSettings(speed: 1.2, semitones: 2),
      );
      // The graph runs before the stretcher: mpv refuses to reconcile the
      // timestamps of a speed-changing filter placed ahead of libavfilter.
      expect(chain.filters, startsWith('format=format=floatp,@dsp:lavfi='));
      expect(
        chain.filters.indexOf('format=format=floatp'),
        lessThan(chain.filters.indexOf('scaletempo=')),
      );
    });

    test('speed is clamped to what the backend will accept', () {
      final tooFast = DspFilters.build(
        equalizer: EqualizerSettings.flat,
        tempo: const TempoSettings(speed: 99, preservePitch: false),
      );
      expect(tooFast.speed, closeTo(TempoSettings.maxSpeed, 1e-9));

      final tooSlow = DspFilters.build(
        equalizer: EqualizerSettings.flat,
        tempo: const TempoSettings(speed: 0.001, preservePitch: false),
      );
      expect(tooSlow.speed, closeTo(TempoSettings.minSpeed, 1e-9));
    });

    test('a tiny speed change is not worth a stretch stage', () {
      final chain = DspFilters.build(
        equalizer: EqualizerSettings.flat,
        tempo: const TempoSettings(speed: 1.0001),
      );
      expect(chain.filters, isEmpty);
    });
  });

  group('MediaKitEngine.mpvVolumeFor', () {
    // mpv computes gain as (volume / 100) ^ 3, so the value handed to it has to
    // be the cube root of the amplitude we actually want.
    double mpvGain(double volume) => (volume / 100) * (volume / 100) * (volume / 100);

    test('round-trips through mpv\'s cubic curve', () {
      for (final amplitude in [0.001, 0.01, 0.1, 0.25, 0.5, 0.75, 1.0]) {
        expect(
          mpvGain(MediaKitEngine.mpvVolumeFor(amplitude)),
          closeTo(amplitude, 1e-9),
          reason: 'amplitude $amplitude did not survive the round trip',
        );
      }
    });

    test('endpoints are exact', () {
      expect(MediaKitEngine.mpvVolumeFor(0), 0);
      expect(MediaKitEngine.mpvVolumeFor(1), closeTo(100, 1e-9));
    });

    test('clamps out-of-range amplitude', () {
      expect(MediaKitEngine.mpvVolumeFor(-1), 0);
      // Not at 1.0 any more: the loudness match has to be able to bring a
      // quiet track *up*, and mpv's volume is the only place that can happen
      // on a build with no filters. The ceiling is mpv's own `volume-max`.
      expect(MediaKitEngine.mpvVolumeFor(1), closeTo(100, 1e-9));
      expect(MediaKitEngine.mpvVolumeFor(9), closeTo(130, 1e-3));
      expect(
        MediaKitEngine.mpvVolumeFor(MediaKitEngine.maxAmplitude),
        closeTo(130, 1e-3),
      );
    });

    test('a mid-slider setting is audible', () {
      // The bug: the slider's own 60 dB curve was cubed on top of itself, so
      // half travel came out at -90 dB instead of -30 dB.
      final amplitude = VolumeCurve.standard.amplitudeFor(0.5);
      expect(mpvGain(MediaKitEngine.mpvVolumeFor(amplitude)),
          closeTo(amplitude, 1e-9));
      expect(mpvGain(amplitude * 100), lessThan(amplitude / 100));
    });
  });
}
