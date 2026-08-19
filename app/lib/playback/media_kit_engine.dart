import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';
import 'package:path/path.dart' as p;
import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import 'audio_engine.dart';
import 'dsp_filters.dart';
import 'impulse_response.dart';

/// [AudioEngine] backed by libmpv through media_kit.
///
/// One backend covers Windows and Android with the same code path, decodes
/// Opus/WebM natively, and exposes the filter graph needed for the equaliser
/// and pitch shift.
///
/// Note on filters: media_kit's own `setRate` and `setPitch` work by writing
/// mpv's `af` property, which would silently wipe out the equaliser chain. So
/// this engine never calls them. It drives mpv's `speed` property directly and
/// owns `af` exclusively, which is also why the player is constructed with
/// `pitch: false`. `audio-pitch-correction` is owned here too, and is switched
/// per settings rather than pinned: it selects between mpv's own stretcher and
/// plain resampling, and [DspFilters] decides which of the two a given set of
/// settings needs.
class MediaKitEngine implements AudioEngine {
  /// [scratchDirectory] is where the reverb's impulse response is written.
  /// Defaults to a folder in the system temporary directory: the file is
  /// derived entirely from the settings, so losing it costs a few milliseconds
  /// of regeneration and nothing else.
  MediaKitEngine({Directory? scratchDirectory})
      : _scratchDirectory = scratchDirectory;

  static const String _tag = 'engine';

  late final Player _player;
  NativePlayer? _native;

  final ValueNotifier<EngineStatus> _status =
      ValueNotifier<EngineStatus>(const EngineStatus());
  final StreamController<void> _completions =
      StreamController<void>.broadcast();
  final StreamController<XPlayFailure> _errors =
      StreamController<XPlayFailure>.broadcast();

  final List<StreamSubscription<Object?>> _subscriptions = [];

  bool _initialized = false;
  bool _disposed = false;

  /// The last filter string written, so identical updates are skipped.
  ///
  /// Rewriting `af` reinitialises the audio chain and produces an audible
  /// click, so this matters during slider drags.
  String _appliedFilters = '';
  double? _appliedSpeed;
  bool? _appliedPitchCorrection;

  /// The equaliser the current chain was built from.
  ///
  /// [setTempo] rebuilds the whole chain rather than just the speed, because
  /// speed, pitch and the equaliser all end up in the same two mpv properties
  /// and cannot be written independently.
  EqualizerSettings _equalizer = EqualizerSettings.flat;

  /// The reverb the current impulse response was generated for.
  ReverbSettings _reverb = ReverbSettings.off;

  DspBackend _backend = DspBackend.limited;

  /// The impulse response currently on disk, if any.
  ImpulseFile? _impulse;

  /// Which of the two impulse filenames is in use. See [_prepareImpulse].
  int _impulseSlot = 0;

  /// Where the impulse response is written.
  ///
  /// Injected so tests do not need a real application-support directory.
  final Directory? _scratchDirectory;

  /// Title of the track being loaded, used to word playback errors.
  String _currentTitle = 'this track';

  @override
  ValueListenable<EngineStatus> get status => _status;

  @override
  Stream<void> get completions => _completions.stream;

  @override
  Stream<XPlayFailure> get errors => _errors.stream;

