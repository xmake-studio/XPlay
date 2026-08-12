import 'dart:async';

import 'package:smtc_windows/smtc_windows.dart' hide RepeatMode;

import '../core/app_log.dart';
import 'media_controls.dart';

/// Windows System Media Transport Controls.
///
/// Gives XPlay the same treatment as any native player: the hardware media
/// keys work even when the window is not focused, and the volume flyout shows
/// the current track with artwork.
class WindowsMediaControls implements MediaControls {
  WindowsMediaControls();

  static const String _tag = 'smtc';

  SMTCWindows? _smtc;
  StreamSubscription<PressedButton>? _buttons;
  final StreamController<MediaCommandEvent> _commands =
      StreamController<MediaCommandEvent>.broadcast();

  /// Last values written, so repeated identical updates are skipped.
  ///
  /// [update] is called on every position tick; pushing that across the FFI
  /// boundary sixty times a second would be pure waste, so metadata is only
  /// written when it actually changes.
  String? _lastMetadataKey;
  bool? _lastPlaying;

  @override
  Stream<MediaCommandEvent> get commands => _commands.stream;

  @override
  Future<void> attach() async {
    try {
      await SMTCWindows.initialize();
      final smtc = SMTCWindows(
        config: const SMTCConfig(
          playEnabled: true,
          pauseEnabled: true,
          nextEnabled: true,
          prevEnabled: true,
          stopEnabled: true,
          fastForwardEnabled: false,
          rewindEnabled: false,
        ),
      );
      _smtc = smtc;

      _buttons = smtc.buttonPressStream.listen(_onButton);
      log.info(_tag, 'system media controls attached');
    } catch (error, stackTrace) {
      // Losing media-key support must never stop the app from playing audio.
      log.error(_tag, 'could not attach system media controls', error,
          stackTrace);
    }
  }

  void _onButton(PressedButton button) {
    final command = switch (button) {
      PressedButton.play => MediaCommand.play,
      PressedButton.pause => MediaCommand.pause,
      PressedButton.next => MediaCommand.next,
      PressedButton.previous => MediaCommand.previous,
      PressedButton.stop => MediaCommand.stop,
      // Everything else on a media keyboard is not meaningful here.
      _ => null,
    };
    if (command == null) return;
    log.debug(_tag, 'media key: ${button.name}');
    if (!_commands.isClosed) _commands.add(MediaCommandEvent(command));
  }

  @override
  Future<void> update(MediaControlInfo info) async {
    final smtc = _smtc;
    if (smtc == null) return;

    final metadataKey =
        '${info.title}|${info.artist}|${info.album}|${info.artworkPath}';

    try {
      if (metadataKey != _lastMetadataKey) {
        _lastMetadataKey = metadataKey;
        await smtc.updateMetadata(
          MusicMetadata(
            title: info.title,
            artist: info.artist,
            album: info.album,
            albumArtist: info.artist,
            thumbnail: thumbnailUriFor(info.artworkPath),
          ),
        );
      }

      if (_lastPlaying != info.isPlaying) {
        _lastPlaying = info.isPlaying;
        await smtc.setPlaybackStatus(
          info.isPlaying ? PlaybackStatus.playing : PlaybackStatus.paused,
        );
      }

      // The timeline is what makes Windows show a progress bar; it is cheap
      // enough to push on every tick.
      await smtc.updateTimeline(
        PlaybackTimeline(
          startTimeMs: 0,
          endTimeMs: info.duration.inMilliseconds,
          positionMs: info.position.inMilliseconds,
        ),
      );
    } catch (error) {
      log.warn(_tag, 'media control update failed', error);
    }
  }

  /// Turns a path on disk into the URI the media session needs.
  ///
  /// SMTC does not take a file path. The plugin hands whatever it is given to
  /// `Windows.Foundation.Uri.CreateUri`, which rejects `C:\...\cover.jpg` — so
  /// every track was published with no artwork at all, and the volume flyout
  /// showed the generic placeholder. `file:///C:/.../cover.jpg` is what it
  /// wants. An http URL is passed through untouched, since that is already a
  /// URI and the session will fetch it.
  ///
  /// Visible for testing: this is pure string work and the bug it fixes is
  /// invisible without a real Windows session in front of you.
  static String? thumbnailUriFor(String? path) {
    if (path == null || path.trim().isEmpty) return null;
    final parsed = Uri.tryParse(path);
    if (parsed != null &&
        (parsed.isScheme('http') ||
            parsed.isScheme('https') ||
            parsed.isScheme('file'))) {
      return path;
    }
    return Uri.file(path, windows: true).toString();
  }

  @override
  Future<void> clear() async {
    final smtc = _smtc;
    if (smtc == null) return;
    _lastMetadataKey = null;
    _lastPlaying = null;
    try {
      await smtc.clearMetadata();
      await smtc.setPlaybackStatus(PlaybackStatus.stopped);
    } catch (error) {
      log.warn(_tag, 'clearing media controls failed', error);
    }
  }

  @override
  Future<void> detach() async {
    await _buttons?.cancel();
    _buttons = null;
    await _commands.close();
    try {
      await _smtc?.dispose();
    } catch (error) {
      log.warn(_tag, 'disposing media controls failed', error);
    }
    _smtc = null;
  }
}
