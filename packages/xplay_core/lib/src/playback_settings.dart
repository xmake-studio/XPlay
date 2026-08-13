import 'package:meta/meta.dart';

/// What happens when the queue reaches its end, or a track reaches its end.
///
/// Playback never simply stops at the end: the button toggles between
/// repeating the queue and repeating the track, with no "off" state.
enum RepeatMode {
  all('Repeat queue'),
  one('Repeat track');

  const RepeatMode(this.label);

  final String label;

  /// Cycles in the order the button press expects.
  RepeatMode get next =>
      this == RepeatMode.all ? RepeatMode.one : RepeatMode.all;

  /// Falls back to [RepeatMode.all], which also absorbs the `off` written by
  /// older versions.
  static RepeatMode fromName(String? name) => RepeatMode.values.firstWhere(
        (mode) => mode.name == name,
        orElse: () => RepeatMode.all,
      );
}

/// How the queue is reordered when shuffle is on.
///
/// More than a boolean, because plain random shuffle clusters the same artist
/// together and keeps replaying the same favourites.
enum ShuffleMode {
  off(
    'In order',
    'Plays the queue exactly as listed.',
  ),
  random(
    'Shuffle',
    'Classic random order.',
  ),
  spread(
    'Smart shuffle',
    'Random, but keeps songs by the same artist apart.',
  ),
  leastPlayed(
    'Rediscover',
    'Favours tracks you have played least.',
  );

  const ShuffleMode(this.label, this.blurb);

  final String label;
  final String blurb;

  bool get isOn => this != ShuffleMode.off;

  static ShuffleMode fromName(String? name) => ShuffleMode.values.firstWhere(
        (mode) => mode.name == name,
        orElse: () => ShuffleMode.off,
      );
}

/// A single graphic equaliser band.
@immutable
class EqBand {
  const EqBand({required this.centerHz, required this.gainDb});

  final int centerHz;

  /// Gain in decibels, clamped to [EqualizerSettings.maxGainDb].
  final double gainDb;

  EqBand withGain(double gain) => EqBand(
        centerHz: centerHz,
        gainDb: gain.clamp(
          -EqualizerSettings.maxGainDb,
          EqualizerSettings.maxGainDb,
        ),
      );

  /// `31 Hz`, `1.0 kHz`, `16 kHz`
  String get label => centerHz >= 1000
      ? '${(centerHz / 1000).toStringAsFixed(centerHz % 1000 == 0 ? 0 : 1)} kHz'
      : '$centerHz Hz';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is EqBand &&
          other.centerHz == centerHz &&
          other.gainDb == gainDb);

  @override
  int get hashCode => Object.hash(centerHz, gainDb);
}

/// Ten-band graphic equaliser at the standard ISO octave centres.
@immutable
class EqualizerSettings {
  const EqualizerSettings({required this.enabled, required this.bands});

  final bool enabled;
  final List<EqBand> bands;

  static const double maxGainDb = 12;

  static const List<int> frequencies = [
    31,
    62,
    125,
    250,
    500,
    1000,
    2000,
    4000,
    8000,
    16000,
  ];

  static final EqualizerSettings flat = EqualizerSettings(
    enabled: false,
    bands: [
      for (final hz in frequencies) EqBand(centerHz: hz, gainDb: 0),
    ],
  );

  /// True when every band sits at 0 dB, so the filter can be skipped entirely.
  bool get isFlat => bands.every((band) => band.gainDb.abs() < 0.05);

  /// Whether the DSP chain needs to run at all.
  bool get isActive => enabled && !isFlat;

  EqualizerSettings withBandGain(int index, double gainDb) {
    if (index < 0 || index >= bands.length) return this;
    final updated = List<EqBand>.of(bands);
    updated[index] = updated[index].withGain(gainDb);
    return EqualizerSettings(enabled: enabled, bands: updated);
  }

  EqualizerSettings withEnabled(bool value) =>
      EqualizerSettings(enabled: value, bands: bands);

