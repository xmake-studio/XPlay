import 'package:xplay_core/xplay_core.dart';

/// What the OS media controls need to know about the current track.
class MediaControlInfo {
  const MediaControlInfo({
    required this.title,
    required this.artist,
    required this.album,
    required this.duration,
    required this.position,
    required this.isPlaying,
    this.artworkPath,
  });

  final String title;
  final String artist;
  final String? album;
  final Duration duration;
  final Duration position;
  final bool isPlaying;

  /// Absolute path to cover art, when one has been downloaded.
  final String? artworkPath;

  static MediaControlInfo from({
    required Track track,
    required Duration position,
    required bool isPlaying,
    String? artworkPath,
  }) =>
      MediaControlInfo(
        title: track.title,
        artist: track.displayArtist,
        album: track.album,
        duration: track.duration,
        position: position,
        isPlaying: isPlaying,
        artworkPath: artworkPath,
      );
}

/// Commands the OS can send back to the app.
enum MediaCommand { play, pause, playPause, next, previous, stop, seek }

/// Platform integration for the system's own media controls.
///
/// Two very different implementations sit behind this: a foreground service
/// with a notification on Android, and the System Media Transport Controls on
/// Windows. Both boil down to "tell the OS what is playing" and "tell me when
/// the user pressed a button", which is all this interface exposes.
///
/// A no-op implementation is used on platforms without support, so callers
/// never have to check.
abstract interface class MediaControls {
  /// Connects to the platform. Safe to call when unsupported.
  Future<void> attach();

  /// Publishes the current track and playback position.
  Future<void> update(MediaControlInfo info);

  /// Clears the controls when playback stops entirely.
  Future<void> clear();

  /// Button presses coming from the OS.
  Stream<MediaCommandEvent> get commands;

  Future<void> detach();
}

/// A command with its optional argument.
class MediaCommandEvent {
  const MediaCommandEvent(this.command, {this.position});

  final MediaCommand command;

  /// Target position for [MediaCommand.seek].
  final Duration? position;
}

/// Used on platforms where no integration exists.
class NoopMediaControls implements MediaControls {
  const NoopMediaControls();

  @override
  Future<void> attach() async {}

  @override
  Future<void> update(MediaControlInfo info) async {}

  @override
  Future<void> clear() async {}

  @override
  Stream<MediaCommandEvent> get commands => const Stream.empty();

  @override
  Future<void> detach() async {}
}
