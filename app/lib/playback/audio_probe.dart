import 'dart:async';

import 'package:media_kit/media_kit.dart';

import '../core/app_log.dart';

/// Reads the duration of a local audio file.
///
/// Importing a file the user already has means XPlay has to work out how long
/// it is, and the only reliable way is to let the decoder tell us. This opens
/// the file paused on a throwaway player, reads the duration, and stops —
/// no decoding of the actual audio, no bundled ffprobe binary.
class AudioProbe {
  AudioProbe();

  static const String _tag = 'probe';
  static const Duration _timeout = Duration(seconds: 12);

  Player? _player;

  Player get _instance => _player ??= Player(
        configuration: const PlayerConfiguration(
          vo: 'null',
          osc: false,
          muted: true,
          // Small buffer: this only ever reads headers.
          bufferSize: 1024 * 1024,
          logLevel: MPVLogLevel.error,
        ),
      );

  /// Duration of the file at [path], or [Duration.zero] if it cannot be read.
  ///
  /// Never throws: a file with an unreadable header is still worth importing,
  /// and the duration will be corrected the first time it plays.
  Future<Duration> durationOf(String path) async {
    try {
      final player = _instance;
      final completer = Completer<Duration>();

      late final StreamSubscription<Duration> subscription;
      subscription = player.stream.duration.listen((duration) {
        if (duration > Duration.zero && !completer.isCompleted) {
          completer.complete(duration);
        }
      });

      await player.open(Media(path), play: false);

      // The value may already be known by the time the listener attaches.
      final known = player.state.duration;
      if (known > Duration.zero && !completer.isCompleted) {
        completer.complete(known);
      }

      final result = await completer.future.timeout(
        _timeout,
        onTimeout: () {
          log.warn(_tag, 'timed out reading duration of $path');
          return Duration.zero;
        },
      );

      await subscription.cancel();
      await player.stop();
      return result;
    } on Object catch (error) {
      log.warn(_tag, 'could not read duration of $path', error);
      return Duration.zero;
    }
  }

  void dispose() {
    unawaited(_player?.dispose());
    _player = null;
  }
}
