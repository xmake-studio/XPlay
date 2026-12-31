import 'package:meta/meta.dart';

/// Every error that can reach the user flows through this hierarchy.
///
/// The rule for the whole codebase: layers below the UI never throw raw
/// [Exception]s across their public boundary. They translate to an
/// [XPlayFailure] with a message a non-technical person can act on. The UI then
/// only has to render [message] and [hint] — it never inspects exception types
/// or parses strings.
@immutable
sealed class XPlayFailure implements Exception {
  const XPlayFailure({
    required this.code,
    required this.message,
    this.hint,
    this.cause,
    this.stackTrace,
  });

  /// Stable machine-readable identifier such as `network.offline`.
  ///
  /// Used for logs and for the rare case where calling code must branch on a
  /// specific error. Never shown to the user.
  final String code;

  /// Plain-language description of what went wrong.
  ///
  /// Written for a human: no stack traces, no HTTP jargon, no class names.
  final String message;

  /// What the user can do about it, if anything. Rendered under [message].
  final String? hint;

  /// The underlying error, kept for logs only.
  final Object? cause;

  final StackTrace? stackTrace;

  /// Whether retrying the identical operation could plausibly succeed.
  ///
  /// Drives automatic retry in the download queue and whether the UI offers a
  /// "Try again" button.
  bool get isRetryable;

  /// Whether this failure is the user's own doing (bad input, cancelled) rather
  /// than a system problem. Presented more quietly in the UI.
  bool get isUserFault => false;

  /// Single-line form for log files.
  String toLogString() {
    final buffer = StringBuffer('[$code] $message');
    if (cause != null) buffer.write(' <- $cause');
    return buffer.toString();
  }

  @override
  String toString() => toLogString();
}

/// The device could not reach the network at all, or the request timed out.
final class NetworkFailure extends XPlayFailure {
  const NetworkFailure._({
    required super.code,
    required super.message,
    super.hint,
    super.cause,
    super.stackTrace,
  });

  factory NetworkFailure.offline({Object? cause, StackTrace? stackTrace}) =>
      NetworkFailure._(
        code: 'network.offline',
        message: 'No internet connection.',
        hint: 'Your downloaded music still plays offline. '
            'Reconnect to search or download.',
        cause: cause,
        stackTrace: stackTrace,
      );

  factory NetworkFailure.timeout({
    required String what,
    Object? cause,
    StackTrace? stackTrace,
  }) =>
      NetworkFailure._(
        code: 'network.timeout',
        message: '$what took too long to respond.',
        hint: 'The connection may be slow. Try again.',
        cause: cause,
        stackTrace: stackTrace,
      );

  factory NetworkFailure.server({
    required String service,
    required int statusCode,
    Object? cause,
    StackTrace? stackTrace,
  }) =>
      NetworkFailure._(
        code: 'network.server.$statusCode',
        message: '$service returned an error (code $statusCode).',
        hint: statusCode >= 500
            ? 'The problem is on their side. Try again in a few minutes.'
            : 'This usually resolves itself. Try again.',
        cause: cause,
        stackTrace: stackTrace,
      );

  @override
  bool get isRetryable => true;
}

/// A service asked us to slow down.
final class RateLimitFailure extends XPlayFailure {
  const RateLimitFailure({
    required this.service,
    this.retryAfter,
    super.cause,
    super.stackTrace,
  }) : super(
          code: 'network.rate_limited',
          message: '$service is temporarily limiting requests.',
          hint: 'Downloads will resume automatically in a moment.',
        );

  /// Which service refused.
  ///
  /// Kept rather than only being folded into the message: the download queue
  /// rests the source that said no and goes on using the others, and it cannot
  /// do that if the only record of who refused is a sentence.
  final String service;

  final Duration? retryAfter;

  @override
  bool get isRetryable => true;
}

/// A track exists but this source will not serve it to us.
final class SourceFailure extends XPlayFailure {
  const SourceFailure._({
    required super.code,
    required super.message,
    super.hint,
    super.cause,
    super.stackTrace,
  });

  factory SourceFailure.unavailable({required String title}) => SourceFailure._(
        code: 'source.unavailable',
        message: '"$title" is no longer available at its source.',
        hint: 'It may have been deleted or made private. '
            'Try searching for another version of the track.',
      );

