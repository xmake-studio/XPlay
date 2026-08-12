import 'dart:async';
import 'dart:io';

import '../core/app_log.dart';
import '../data/repositories/library_repository.dart';
import 'media_controls.dart';
import 'player_controller.dart';
import 'windows_media_controls.dart';

/// Keeps the OS media controls and [PlayerController] in step, in both
/// directions.
///
/// Deliberately a separate object rather than logic inside the controller: the
/// controller should not know that an operating system exists, and this way
/// the whole integration can be switched off by not constructing it.
class MediaControlsBinder {
  MediaControlsBinder({
    required PlayerController player,
    required LibraryRepository library,
    MediaControls? controls,
  })  : _player = player,
        _library = library,
        _controls = controls ?? _defaultForPlatform();

  final PlayerController _player;
  final LibraryRepository _library;
  final MediaControls _controls;

  static const String _tag = 'media-controls';

  StreamSubscription<MediaCommandEvent>? _commandSubscription;
  Timer? _throttle;
  bool _dirty = false;

  /// Position updates are pushed at most this often.
  ///
  /// The OS only needs enough resolution for a progress bar, and each update
  /// crosses a platform boundary.
  static const Duration _updateInterval = Duration(seconds: 1);

  static MediaControls _defaultForPlatform() {
    if (Platform.isWindows) return WindowsMediaControls();
    // Android integration is provided by the audio service handler; other
    // platforms simply have none.
    return const NoopMediaControls();
  }

  Future<void> start() async {
    await _controls.attach();
    _commandSubscription = _controls.commands.listen(_onCommand);
    _player.addListener(_onPlayerChanged);
    _throttle = Timer.periodic(_updateInterval, (_) => _flush());
    log.info(_tag, 'bound to ${_controls.runtimeType}');
  }

  void _onPlayerChanged() {
    // Mark dirty and let the timer push it, so a burst of notifications
    // during a track change results in one update rather than a dozen.
    _dirty = true;
  }

  void _flush() {
    final track = _player.currentTrack;
    if (track == null) {
      if (_dirty) {
        _dirty = false;
        unawaited(_controls.clear());
      }
      return;
    }

    _dirty = false;
    final artworkPath = track.artworkPath == null
        ? null
        : _library.storage.absolutePath(track.artworkPath!);

    unawaited(
      _controls.update(
        MediaControlInfo.from(
          track: track,
          position: _player.position,
          isPlaying: _player.isPlaying,
          artworkPath: artworkPath,
        ),
      ),
    );
  }

  Future<void> _onCommand(MediaCommandEvent event) async {
    switch (event.command) {
      case MediaCommand.play:
        if (!_player.isPlaying) await _player.togglePlayPause();
      case MediaCommand.pause:
        if (_player.isPlaying) await _player.togglePlayPause();
      case MediaCommand.playPause:
        await _player.togglePlayPause();
      case MediaCommand.next:
        await _player.next();
      case MediaCommand.previous:
        await _player.previous();
      case MediaCommand.stop:
        if (_player.isPlaying) await _player.togglePlayPause();
      case MediaCommand.seek:
        final position = event.position;
        if (position != null) await _player.seek(position);
    }
    // Reflect the new state immediately rather than waiting for the tick.
    _flush();
  }

  Future<void> stop() async {
    _throttle?.cancel();
    _player.removeListener(_onPlayerChanged);
    await _commandSubscription?.cancel();
    await _controls.detach();
  }
}
