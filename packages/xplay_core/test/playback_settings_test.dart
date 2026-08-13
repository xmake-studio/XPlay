import 'package:test/test.dart';
import 'package:xplay_core/xplay_core.dart';

void main() {
  group('EqualizerSettings', () {
    test('flat is ten ISO octave bands at zero', () {
      expect(EqualizerSettings.flat.bands.length, 10);
      expect(
        EqualizerSettings.flat.bands.map((b) => b.centerHz),
        EqualizerSettings.frequencies,
      );
      expect(EqualizerSettings.flat.isFlat, isTrue);
      expect(EqualizerSettings.flat.isActive, isFalse);
    });

    test('a preset turns the equaliser on and sets every band', () {
      final boosted = EqualizerSettings.flat.applyPreset('Bass boost');
      expect(boosted.enabled, isTrue);
      expect(boosted.isActive, isTrue);
      expect(boosted.bands.first.gainDb, 7);
      expect(boosted.bands.last.gainDb, 0);
    });

    test('an unknown preset changes nothing', () {
      final same = EqualizerSettings.flat.applyPreset('Not a preset');
      expect(same.isFlat, isTrue);
      expect(same.enabled, isFalse);
    });

    test('every shipped preset covers all ten bands', () {
      for (final entry in EqualizerSettings.presets.entries) {
        expect(
          entry.value.length,
          EqualizerSettings.frequencies.length,
          reason: 'preset "${entry.key}" has the wrong number of gains',
        );
      }
    });

    test('gains are clamped to the usable range', () {
      final clamped = EqualizerSettings.flat.withBandGain(0, 99);
      expect(clamped.bands.first.gainDb, EqualizerSettings.maxGainDb);

      final floored = EqualizerSettings.flat.withBandGain(0, -99);
      expect(floored.bands.first.gainDb, -EqualizerSettings.maxGainDb);
    });

    test('an out-of-range band index is ignored rather than throwing', () {
      expect(EqualizerSettings.flat.withBandGain(-1, 5).isFlat, isTrue);
      expect(EqualizerSettings.flat.withBandGain(99, 5).isFlat, isTrue);
    });

    test('survives a round trip through JSON', () {
      final original =
          EqualizerSettings.flat.applyPreset('Vocal').withBandGain(3, 5.5);
      final restored = EqualizerSettings.fromJson(original.toJson());

      expect(restored.enabled, original.enabled);
      expect(restored.bands, original.bands);
    });

    test('a truncated stored value fills the missing bands with zero', () {
      final restored = EqualizerSettings.fromJson({
        'enabled': true,
        'gains': [3, 3],
      });
      expect(restored.bands.length, 10);
      expect(restored.bands[2].gainDb, 0);
    });

    test('band labels read the way a person writes frequencies', () {
      expect(const EqBand(centerHz: 31, gainDb: 0).label, '31 Hz');
      expect(const EqBand(centerHz: 1000, gainDb: 0).label, '1 kHz');
      expect(const EqBand(centerHz: 16000, gainDb: 0).label, '16 kHz');
    });
  });

  group('TempoSettings', () {
    test('normal is inactive', () {
      expect(TempoSettings.normal.isActive, isFalse);
    });

    test('speed and pitch are clamped', () {
      expect(TempoSettings.normal.withSpeed(99).speed, TempoSettings.maxSpeed);
      expect(
        TempoSettings.normal.withSpeed(0).speed,
        TempoSettings.minSpeed,
      );
      expect(
        TempoSettings.normal.withSemitones(50).semitones,
        TempoSettings.maxSemitones,
      );
      expect(
        TempoSettings.normal.withSemitones(-50).semitones,
        -TempoSettings.maxSemitones,
      );
    });

    test('changing one axis leaves the others alone', () {
      const start = TempoSettings(
        speed: 1.4,
        semitones: 3,
        preservePitch: false,
      );
      expect(start.withSpeed(0.9).semitones, 3);
      expect(start.withSpeed(0.9).preservePitch, isFalse);
      expect(start.withSemitones(-2).speed, 1.4);
      expect(start.withPreservePitch(true).speed, 1.4);
    });

    test('labels are what the sliders show', () {
      expect(const TempoSettings(speed: 1).speedLabel, '1.00x');
      expect(const TempoSettings(speed: 0.85).speedLabel, '0.85x');
      expect(const TempoSettings().pitchLabel, '0 st');
      expect(const TempoSettings(semitones: 2).pitchLabel, '+2.0 st');
      expect(const TempoSettings(semitones: -1.5).pitchLabel, '-1.5 st');
    });

    test('survives a round trip through JSON', () {
      const original = TempoSettings(
        speed: 0.75,
        semitones: -4,
        preservePitch: false,
      );
      final restored = TempoSettings.fromJson(original.toJson());

      expect(restored.speed, original.speed);
      expect(restored.semitones, original.semitones);
      expect(restored.preservePitch, original.preservePitch);
    });
  });

  group('RepeatMode and ShuffleMode', () {
    test('repeat toggles between queue and track', () {
      expect(RepeatMode.all.next, RepeatMode.one);
      expect(RepeatMode.one.next, RepeatMode.all);
    });

    test('an unknown stored name falls back to a safe default', () {
      // 'off' is what older versions wrote; it now maps to repeating the queue.
      expect(RepeatMode.fromName('off'), RepeatMode.all);
      expect(RepeatMode.fromName('nonsense'), RepeatMode.all);
      expect(RepeatMode.fromName(null), RepeatMode.all);
      expect(ShuffleMode.fromName('nonsense'), ShuffleMode.off);
    });

    test('only off means shuffle is off', () {
      expect(ShuffleMode.off.isOn, isFalse);
      for (final mode in ShuffleMode.values.where((m) => m != ShuffleMode.off)) {
        expect(mode.isOn, isTrue, reason: mode.name);
      }
    });
  });

  group('ReverbSettings', () {
    test('is off, and free, by default', () {
      expect(ReverbSettings.off.enabled, isFalse);
      expect(ReverbSettings.off.isActive, isFalse);
    });

    test('an enabled reverb at zero mix is still nothing to run', () {
      const silent = ReverbSettings(enabled: true, mix: 0);
      expect(silent.isActive, isFalse);
    });

    test('clamps every parameter to a range that means something', () {
      final absurd = ReverbSettings.off.copyWith(
        mix: 4,
        decaySeconds: 900,
        size: -2,
        damping: 7,
        preDelayMs: 9000,
        width: -1,
      );
      expect(absurd.mix, 1);
      expect(absurd.decaySeconds, ReverbSettings.maxDecaySeconds);
      expect(absurd.size, 0);
      expect(absurd.damping, 1);
      expect(absurd.preDelayMs, ReverbSettings.maxPreDelayMs);
      expect(absurd.width, 0);
    });

    test('only the room parameters need a new impulse response', () {
      const base = ReverbSettings(enabled: true);
      // The mix is a gain applied outside the convolution, so moving it must
      // not cost a regeneration.
      expect(base.needsNewImpulseResponse(base.copyWith(mix: 0.9)), isFalse);
      expect(base.needsNewImpulseResponse(base.copyWith(enabled: false)),
          isFalse);
      for (final changed in [
        base.copyWith(decaySeconds: 4),
        base.copyWith(size: 0.1),
        base.copyWith(damping: 0.1),
        base.copyWith(preDelayMs: 100),
        base.copyWith(width: 0.2),
      ]) {
        expect(base.needsNewImpulseResponse(changed), isTrue);
      }
    });

    test('survives a round trip through JSON', () {
      const settings = ReverbSettings(
        enabled: true,
        mix: 0.42,
        decaySeconds: 3.3,
        size: 0.7,
        damping: 0.25,
        preDelayMs: 44,
        width: 0.8,
      );
      expect(ReverbSettings.fromJson(settings.toJson()), settings);
    });

    test('a missing or half-written record reads as off, not as broken', () {
      expect(ReverbSettings.fromJson(const {}), ReverbSettings.off);
      expect(
        ReverbSettings.fromJson(const {'enabled': true}).decaySeconds,
        ReverbSettings.off.decaySeconds,
      );
    });

    test('every preset is switched on and audible', () {
      // A preset that has to be enabled by hand afterwards is a trap.
      for (final entry in ReverbSettings.presets.entries) {
        expect(entry.value.isActive, isTrue, reason: entry.key);
        expect(entry.value.decaySeconds,
            inInclusiveRange(ReverbSettings.minDecaySeconds,
                ReverbSettings.maxDecaySeconds),
            reason: entry.key);
      }
    });
  });
}