  /// YouTube answered the anonymous player request with "sign in to confirm
  /// you're not a bot".
  ///
  /// Deliberately its own failure rather than [SourceFailure.unavailable]: the
  /// video is there and public, and saying it was "deleted or made private"
  /// sends the user hunting for another upload of something that is fine. The
  /// wall is applied per video and per session, so the same link often works a
  /// minute later — which is why this one is retryable.
  factory SourceFailure.signInRequired({required String title}) =>
      SourceFailure._(
        code: 'source.sign_in_required',
        message: 'YouTube is asking this device to prove it is not a bot '
            'before it will serve "$title".',
        hint: 'This usually clears on its own — the download will be retried '
            'automatically. If it keeps happening, try again in a few minutes.',
      );

  /// Every client that hands out a plain stream URL refused this network, and
  /// the ones that answered handed out URLs that serve only their first
  /// megabyte.
  ///
  /// Distinct from [SourceFailure.signInRequired], which is the same refusal
  /// seen one video at a time and does clear on its own. This is the state
  /// where it does not: the address itself is being asked to verify, so every
  /// video refuses and retrying is pure cost.
  ///
  /// The hint names a proxy and nothing else because that is what was left
  /// standing after the alternatives were measured. A signed-in session does
  /// not lift it, and neither does a proof-of-origin token: minting one
  /// succeeds from a refused address and the stream URLs stay refused with it
  /// attached. Every client that hands out a whole-file URL answers the bot
  /// check, the one that still answers serves a megabyte and stops, and the
  /// web player is left on a streaming protocol with no file behind it. The
  /// exit address is the variable.
  ///
  /// Not retryable, deliberately. Left retryable it re-queues every track in
  /// the library against a wall that will not move for hours, and the pacing
  /// governor reads the flood as rate limiting and slows the sources that
  /// still work.
  factory SourceFailure.verificationRequired({
    required String title,
    Object? cause,
  }) =>
      SourceFailure._(
        code: 'source.verification_required',
        message: 'YouTube is asking this network to verify itself before it '
            'will serve "$title" in full.',
        hint: 'YouTube does this to whole addresses, not to one track, so '
            'every download from this connection will keep failing. Signing '
            'in does not clear it. Install the XPlay browser extension '
            '(Settings > Browser extension): it fetches through the browser '
            'you watch YouTube in, which YouTube does not refuse. Or set an '
            'HTTP proxy under Settings > YouTube > Connection.',
        cause: cause,
      );

  /// The user asked to test a YouTube session before configuring one.
  factory SourceFailure.noSession() => SourceFailure._(
        code: 'source.no_session',
        message: 'No YouTube session is configured.',
        hint: 'Choose an exported cookies.txt file first.',
      );

  factory SourceFailure.regionBlocked({required String title}) =>
      SourceFailure._(
        code: 'source.region_blocked',
        message: '"$title" is not available in your region.',
        hint: 'Try searching for an alternative upload of the same track.',
      );

  factory SourceFailure.ageRestricted({required String title}) =>
      SourceFailure._(
        code: 'source.age_restricted',
        message: '"$title" is age-restricted and cannot be downloaded.',
        hint: 'Look for a different upload of the same track.',
      );

  factory SourceFailure.noAudioStream({required String title}) =>
      SourceFailure._(
        code: 'source.no_audio_stream',
        message: 'No downloadable audio was found for "$title".',
        hint: 'The source may be a live stream or a video without audio.',
      );

  /// The browser extension was asked to fetch the audio and could not.
  ///
  /// [reason] is the extension's own sentence — "the player never started",
  /// "YouTube stopped sending after 40%" — because that is the part worth
  /// reading. Retryable: the usual causes are a tab closed mid-way or a
  /// browser that was busy, and none of them are about the track.
  factory SourceFailure.browserFailed({
    required String title,
    required String reason,
  }) =>
      SourceFailure._(
        code: 'source.browser_failed',
        message: 'Your browser could not fetch "$title": $reason',
        hint: 'Check that the video plays in your browser. The download will '
            'be tried again.',
      );

  /// The extractor broke — usually because the provider changed their site.
  factory SourceFailure.extractorBroken({
    required String source,
    Object? cause,
    StackTrace? stackTrace,
  }) =>
      SourceFailure._(
        code: 'source.extractor_broken',
        message: 'XPlay could not read data from $source.',
        hint: '$source likely changed how it works. '
            'Updating XPlay usually fixes this.',
        cause: cause,
        stackTrace: stackTrace,
      );

  @override
  bool get isRetryable =>
      code == 'source.extractor_broken' ||
      code == 'source.sign_in_required' ||
      code == 'source.browser_failed';
}

/// Nothing matched a search or lookup.
final class NotFoundFailure extends XPlayFailure {
  const NotFoundFailure({
    required String what,
    super.hint,
  }) : super(
          code: 'not_found',
          message: 'Nothing found for $what.',
        );