  @override
  Future<void> initialize() async {
    if (_initialized) return;

    _player = Player(
      configuration: const PlayerConfiguration(
        // Audio only: no video output is ever created.
        vo: 'null',
        osc: false,
        // Must stay false. See the class comment.
        pitch: false,
        title: 'XPlay',
        // 8 MB is plenty for local files and keeps idle memory down. The
        // default 32 MB is sized for network video.
        bufferSize: 8 * 1024 * 1024,
        logLevel: MPVLogLevel.error,
      ),
    );

    final platform = _player.platform;
    if (platform is NativePlayer) {
      _native = platform;
      // Never keep the display awake for audio.
      await _setProperty('stop-screensaver', 'no');
      // Do not read cover art as a video track; we render artwork ourselves.
      await _setProperty('vid', 'no');
      // Gapless-ish: keep the next file's demuxer warm.
      await _setProperty('prefetch-playlist', 'yes');
      // The headroom the loudness match needs; see [maxAmplitude]. It is
      // mpv's own default, written down so a future mpv changing its mind
      // cannot quietly clip the boost.
      await _setProperty('volume-max', '130');
    } else {
      log.warn(
        _tag,
        'native player unavailable; equaliser and pitch will not work',
      );
    }

    _backend = await _probeBackend();

    _subscribe();
    _initialized = true;
    log.info(_tag, 'audio engine ready on the ${_backend.name} backend');
  }

  /// Works out what this libmpv can do, by asking it.
  ///
  /// media_kit ignores the return code of every property write, so a filter
  /// mpv does not have is not an error anyone hears about — the chain simply
  /// keeps its previous value and the effect silently does nothing. Writing a
  /// probe filter and reading the property back is therefore the only reliable
  /// way to tell the two builds apart.
  ///
  /// `rubberband` stands in for the whole full build: it and the libavfilter
  /// filters the reverb needs come from the same libmpv, and Windows either
  /// bundles that one or fails its build (see `windows/libmpv_full.cmake`).
  Future<DspBackend> _probeBackend() async {
    final native = _native;
    if (native == null) return DspBackend.limited;
    try {
      await native.setProperty('af', 'rubberband');
      final applied = await native.getProperty('af');
      await native.setProperty('af', '');
      return applied.contains('rubberband')
          ? DspBackend.full
          : DspBackend.limited;
    } catch (error) {
      log.warn(_tag, 'could not probe the audio backend', error);
      return DspBackend.limited;
    }
  }

  void _subscribe() {
    void listen<T>(Stream<T> stream, void Function(T value) onData) {
      _subscriptions.add(stream.listen(onData));
    }

    listen(_player.stream.position, (position) {
      _status.value = _status.value.copyWith(position: position);
    });

    listen(_player.stream.duration, (duration) {
      _status.value = _status.value.copyWith(duration: duration);
    });

    listen(_player.stream.playing, (playing) {
      final current = _status.value;
      // Ignore the transient `playing: false` that arrives while a new file is
      // still loading, otherwise the play button flickers.
      if (current.state == EngineState.loading && !playing) return;
      _status.value = current.copyWith(
        state: playing ? EngineState.playing : EngineState.paused,
      );
    });

    listen(_player.stream.buffering, (buffering) {
      _status.value = _status.value.copyWith(buffering: buffering);
    });

    listen(_player.stream.completed, (completed) {
      if (!completed) return;
      _status.value = _status.value.copyWith(state: EngineState.completed);
      if (!_completions.isClosed) _completions.add(null);
    });

    listen(_player.stream.error, (message) {
      final failure = _translateError(message);
      log.error(_tag, 'mpv error: $message');
      _status.value = _status.value.copyWith(state: EngineState.failed);
      if (!_errors.isClosed) _errors.add(failure);
    });
  }

  @override
  Future<void> load(
    String absolutePath, {
    Duration startAt = Duration.zero,
    String title = 'this track',
  }) async {
    _assertReady();
    _currentTitle = title;

    // Check before handing the path to mpv: a missing file produces a generic
    // backend error, and "the audio file is gone" is far more useful.
    if (!File(absolutePath).existsSync()) {
      throw PlaybackFailure.fileMissing(title: _currentTitle);
    }

    _status.value = EngineStatus(
      state: EngineState.loading,
      duration: _status.value.duration,
    );

    try {
      // [startAt] belongs to the media, not to a seek issued afterwards. A
      // `seek` between `open(play: false)` and `play` is silently discarded —
      // mpv has not finished loading the file, so there is nothing to seek —
      // and playback then begins at zero. For a track cut out of a long
      // recording that means hearing the wrong song from the wrong offset,
      // with the position bar pinned at zero until the playhead reaches where
      // the track was supposed to start. Handing mpv the start position with
      // the file makes the demuxer begin there.
      await _player.open(
        Media(
          absolutePath,
          start: startAt > Duration.zero ? startAt : null,
        ),
        play: false,
      );
      _status.value = _status.value.copyWith(
        state: EngineState.ready,
        position: startAt,
      );
    } catch (error, stackTrace) {
      _status.value = _status.value.copyWith(state: EngineState.failed);
      throw PlaybackFailure.engine(
        detail: 'XPlay could not open the audio file.',
        cause: error,
        stackTrace: stackTrace,
      );
    }
  }

