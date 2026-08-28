import 'dart:async';

import 'package:media_kit/media_kit.dart';

import '../core/app_log.dart';

/// What one pass over a file measured.
class LoudnessMeasurement {
  const LoudnessMeasurement({required this.lufs, this.peak});

  /// Integrated loudness over the whole file, in LUFS.
  final double lufs;

  /// Highest peak as a linear amplitude, when the filter reported one.
  ///
  /// Can exceed 1: this is the true peak, so it counts the overshoot between
  /// samples that a converter has to reproduce.
  final double? peak;

  @override
  String toString() => 'LoudnessMeasurement(${lufs.toStringAsFixed(1)} LUFS'
      '${peak == null ? '' : ', peak ${peak!.toStringAsFixed(3)}'})';
}

/// Measures how loud a file is, once, by decoding it.
///
/// This is the missing half of the loudness match. The realtime filter already
/// in the app has to guess at a track while it is playing; this reads the
/// whole file with libavfilter's `ebur128` — the same EBU R128 meter the
/// streaming services normalise with — and hands back one number to keep.
///
/// The decode runs on a player of its own with no audio output and no timing,
/// so it goes at whatever speed the CPU manages rather than at the speed of
/// the music: a four-minute track is a second or two, not four minutes.
///
/// Only possible on a libmpv with a real libavfilter behind it — the same
/// division the reverb and the equaliser live with, see [DspFilters]. On the
/// cut-down build media_kit ships for Android the filter is not there, and
/// asking for it would cost the audio track rather than producing a number, so
/// [isSupported] is checked once and answers false for the whole session.
class LoudnessScanner {
  LoudnessScanner();

  static const String _tag = 'loudness';

  /// mpv label on the meter, so its metadata can be addressed by name.
  static const String _label = 'xrg';

  /// A file that will not finish is a file that is not worth waiting for.
  ///
  /// Generous, because this is measured in decode time rather than play time
  /// and an hour-long DJ set on a slow disk is a legitimate thing to be
  /// holding. Nothing depends on the answer arriving.
  static const Duration _timeout = Duration(minutes: 3);

  Player? _player;
  NativePlayer? _native;

  /// Null until the first scan has asked libmpv what it can do.
  bool? _supported;

  Future<Player> _instance() async {
    final held = _player;
    if (held != null) return held;

    final player = Player(
      configuration: const PlayerConfiguration(
        vo: 'null',
        osc: false,
        muted: true,
        // Only ever reads audio frames; nothing is buffered ahead.
        bufferSize: 1024 * 1024,
        logLevel: MPVLogLevel.error,
      ),
    );
    _player = player;

    final platform = player.platform;
    if (platform is NativePlayer) {
      _native = platform;
      // No device is opened at all, so scanning cannot make a sound, cannot
      // fight the real player for an exclusive output, and cannot be paced to
      // realtime by one.
      await platform.setProperty('ao', 'null');
      // The null output still *pretends* to be a sound card: it hands frames
      // back at the speed a real device would take them, so without this a
      // library takes exactly as long to measure as it takes to listen to.
      // This is the property that makes the scan a scan — measured, a
      // three-minute track goes from over 90 seconds to under one.
      await platform.setProperty('ao-null-untimed', 'yes');
      // `untimed` is the video half of the same idea. Nothing here decodes
      // video, but it costs nothing and covers a file whose audio arrives in
      // a container mpv insists on treating as timed.
      await platform.setProperty('untimed', 'yes');
      await platform.setProperty('vid', 'no');
    }
    return player;
  }

  /// Whether this build of libmpv has the meter at all.
  ///
  /// Asked the way the engine asks about `rubberband`: write the filter, read
  /// the property back, and believe what is there. media_kit ignores the
  /// return code of a property write, so a filter that does not exist is not
  /// an error anybody hears about — the chain simply keeps its old value.
  Future<bool> get isSupported async {
    final held = _supported;
    if (held != null) return held;

    try {
      await _instance();
      final native = _native;
      if (native == null) return _supported = false;
      await native.setProperty('af', _filter);
      final applied = await native.getProperty('af');
      await native.setProperty('af', '');
      return _supported = applied.contains('ebur128');
    } catch (error) {
      log.warn(_tag, 'could not ask libmpv for the loudness meter', error);
      return _supported = false;
    }
  }