  /// Named starting points. The user can adjust from any of these.
  static final Map<String, List<double>> presets = {
    'Flat': [0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    'Bass boost': [7, 6, 4.5, 2, 0, 0, 0, 0, 0, 0],
    'Bass cut': [-8, -6, -3, -1, 0, 0, 0, 0, 0, 0],
    'Vocal': [-2, -2, 0, 2, 4, 4.5, 3, 1, 0, -1],
    'Treble boost': [0, 0, 0, 0, 0, 1, 2.5, 4, 5.5, 6],
    'Loudness': [6, 4.5, 2, 0, -1, -1, 0, 2, 4, 5],
    'Podcast': [-6, -4, -1, 2, 4, 4, 2, 0, -2, -4],
    'Night': [-3, -2, 0, 1, 2, 2, 1, 0, -2, -4],
  };

  EqualizerSettings applyPreset(String name) {
    final gains = presets[name];
    if (gains == null) return this;
    return EqualizerSettings(
      enabled: true,
      bands: [
        for (var i = 0; i < frequencies.length; i++)
          EqBand(
            centerHz: frequencies[i],
            gainDb: i < gains.length ? gains[i] : 0,
          ),
      ],
    );
  }

  Map<String, Object?> toJson() => {
        'enabled': enabled,
        'gains': [for (final band in bands) band.gainDb],
      };

  static EqualizerSettings fromJson(Map<String, Object?> json) {
    final gains =
        (json['gains'] as List<Object?>?)?.cast<num>().toList() ?? const [];
    return EqualizerSettings(
      enabled: json['enabled'] as bool? ?? false,
      bands: [
        for (var i = 0; i < frequencies.length; i++)
          EqBand(
            centerHz: frequencies[i],
            gainDb: i < gains.length ? gains[i].toDouble() : 0,
          ),
      ],
    );
  }
}

/// Realtime reverb.
///
/// The parameters are the ones a person can actually hear apart, named the way
/// a reverb pedal names them rather than the way the maths does. What they
/// drive is a synthesised impulse response — see the app's `ImpulseResponse` —
/// so "size" really is a room size and "decay" really is an RT60, rather than
/// two knobs on an echo box that happen to interact.
@immutable
class ReverbSettings {
  const ReverbSettings({
    this.enabled = false,
    this.mix = 0.28,
    this.decaySeconds = 2.2,
    this.size = 0.6,
    this.damping = 0.5,
    this.preDelayMs = 24,
    this.width = 1.0,
  });

  static const ReverbSettings off = ReverbSettings();

  static const double minDecaySeconds = 0.2;
  static const double maxDecaySeconds = 8.0;
  static const double maxPreDelayMs = 150;

  /// Whether the reverb runs at all.
  final bool enabled;

  /// Wet/dry balance, 0 (all dry) to 1 (all wet).
  final double mix;

  /// RT60: how long the tail takes to fall by 60 dB.
  final double decaySeconds;

  /// Room size, 0 (small and tight) to 1 (large hall).
  ///
  /// Separate from [decaySeconds] because they are separate things: a small
  /// tiled room can ring for a long time, and a big hall can be well damped.
  /// Size sets how far apart the early reflections are; decay sets how long
  /// everything takes to die away.
  final double size;

  /// How much faster the top end decays than the bottom, 0 to 1.
  ///
  /// Real rooms swallow treble first — air and soft furnishings absorb it —
  /// and a tail without this sounds like metal.
  final double damping;

  /// Gap between the dry sound and the start of the tail.
  ///
  /// A few tens of milliseconds keeps vocals intelligible: the word arrives
  /// before its reflection does.
  final double preDelayMs;

  /// Stereo spread of the tail, 0 (mono) to 1 (fully decorrelated).
  final double width;

  /// Whether the DSP chain needs to run at all.
  bool get isActive => enabled && mix > 0.001;

  ReverbSettings copyWith({
    bool? enabled,
    double? mix,
    double? decaySeconds,
    double? size,
    double? damping,
    double? preDelayMs,
    double? width,
  }) =>
      ReverbSettings(
        enabled: enabled ?? this.enabled,
        mix: (mix ?? this.mix).clamp(0.0, 1.0),
        decaySeconds: (decaySeconds ?? this.decaySeconds)
            .clamp(minDecaySeconds, maxDecaySeconds),
        size: (size ?? this.size).clamp(0.0, 1.0),
        damping: (damping ?? this.damping).clamp(0.0, 1.0),
        preDelayMs: (preDelayMs ?? this.preDelayMs).clamp(0.0, maxPreDelayMs),
        width: (width ?? this.width).clamp(0.0, 1.0),
      );

  /// True when [other] would need a different impulse response.
  ///
  /// [mix] is deliberately not part of this: it is a gain the filter takes as a
  /// live command, so moving that slider must not cost a rebuild.
  bool needsNewImpulseResponse(ReverbSettings other) =>
      other.decaySeconds != decaySeconds ||
      other.size != size ||
      other.damping != damping ||
      other.preDelayMs != preDelayMs ||
      other.width != width;

  /// `28 %`
  String get mixLabel => '${(mix * 100).round()} %';

  /// `2.2 s`
  String get decayLabel => '${decaySeconds.toStringAsFixed(1)} s';

  /// `24 ms`
  String get preDelayLabel => '${preDelayMs.round()} ms';