  @override
  bool get isRetryable => false;
}

/// Local disk problems: no space, no permission, corrupted file.
final class StorageFailure extends XPlayFailure {
  const StorageFailure._({
    required super.code,
    required super.message,
    super.hint,
    super.cause,
    super.stackTrace,
  });

  factory StorageFailure.diskFull({
    required int neededBytes,
    required int availableBytes,
  }) =>
      StorageFailure._(
        code: 'storage.disk_full',
        message: 'Not enough free space to finish this download.',
        hint: 'Needs ${_mb(neededBytes)} but only ${_mb(availableBytes)} '
            'is free. Free up some space or lower the download quality.',
      );

  factory StorageFailure.permissionDenied({required String path}) =>
      StorageFailure._(
        code: 'storage.permission_denied',
        message: 'XPlay is not allowed to write to its music folder.',
        hint: 'Check that the folder still exists and is writable:\n$path',
      );

  factory StorageFailure.corrupted({
    required String title,
    Object? cause,
    StackTrace? stackTrace,
  }) =>
      StorageFailure._(
        code: 'storage.corrupted',
        message: 'The downloaded file for "$title" is damaged.',
        hint: 'Delete it and download the track again.',
        cause: cause,
        stackTrace: stackTrace,
      );

  factory StorageFailure.io({
    required String operation,
    Object? cause,
    StackTrace? stackTrace,
  }) =>
      StorageFailure._(
        code: 'storage.io',
        message: 'A file operation failed while trying to $operation.',
        hint: 'Make sure the drive is connected and not full.',
        cause: cause,
        stackTrace: stackTrace,
      );

  /// The folder picked for the library cannot be used as one.
  ///
  /// [reason] is the whole message the user gets, because every way of
  /// choosing a bad folder is wrong for a different and specific reason.
  factory StorageFailure.badLibraryFolder({required String reason}) =>
      StorageFailure._(
        code: 'storage.bad_library_folder',
        message: 'That folder cannot hold the XPlay library.',
        hint: reason,
      );

  /// Moving the library folder failed part-way and was undone.
  factory StorageFailure.moveFailed({
    required String path,
    Object? cause,
    StackTrace? stackTrace,
  }) =>
      StorageFailure._(
        code: 'storage.move_failed',
        message: 'The library could not be moved.',
        hint: 'Files that had already been moved were put back, so the '
            'library is still readable where it was:\n$path',
        cause: cause,
        stackTrace: stackTrace,
      );

  static String _mb(int bytes) =>
      '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';

  @override
  bool get isRetryable => code == 'storage.io';
}

/// The audio engine refused to play something.
final class PlaybackFailure extends XPlayFailure {
  const PlaybackFailure._({
    required super.code,
    required super.message,
    super.hint,
    super.cause,
    super.stackTrace,
  });

  factory PlaybackFailure.fileMissing({required String title}) =>
      PlaybackFailure._(
        code: 'playback.file_missing',
        message: '"$title" is in your library but the audio file is gone.',
        hint: 'It may have been deleted outside XPlay. Download it again.',
      );

  /// The track was never downloaded, as opposed to having lost its file.
  ///
  /// Worth its own case: telling someone their file "is gone" when it was
  /// never there sends them looking for a problem that does not exist.
  factory PlaybackFailure.notDownloaded({required String title}) =>
      PlaybackFailure._(
        code: 'playback.not_downloaded',
        message: '"$title" has not been downloaded yet.',
        hint: 'It has been added to the download queue.',
      );

  /// Several queued tracks in a row could not be played and were stepped over.
  ///
  /// Reported once for the whole run rather than once per track: a queue with
  /// twenty undownloaded songs in it should say so once, not bury the screen
  /// in twenty messages naming tracks the listener never asked for.
  factory PlaybackFailure.severalSkipped({required int count}) =>
      PlaybackFailure._(
        code: 'playback.skipped',
        message: 'Skipped $count tracks that were not ready to play.',
        hint: 'They are queued for download. Open Downloads to check on them.',
      );

  factory PlaybackFailure.unsupportedFormat({
    required String title,
    String? codec,
  }) =>
      PlaybackFailure._(
        code: 'playback.unsupported_format',
        message: codec == null
            ? '"$title" is in a format XPlay cannot play.'
            : '"$title" uses $codec, which XPlay cannot play.',
        hint: 'Re-download the track to convert it to a supported format.',
      );

  factory PlaybackFailure.audioDevice({
    Object? cause,
    StackTrace? stackTrace,
  }) =>
      PlaybackFailure._(
        code: 'playback.audio_device',
        message: 'XPlay lost access to your audio output.',
        hint: 'Check that your speakers or headphones are still connected.',
        cause: cause,
        stackTrace: stackTrace,
      );

