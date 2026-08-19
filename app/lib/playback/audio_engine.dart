import 'package:flutter/foundation.dart';
import 'package:xplay_core/xplay_core.dart';

/// What the engine is currently doing.
enum EngineState { idle, loading, ready, playing, paused, completed, failed }

/// A snapshot of the engine, published on every meaningful change.
@immutable
class EngineStatus {
  const EngineStatus({
    this.state = EngineState.idle,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.buffering = false,
  });

  final EngineState state;
  final Duration position;
  final Duration duration;
  final bool buffering;

  bool get isPlaying => state == EngineState.playing;

  double get progress => duration.inMilliseconds <= 0
      ? 0
      : (position.inMilliseconds / duration.inMilliseconds).clamp(0.0, 1.0);

  EngineStatus copyWith({
    EngineState? state,
    Duration? position,
    Duration? duration,
    bool? buffering,
  }) =>
      EngineStatus(
        state: state ?? this.state,
        position: position ?? this.position,
        duration: duration ?? this.duration,
        buffering: buffering ?? this.buffering,
      );
}

/// The audio backend, behind an interface.
///
/// Everything above this line — the queue, the controller, the UI — talks only
/// to [AudioEngine]. That keeps libmpv from leaking into the rest of the app,
/// makes the controller testable with a fake, and means swapping the backend
/// later touches exactly one file.
abstract interface class AudioEngine {
  /// Prepares the backend. Must complete before any other call.
  Future<void> initialize();

  /// Loads a local file, without starting playback.
  ///
  /// [title] is used only to word errors. Without it the backend can only say
  /// "this track", which is worse than useless when several are queued.
  ///
  /// Throws [PlaybackFailure] if the file is missing or unplayable.
  Future<void> load(
    String absolutePath, {
    Duration startAt = Duration.zero,
    String title = 'this track',
  });

  Future<void> play();

  Future<void> pause();

  /// Stops and unloads the current media.
  Future<void> stop();

  Future<void> seek(Duration position);

  /// Sets output level as a linear amplitude.
  ///
  /// The caller is responsible for applying [VolumeCurve] *and* the track's own
  /// loudness match; the engine takes one plain amplitude so it stays free of
  /// presentation concerns and so the two gains cannot be applied in different
  /// places and drift. Above 1 is allowed — that is how a quiet track is
  /// brought up — and the backend clamps to whatever headroom it has.
  Future<void> setAmplitude(double amplitude);

  /// Playback rate. Pitch is preserved according to
  /// [TempoSettings.preservePitch].
  Future<void> setTempo(TempoSettings tempo);

  /// Applies the equaliser, speed, pitch shift and reverb together.
  ///
  /// They share mpv's two DSP properties and cannot be written independently,
  /// so every change goes through one call carrying the whole state.
  Future<void> setDsp({
    required EqualizerSettings equalizer,
    required TempoSettings tempo,
    ReverbSettings reverb = ReverbSettings.off,
    bool normalizeLoudness = false,
  });

  /// Whether this backend can run the reverb at all.
  ///
  /// False on builds of libmpv with libavfilter mostly compiled out, which is
  /// what media_kit ships for Android. The UI asks so it can say why rather
  /// than offering a control that does nothing.
  bool get supportsReverb;

  /// Current status, updated continuously.
  ValueListenable<EngineStatus> get status;

  /// Fires once when a track reaches its natural end.
  Stream<void> get completions;

  /// Backend errors, already translated into user-facing failures.
  Stream<XPlayFailure> get errors;

  Future<void> dispose();
}