  /// The meter, as an `af` entry.
  ///
  /// `format=floatp` in front for the same reason the DSP chain has one: a
  /// packed sample format makes libavfilter try to insert its own conversion,
  /// and on a build without `aresample` the graph then fails to configure at
  /// all. `peak=true` asks for the *true* peak — the inter-sample one, which
  /// is what says how much of a boost the file can take without clipping. It
  /// arrives under `true_peak`, and only there: this mode leaves `sample_peak`
  /// empty. `framelog=quiet` keeps ffmpeg's per-frame report out of the log.
  static const String _filter =
      'format=format=floatp,@$_label:lavfi=[ebur128=metadata=1:peak=true'
      ':framelog=quiet]';

  /// Measures the file at [path], or returns null if it cannot be measured.
  ///
  /// [start] and [end] bound what is measured, for a track cut out of a longer
  /// recording. They are not an optimisation but the correct answer: a
  /// ninety-minute mix has one loudness and the songs inside it have their
  /// own, and measuring the whole file would give every chapter of it the same
  /// number. That they also turn N full decodes of one long file into one
  /// decode shared between its N chapters is the same fact seen from the other
  /// side — a library of album rips was spending almost all of its scan
  /// re-reading a handful of very long files.
  ///
  /// Handed to mpv with the file rather than seeked to afterwards, for the
  /// reason [MediaKitEngine] opens clips the same way: a seek issued before
  /// the demuxer has finished loading is discarded.
  ///
  /// Never throws. A file that will not decode, a build without the meter and
  /// a scan that times out are all the same answer to the caller — there is no
  /// number for this file — and none of them is worth interrupting anybody
  /// over.
  Future<LoudnessMeasurement?> measure(
    String path, {
    Duration? start,
    Duration? end,
  }) async {
    if (!await isSupported) return null;

    try {
      final player = await _instance();
      final native = _native;
      if (native == null) return null;

      await native.setProperty('af', _filter);

      final finished = Completer<void>();
      late final StreamSubscription<bool> completions;
      completions = player.stream.completed.listen((completed) {
        if (completed && !finished.isCompleted) finished.complete();
      });

      try {
        await player.open(
          Media(
            path,
            start: start != null && start > Duration.zero ? start : null,
            end: end,
          ),
        );
        await finished.future.timeout(
          _timeout,
          onTimeout: () => log.warn(_tag, 'timed out measuring $path'),
        );

        // Read before stopping: `stop` tears the filter chain down, and with
        // it the metadata that is the entire point of the exercise.
        final lufs = await _metadata(native, 'lavfi.r128.I');
        // `peak=true` fills in `true_peak` and leaves `sample_peak` empty; the
        // fallback is for a build whose ebur128 only offers the latter.
        final peak = await _metadata(native, 'lavfi.r128.true_peak') ??
            await _metadata(native, 'lavfi.r128.sample_peak');
        if (lufs == null) {
          log.warn(_tag, 'no loudness reported for $path');
          return null;
        }
        return LoudnessMeasurement(
          lufs: lufs,
          // Already a plain amplitude, which is what everything above wants.
          // The filter's own *log* prints dBFS, but the metadata it publishes
          // is linear — checked against a synthesised half-scale tone, which
          // reports exactly 0.500. Above 1 is ordinary and meaningful: a true
          // peak counts the overshoot between samples, and a loud master
          // routinely lands around 1.2.
          peak: peak == null || peak.isNaN || peak <= 0 ? null : peak,
        );
      } finally {
        await completions.cancel();
        await player.stop();
        await native.setProperty('af', '');
      }
    } on Object catch (error) {
      log.warn(_tag, 'could not measure $path', error);
      return null;
    }
  }

  /// One value out of the meter's metadata map, or null if it is not there.
  Future<double?> _metadata(NativePlayer native, String key) async {
    try {
      final raw = await native.getProperty('af-metadata/$_label/$key');
      return raw.isEmpty ? null : double.tryParse(raw);
    } on Object {
      return null;
    }
  }

  Future<void> dispose() async {
    final player = _player;
    _player = null;
    _native = null;
    if (player != null) await player.dispose();
  }
}