  factory PlaybackFailure.engine({
    required String detail,
    Object? cause,
    StackTrace? stackTrace,
  }) =>
      PlaybackFailure._(
        code: 'playback.engine',
        message: 'Playback stopped unexpectedly.',
        hint: detail,
        cause: cause,
        stackTrace: stackTrace,
      );

  @override
  bool get isRetryable => code == 'playback.audio_device';
}

/// Something about what the user asked to import does not work.
final class ImportFailure extends XPlayFailure {
  const ImportFailure._({
    required super.code,
    required super.message,
    super.hint,
  });

  factory ImportFailure.unrecognisedLink({required String input}) =>
      ImportFailure._(
        code: 'import.unrecognised_link',
        message: 'XPlay does not recognise that link.',
        hint: 'Paste a YouTube video or playlist link, a Spotify playlist, '
            'album or track link, or pick an audio file from your device.\n'
            'Got: ${_truncate(input, 80)}',
      );

  factory ImportFailure.privatePlaylist({required String service}) =>
      ImportFailure._(
        code: 'import.private_playlist',
        message: 'That $service playlist is private.',
        hint: 'Set the playlist to public or unlisted, then import it again.',
      );

  factory ImportFailure.noChapters({required String title}) => ImportFailure._(
        code: 'import.no_chapters',
        message: 'No track list was found inside "$title".',
        hint: 'XPlay looks for chapters, then for timestamps in the '
            'description. You can still split the tracks manually.',
      );

  factory ImportFailure.unsupportedFile({required String extension}) =>
      ImportFailure._(
        code: 'import.unsupported_file',
        message: '.$extension files cannot be imported.',
        hint: 'Supported: mp3, m4a, aac, opus, ogg, flac, wav.',
      );

  /// [what] is the file or folder the user pointed at.
  factory ImportFailure.notAnExport({required String what}) => ImportFailure._(
        code: 'import.not_an_export',
        message: 'No Spotify data was found in "${_truncate(what, 60)}".',
        hint: 'Pick the zip Spotify emailed you, or the folder you unpacked '
            'it into. XPlay reads Playlist*.json and YourLibrary.json from '
            'inside it.',
      );

  /// A file offered as a captured Liked Songs list that is not one.
  ///
  /// Separate from [notAnExport] because the fix is different: this is not the
  /// zip Spotify emails, it is the file the capture snippet writes.
  factory ImportFailure.notALikedSongsList({required String what}) =>
      ImportFailure._(
        code: 'import.not_a_liked_list',
        message: 'No liked songs were found in "${_truncate(what, 60)}".',
        hint: 'Pick the spotify-liked-songs.json written by the capture '
            'snippet, run on your Liked Songs page in the browser.',
      );

  /// A zip that could not be opened at all, as opposed to one with nothing of
  /// interest inside it.
  factory ImportFailure.unreadableArchive({required String what}) =>
      ImportFailure._(
        code: 'import.unreadable_archive',
        message: '"${_truncate(what, 60)}" could not be opened.',
        hint: 'The file may be damaged or only partly downloaded. Download it '
            'from Spotify again, or unpack it and pick the folder instead.',
      );

  /// A file offered as an XPlay library archive that is not one, or is one
  /// that cannot be opened.
  factory ImportFailure.notALibraryArchive({required String what}) =>
      ImportFailure._(
        code: 'import.not_a_library_archive',
        message: '"${_truncate(what, 60)}" is not an XPlay library archive.',
        hint: 'Pick the .zip that "Export library" wrote on the other device. '
            'If this is that file, it may be damaged or only partly copied.',
      );

  /// An archive written by a version of XPlay that this one cannot read.
  ///
  /// Refused outright rather than read as far as it goes: a partly understood
  /// library is merged into the real one, and there is no undo for that.
  factory ImportFailure.archiveTooNew({
    required int format,
    required int supported,
  }) =>
      ImportFailure._(
        code: 'import.archive_too_new',
        message: 'That archive was written by a newer version of XPlay.',
        hint: 'It is in format $format and this version reads up to '
            '$supported. Update XPlay on this device, then import it again.',
      );

  factory ImportFailure.credentialsMissing({required String service}) =>
      ImportFailure._(
        code: 'import.credentials_missing',
        message: '$service importing is not set up yet.',
        hint: 'Add your $service API credentials in Settings > Imports.',
      );

  @override
  bool get isRetryable => false;

  @override
  bool get isUserFault => true;
}