  @override
  Future<void> play() async {
    _assertReady();
    await _player.play();
  }

  @override
  Future<void> pause() async {
    _assertReady();
    await _player.pause();
  }

  @override
  Future<void> stop() async {
    _assertReady();
    await _player.stop();
    _status.value = const EngineStatus();
  }

  @override
  Future<void> seek(Duration position) async {
    _assertReady();
    final clamped = position < Duration.zero ? Duration.zero : position;
    await _player.seek(clamped);
    // Publish immediately so the scrubber does not snap back while mpv
    // catches up.
    _status.value = _status.value.copyWith(position: clamped);
  }

  @override
  Future<void> setAmplitude(double amplitude) async {
    _assertReady();
    await _player.setVolume(mpvVolumeFor(amplitude));
  }

  /// Converts a linear amplitude in 0..1 to a value for mpv's `volume`.
  ///
  /// mpv's `volume` is not a percentage of amplitude. It cubes the value before
  /// using it as a gain: `gain = (volume / 100) ^ 3`, which is measurable
  /// straight out of the shipped libmpv — volume 50 comes out at amplitude
  /// 0.125, not 0.5. Passing an amplitude through unchanged therefore applied
  /// the volume curve a second time on top of itself, turning the 60 dB slider
  /// into a 180 dB one, which is why nothing was audible until the very top of
  /// the travel. Taking the cube root cancels mpv's curve exactly, so the
  /// amplitude [VolumeCurve] asked for is the amplitude that comes out.
  @visibleForTesting
  static double mpvVolumeFor(double amplitude) {
    final clamped = amplitude.clamp(0.0, maxAmplitude);
    if (clamped <= 0) return 0;
    return math.pow(clamped, 1 / 3).toDouble() * 100;
  }

  /// The loudest anything can be asked to play.
  ///
  /// Above 1.0 because the loudness match has to be able to bring a quiet
  /// upload *up*, and there is nowhere to do that but the volume property.
  /// The ceiling is mpv's own `--volume-max`, which defaults to 130 and is set
  /// explicitly at startup so it cannot be a surprise: 130 on the cubed curve
  /// is an amplitude of 2.197, or about +6.8 dB, which is more headroom than
  /// [Loudness.safeGainDbFor] will ever ask for.
  static const double maxAmplitude = 2.197;

  @override
  bool get supportsReverb => _backend == DspBackend.full;

  @override
  Future<void> setTempo(TempoSettings tempo) => setDsp(
        equalizer: _equalizer,
        tempo: tempo,
        reverb: _reverb,
        normalizeLoudness: _normalizeLoudness,
      );

  bool _normalizeLoudness = false;