  /// Named starting points, in the order they belong on screen.
  static const Map<String, ReverbSettings> presets = {
    'Room': ReverbSettings(
      enabled: true,
      mix: 0.18,
      decaySeconds: 0.9,
      size: 0.25,
      damping: 0.55,
      preDelayMs: 12,
      width: 0.8,
    ),
    'Hall': ReverbSettings(
      enabled: true,
      mix: 0.3,
      decaySeconds: 2.6,
      size: 0.75,
      damping: 0.45,
      preDelayMs: 32,
      width: 1,
    ),
    'Cathedral': ReverbSettings(
      enabled: true,
      mix: 0.4,
      decaySeconds: 5.5,
      size: 1,
      damping: 0.3,
      preDelayMs: 60,
      width: 1,
    ),
    'Plate': ReverbSettings(
      enabled: true,
      mix: 0.32,
      decaySeconds: 2.0,
      size: 0.15,
      damping: 0.2,
      preDelayMs: 8,
      width: 0.9,
    ),
    // The one this feature exists for. Long, dark and wide, sitting under a
    // track played at 0.8x.
    'Slowed': ReverbSettings(
      enabled: true,
      mix: 0.45,
      decaySeconds: 3.4,
      size: 0.85,
      damping: 0.6,
      preDelayMs: 20,
      width: 1,
    ),
  };

  Map<String, Object?> toJson() => {
        'enabled': enabled,
        'mix': mix,
        'decaySeconds': decaySeconds,
        'size': size,
        'damping': damping,
        'preDelayMs': preDelayMs,
        'width': width,
      };

  static ReverbSettings fromJson(Map<String, Object?> json) =>
      const ReverbSettings().copyWith(
        enabled: json['enabled'] as bool? ?? false,
        mix: (json['mix'] as num?)?.toDouble(),
        decaySeconds: (json['decaySeconds'] as num?)?.toDouble(),
        size: (json['size'] as num?)?.toDouble(),
        damping: (json['damping'] as num?)?.toDouble(),
        preDelayMs: (json['preDelayMs'] as num?)?.toDouble(),
        width: (json['width'] as num?)?.toDouble(),
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is ReverbSettings &&
          other.enabled == enabled &&
          other.mix == mix &&
          other.decaySeconds == decaySeconds &&
          other.size == size &&
          other.damping == damping &&
          other.preDelayMs == preDelayMs &&
          other.width == width);

  @override
  int get hashCode =>
      Object.hash(enabled, mix, decaySeconds, size, damping, preDelayMs, width);
}

/// Realtime tempo and pitch adjustment.
///
/// [speed] and [semitones] are independent: changing speed with
/// [preservePitch] on uses time-stretching, so a track can be slowed without
/// the "tape slowdown" effect — and turning [preservePitch] off gives exactly
/// that effect, which is what people usually want for slowed-and-reverb.
@immutable
class TempoSettings {
  const TempoSettings({
    this.speed = 1.0,
    this.semitones = 0.0,
    this.preservePitch = true,
  });

  static const TempoSettings normal = TempoSettings();

  static const double minSpeed = 0.25;
  static const double maxSpeed = 3.0;
  static const double maxSemitones = 12;

  final double speed;

  /// Pitch shift in semitones. Applied independently of [speed].
  final double semitones;

  /// When true, changing [speed] does not change pitch.
  final bool preservePitch;

  bool get isActive =>
      (speed - 1.0).abs() > 0.001 || semitones.abs() > 0.01;

  TempoSettings withSpeed(double value) => TempoSettings(
        speed: value.clamp(minSpeed, maxSpeed),
        semitones: semitones,
        preservePitch: preservePitch,
      );

  TempoSettings withSemitones(double value) => TempoSettings(
        speed: speed,
        semitones: value.clamp(-maxSemitones, maxSemitones),
        preservePitch: preservePitch,
      );

  TempoSettings withPreservePitch(bool value) => TempoSettings(
        speed: speed,
        semitones: semitones,
        preservePitch: value,
      );

  /// `1.00x`, `0.85x`
  String get speedLabel => '${speed.toStringAsFixed(2)}x';

  /// `+2.0 st`, `0 st`
  String get pitchLabel => semitones.abs() < 0.05
      ? '0 st'
      : '${semitones > 0 ? '+' : ''}${semitones.toStringAsFixed(1)} st';

  Map<String, Object?> toJson() => {
        'speed': speed,
        'semitones': semitones,
        'preservePitch': preservePitch,
      };

  static TempoSettings fromJson(Map<String, Object?> json) => TempoSettings(
        speed: (json['speed'] as num?)?.toDouble() ?? 1.0,
        semitones: (json['semitones'] as num?)?.toDouble() ?? 0.0,
        preservePitch: json['preservePitch'] as bool? ?? true,
      );
}
