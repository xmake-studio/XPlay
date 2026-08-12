import 'dart:async';

import 'package:audio_service/audio_service.dart';

import '../core/app_log.dart';
import 'media_controls.dart' as xplay;

/// Bridges Android's media session to XPlay.
///
/// `audio_service` requires its handler to exist before the app starts, but
/// the player is built later during boot. The handler therefore owns nothing
/// and simply forwards button presses onto a stream that the binder listens
/// to once everything is constructed.
class XPlayAudioHandler extends BaseAudioHandler {
  final StreamController<xplay.MediaCommandEvent> _commands =
      StreamController<xplay.MediaCommandEvent>.broadcast();

  Stream<xplay.MediaCommandEvent> get commands => _commands.stream;

  void _emit(xplay.MediaCommand command, {Duration? position}) {
    if (_commands.isClosed) return;
    _commands.add(xplay.MediaCommandEvent(command, position: position));
  }

  @override
  Future<void> play() async => _emit(xplay.MediaCommand.play);

  @override
  Future<void> pause() async => _emit(xplay.MediaCommand.pause);

  @override
  Future<void> stop() async => _emit(xplay.MediaCommand.stop);

  @override
  Future<void> skipToNext() async => _emit(xplay.MediaCommand.next);

  @override
  Future<void> skipToPrevious() async => _emit(xplay.MediaCommand.previous);

  @override
  Future<void> seek(Duration position) async =>
      _emit(xplay.MediaCommand.seek, position: position);

  Future<void> shutdown() async {
    await _commands.close();
  }
}

/// [xplay.MediaControls] backed by [XPlayAudioHandler].
class AndroidMediaControls implements xplay.MediaControls {
  AndroidMediaControls(this._handler);

  final XPlayAudioHandler _handler;

  static const String _tag = 'android-media';

  String? _lastItemKey;

  @override
  Stream<xplay.MediaCommandEvent> get commands => _handler.commands;

  @override
  Future<void> attach() async {
    log.info(_tag, 'media session attached');
  }

  @override
  Future<void> update(xplay.MediaControlInfo info) async {
    final key = '${info.title}|${info.artist}|${info.artworkPath}';
    if (key != _lastItemKey) {
      _lastItemKey = key;
      _handler.mediaItem.add(
        MediaItem(
          // The notification only needs a stable identity, not a real URI.
          id: key.hashCode.toString(),
          title: info.title,
          artist: info.artist,
          album: info.album,
          duration: info.duration,
          artUri: info.artworkPath == null
              ? null
              : Uri.file(info.artworkPath!),
        ),
      );
    }

    _handler.playbackState.add(
      PlaybackState(
        controls: [
          MediaControl.skipToPrevious,
          if (info.isPlaying) MediaControl.pause else MediaControl.play,
          MediaControl.skipToNext,
        ],
        systemActions: const {MediaAction.seek},
        androidCompactActionIndices: const [0, 1, 2],
        processingState: AudioProcessingState.ready,
        playing: info.isPlaying,
        updatePosition: info.position,
      ),
    );
  }

  @override
  Future<void> clear() async {
    _lastItemKey = null;
    _handler.playbackState.add(
      PlaybackState(
        processingState: AudioProcessingState.idle,
        playing: false,
      ),
    );
  }

  @override
  Future<void> detach() async {
    await _handler.shutdown();
  }
}

/// Starts the Android media session.
///
/// Returns null on other platforms, or when the service could not start —
/// media controls are a convenience, and failing to get them must never stop
/// the app from playing music.
Future<AndroidMediaControls?> initialiseAndroidMediaControls() async {
  try {
    final handler = await AudioService.init(
      builder: XPlayAudioHandler.new,
      config: const AudioServiceConfig(
        androidNotificationChannelId: 'com.xplay.playback',
        androidNotificationChannelName: 'Playback',
        androidNotificationChannelDescription:
            'Shows what XPlay is playing and its controls.',
        // Keep the notification while paused: dismissing it on pause makes
        // resuming from the lock screen impossible.
        androidNotificationOngoing: false,
        androidStopForegroundOnPause: true,
      ),
    );
    return AndroidMediaControls(handler);
  } on Object catch (error, stackTrace) {
    log.error(
      'android-media',
      'could not start the media session',
      error,
      stackTrace,
    );
    return null;
  }
}