  @override
  Future<void> setDsp({
    required EqualizerSettings equalizer,
    required TempoSettings tempo,
    ReverbSettings reverb = ReverbSettings.off,
    bool normalizeLoudness = false,
  }) async {
    _assertReady();

    _equalizer = equalizer;
    await _prepareImpulse(reverb);
    _reverb = reverb;
    _normalizeLoudness = normalizeLoudness;

    final chain = DspFilters.build(
      equalizer: equalizer,
      tempo: tempo,
      reverb: reverb,
      backend: _backend,
      impulse: _impulse,
      normalizeLoudness: normalizeLoudness,
    );

    // Correction decides what `speed` *means* — mpv's own stretcher, or plain
    // resampling — so it has to be in place before the speed that depends on
    // it, otherwise one audio buffer is played at the wrong pitch.
    if (_appliedPitchCorrection != chain.pitchCorrection) {
      await _setProperty(
        'audio-pitch-correction',
        chain.pitchCorrection ? 'yes' : 'no',
      );
      _appliedPitchCorrection = chain.pitchCorrection;
    }
    if (_appliedSpeed != chain.speed) {
      await _setProperty('speed', chain.speed.toStringAsFixed(6));
      _appliedSpeed = chain.speed;
    }
    if (chain.filters != _appliedFilters) {
      await _setProperty('af', chain.filters);
      _appliedFilters = chain.filters;
    }
    final bypassed = chain.filters.isEmpty && chain.speed == 1.0;
    log.debug(_tag, bypassed ? 'dsp bypassed' : 'dsp: $chain');
  }

  /// Writes the impulse response the reverb needs, if it is not already there.
  ///
  /// Generating it costs a few milliseconds of arithmetic and a megabyte or so
  /// of disk, and it only has to happen when the *shape* of the room changes —
  /// not when the mix moves, which is the slider people actually drag.
  Future<void> _prepareImpulse(ReverbSettings reverb) async {
    if (!supportsReverb || !reverb.isActive) {
      _impulse = null;
      return;
    }
    if (_impulse != null && !_reverb.needsNewImpulseResponse(reverb)) return;

    try {
      final directory = _scratchDirectory ??
          Directory(p.join(Directory.systemTemp.path, 'xplay'));
      await directory.create(recursive: true);
      final generated = ImpulseResponse.build(reverb);
      // Alternating names: overwriting the file the convolver is reading from
      // is a good way to hand it half a file.
      _impulseSlot = 1 - _impulseSlot;
      final file = File(p.join(directory.path, 'reverb-$_impulseSlot.wav'));
      await file.writeAsBytes(generated.wav, flush: true);
      _impulse = ImpulseFile(path: file.path, gain: generated.gain);
      log.debug(
        _tag,
        'reverb impulse: ${generated.duration.inMilliseconds} ms, '
        '${generated.wav.length ~/ 1024} KiB',
      );
    } catch (error) {
      // Losing the file costs the reverb, not playback.
      log.error(_tag, 'could not write the reverb impulse response', error);
      _impulse = null;
    }
  }

  Future<void> _setProperty(String property, String value) async {
    final native = _native;
    if (native == null) return;
    try {
      await native.setProperty(property, value);
    } catch (error, stackTrace) {
      // A rejected property is a bug in the filter string, not something the
      // user can fix, so it is logged rather than surfaced.
      log.error(_tag, 'setting $property=$value failed', error, stackTrace);
    }
  }

  void _assertReady() {
    if (_disposed) throw StateError('MediaKitEngine used after dispose');
    if (!_initialized) {
      throw StateError('MediaKitEngine.initialize() was not awaited');
    }
  }

  /// Turns an mpv error string into something worth showing a person.
  XPlayFailure _translateError(String message) {
    final lower = message.toLowerCase();
    if (lower.contains('no such file') || lower.contains('does not exist')) {
      return PlaybackFailure.fileMissing(title: _currentTitle);
    }
    if (lower.contains('unrecognized file format') ||
        lower.contains('could not open codec') ||
        lower.contains('unsupported')) {
      return PlaybackFailure.unsupportedFormat(title: _currentTitle);
    }
    if (lower.contains('audio device') || lower.contains('ao:')) {
      return PlaybackFailure.audioDevice(cause: message);
    }
    return PlaybackFailure.engine(
      detail: 'The audio backend reported: $message',
      cause: message,
    );
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    _subscriptions.clear();
    await _completions.close();
    await _errors.close();
    _status.dispose();
    if (_initialized) await _player.dispose();
    log.info(_tag, 'audio engine disposed');
  }
}