/// Sync server authentication and authorisation.
final class AuthFailure extends XPlayFailure {
  const AuthFailure._({
    required super.code,
    required super.message,
    super.hint,
  });

  factory AuthFailure.badCredentials() => const AuthFailure._(
        code: 'auth.bad_credentials',
        message: 'Wrong username or password.',
        hint: 'Check your sync server credentials and try again.',
      );

  factory AuthFailure.sessionExpired() => const AuthFailure._(
        code: 'auth.session_expired',
        message: 'Your sync session expired.',
        hint: 'Sign in to your server again to keep syncing.',
      );

  factory AuthFailure.notConfigured() => const AuthFailure._(
        code: 'auth.not_configured',
        message: 'No sync server is set up.',
        hint: 'Add your server address in Settings > Sync.',
      );

  @override
  bool get isRetryable => false;

  @override
  bool get isUserFault => code == 'auth.bad_credentials';
}

/// Sync-specific problems that are not authentication.
final class SyncFailure extends XPlayFailure {
  const SyncFailure._({
    required super.code,
    required super.message,
    super.hint,
  });

  factory SyncFailure.unreachable({required String host}) => SyncFailure._(
        code: 'sync.unreachable',
        message: 'Could not reach your sync server.',
        hint: 'Check that $host is online and the address is correct. '
            'Your library still works offline.',
      );

  factory SyncFailure.versionMismatch({
    required String serverVersion,
    required String clientVersion,
  }) =>
      SyncFailure._(
        code: 'sync.version_mismatch',
        message: 'Your server and app versions do not match.',
        hint: 'Server is $serverVersion, app expects $clientVersion. '
            'Update whichever is older.',
      );

  factory SyncFailure.quotaExceeded({
    required int usedBytes,
    required int limitBytes,
  }) =>
      SyncFailure._(
        code: 'sync.quota_exceeded',
        message: 'Your server has run out of storage.',
        hint: 'Using ${StorageFailure._mb(usedBytes)} of '
            '${StorageFailure._mb(limitBytes)}. '
            'Metadata still syncs; only uploaded audio files are affected.',
      );

  factory SyncFailure.insecureTransport({required String host}) =>
      SyncFailure._(
        code: 'sync.insecure_transport',
        message: 'Refusing to send your password over an unencrypted '
            'connection.',
        hint: 'Use https:// for $host, or enable "Allow insecure sync" in '
            'Settings if this is a private network you trust.',
      );

  @override
  bool get isRetryable => code == 'sync.unreachable';
}

/// Input that failed validation before anything was attempted.
final class ValidationFailure extends XPlayFailure {
  const ValidationFailure({
    required String field,
    required String problem,
    super.hint,
  }) : super(code: 'validation', message: '$field $problem');

  @override
  bool get isRetryable => false;

  @override
  bool get isUserFault => true;
}

/// The user cancelled. Kept as a failure so it flows through the same paths,
/// but the UI should stay silent about it.
final class CancelledFailure extends XPlayFailure {
  const CancelledFailure({String? what})
      : super(
          code: 'cancelled',
          message: what == null ? 'Cancelled.' : '$what was cancelled.',
        );

  @override
  bool get isRetryable => false;

  @override
  bool get isUserFault => true;
}

/// A failure rehydrated from storage.
///
/// The download queue persists a failure as three text columns so the user
/// still sees why something failed after restarting the app. The original
/// subclass cannot be recovered from that, and does not need to be: everything
/// the UI renders is here. Retryability is inferred from the [code] prefix so
/// it keeps matching the live types' behaviour.
final class StoredFailure extends XPlayFailure {
  const StoredFailure({
    required super.code,
    required super.message,
    super.hint,
  });

  @override
  bool get isRetryable =>
      code.startsWith('network.') ||
      code == 'storage.io' ||
      code == 'source.extractor_broken' ||
      code == 'unexpected';

  @override
  bool get isUserFault => code == 'cancelled' || code.startsWith('import.');
}

/// Escape hatch. Anything reaching this is a bug worth fixing, so it carries
/// the original error prominently for the log.
final class UnexpectedFailure extends XPlayFailure {
  const UnexpectedFailure({
    required String context,
    super.cause,
    super.stackTrace,
  }) : super(
          code: 'unexpected',
          message: 'Something went wrong while trying to $context.',
          hint: 'This is a bug in XPlay. The details are in the log '
              '(Settings > Diagnostics).',
        );

  @override
  bool get isRetryable => true;
}

String _truncate(String value, int max) =>
    value.length <= max ? value : '${value.substring(0, max)}...';
