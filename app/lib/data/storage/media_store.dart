import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/app_log.dart';
import '../../core/ids.dart';

/// Owns where files live on disk.
///
/// Everything stored under a single root, with paths recorded in the database
/// *relative* to that root. That is what lets the whole library be moved to
/// another drive, or restored on a second machine, without rewriting rows.
class MediaStore {
  MediaStore._(this._root);

  /// Absolute path of the media root.
  ///
  /// Not final: the library can be moved while the app is running, and every
  /// caller resolves paths through [absolutePath] at the moment it needs them
  /// rather than holding an absolute path of its own. Retargeting the store is
  /// therefore all it takes for the rest of the app to follow the files —
  /// see [retarget].
  Directory get root => _root;
  Directory _root;

  static const String _tag = 'storage';

  static const String _audioDir = 'audio';
  static const String _artworkDir = 'artwork';
  static const String _tempDir = 'partial';

  /// The directories that hold the library itself and travel with it.
  ///
  /// Deliberately not "everything under the root": `library.db` sits in the
  /// default root and is open for the life of the process, and the partial
  /// directory holds downloads that are worth restarting rather than moving.
  static const List<String> movableDirectories = [_audioDir, _artworkDir];

  /// Opens the store, creating the directory tree if needed.
  ///
  /// [overrideRoot] comes from Settings, letting the user put their library on
  /// a different drive.
  static Future<MediaStore> open({String? overrideRoot}) async {
    Directory base;
    if (overrideRoot != null && overrideRoot.trim().isNotEmpty) {
      base = Directory(overrideRoot);
    } else {
      base = Directory(await defaultRootPath());
    }

    final store = MediaStore._(base);
    await store._ensureDirectories();
    log.info(_tag, 'media root: ${base.path}');
    return store;
  }

  /// Where the library lives when the user has not chosen anywhere else.
  ///
  /// Public because Settings has to be able to say what "the default" is, and
  /// because a move that lands exactly there should clear the override rather
  /// than pin the library to a path that happens to match today.
  static Future<String> defaultRootPath() async =>
      p.join(await _defaultRoot(), 'XPlay');

  /// Points the store at [path], which must already hold the library.
  ///
  /// Only the move in `LibraryRelocator` should call this: on its own it makes
  /// every path in the database resolve somewhere the files are not.
  Future<void> retarget(String path) async {
    _root = Directory(path);
    await _ensureDirectories();
    log.info(_tag, 'media root is now ${_root.path}');
  }

  static Future<String> _defaultRoot() async {
    if (Platform.isAndroid) {
      // App-private external storage: survives app updates, needs no runtime
      // permission, and is removed on uninstall like the user expects.
      final external = await getExternalStorageDirectory();
      if (external != null) return external.path;
      return (await getApplicationDocumentsDirectory()).path;
    }
    // Windows: %APPDATA%\XPlay rather than Documents, because this is app data
    // the user does not hand-edit.
    return (await getApplicationSupportDirectory()).path;
  }

  Future<void> _ensureDirectories() async {
    for (final dir in [_audioDir, _artworkDir, _tempDir]) {
      final directory = Directory(p.join(root.path, dir));
      if (!directory.existsSync()) {
        try {
          await directory.create(recursive: true);
        } on FileSystemException catch (error, stackTrace) {
          log.error(_tag, 'could not create ${directory.path}', error, stackTrace);
          throw StorageFailure.permissionDenied(path: directory.path);
        }
      }
    }
  }

  /// Absolute path for a path stored in the database.
  String absolutePath(String relativePath) =>
      p.join(root.path, relativePath);

  /// Whether the file behind [audio] is actually present.
  ///
  /// Called before playback: a row can outlive its file if the user cleared
  /// storage or moved the drive, and a clear error beats a silent failure.
  bool exists(LocalAudio audio) =>
      File(absolutePath(audio.relativePath)).existsSync();

  /// Builds the relative path a track's audio should be stored at.
  ///
  /// Names are `Artist - Title [shortid].ext`: readable in a file browser,
  /// collision-free thanks to the id, and safe on both platforms. Files are
  /// bucketed by first letter so no single directory holds ten thousand
  /// entries, which Windows Explorer handles poorly.
  String audioPathFor(Track track, String extension) {
    final bucket = _bucketFor(track.artist);
    final name = Ids.safeFileName(
      '${track.artist} - ${track.title} [${track.id.substring(0, 8)}]',
    );
    return p.join(_audioDir, bucket, '$name.$extension');
  }

  String artworkPathFor(Track track) {
    final name = Ids.safeFileName(track.id);
    return p.join(_artworkDir, '$name.jpg');
  }

  /// Where a playlist's own cover — the thumbnail it was imported with — goes.
  ///
  /// In a subdirectory of its own so a playlist id can never collide with a
  /// track id, and so clearing one kind of cover leaves the other alone.
  String playlistArtworkPathFor(Playlist playlist) {
    final name = Ids.safeFileName(playlist.id);
    return p.join(_artworkDir, 'playlists', '$name.jpg');
  }

  /// Where a download writes while in flight.
  ///
  /// Downloads land here first and are moved into place only once complete, so
  /// an interrupted download can never be mistaken for a playable file.
  String partialPathFor(String jobId) =>
      p.join(root.path, _tempDir, '$jobId.part');

  /// Moves a finished partial file to its final location.
  Future<void> commitPartial(String partialPath, String relativeTarget) async {
    final target = File(absolutePath(relativeTarget));
    try {
      await target.parent.create(recursive: true);
      final source = File(partialPath);
      try {
        await source.rename(target.path);
      } on FileSystemException {
        // rename fails across volumes; fall back to copy + delete.
        await source.copy(target.path);
        await source.delete();
      }
    } on FileSystemException catch (error, stackTrace) {
      throw _mapFileError(error, stackTrace, 'save the downloaded file');
    }
  }

  Future<void> writeBytes(String relativePath, List<int> bytes) async {
    final file = File(absolutePath(relativePath));
    try {
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes, flush: true);
    } on FileSystemException catch (error, stackTrace) {
      throw _mapFileError(error, stackTrace, 'write a file');
    }
  }

  /// Reads a file the library already stores, or null if it is not there.
  ///
  /// Null rather than a throw because every caller is copying a picture from
  /// one place in the library to another, and a cover that has gone missing is
  /// a reason to fall back, never a reason to fail.
  Future<List<int>?> readBytes(String relativePath) async {
    final file = File(absolutePath(relativePath));
    try {
      if (!file.existsSync()) return null;
      return await file.readAsBytes();
    } on FileSystemException catch (error) {
      log.warn(_tag, 'could not read $relativePath', error);
      return null;
    }
  }

  Future<void> deleteRelative(String? relativePath) async {
    if (relativePath == null) return;
    final file = File(absolutePath(relativePath));
    try {
      if (file.existsSync()) await file.delete();
    } on FileSystemException catch (error) {
      // A file we cannot delete is not worth failing a user action over.
      log.warn(_tag, 'could not delete $relativePath', error);
    }
  }

  /// Removes leftover partial files from a previous run.
  Future<int> cleanPartials() async {
    final dir = Directory(p.join(root.path, _tempDir));
    if (!dir.existsSync()) return 0;
    var removed = 0;
    await for (final entity in dir.list()) {
      if (entity is File) {
        try {
          await entity.delete();
          removed++;
        } on FileSystemException {
          // Still locked by a download that has not noticed cancellation yet.
        }
      }
    }
    if (removed > 0) log.info(_tag, 'cleaned $removed partial download(s)');
    return removed;
  }

  /// Deletes audio files that no row in the library points at any more.
  ///
  /// [referenced] is every `audio_path` the database holds, tombstones
  /// included, so a file is only removed once nothing at all claims it.
  ///
  /// This exists because rows can lose their file without being in a position
  /// to delete it: merging two rows for the same song keeps one file and
  /// leaves the other's behind, and a merge done inside a migration has no
  /// filesystem to reach for. Cheap — one directory walk — and it finds
  /// nothing on a library that has not had that happen.
  Future<int> pruneUnreferencedAudio(Set<String> referenced) async {
    final dir = Directory(p.join(root.path, _audioDir));
    if (!dir.existsSync()) return 0;

    // Paths are stored relative to the root and with whatever separator the
    // platform that wrote them used, so both are normalised before comparing.
    String key(String path) => p.normalize(path).replaceAll(r'\', '/');
    final keep = {for (final path in referenced) key(path)};

    var removed = 0;
    var bytes = 0;
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final relative = key(p.relative(entity.path, from: root.path));
      if (keep.contains(relative)) continue;
      try {
        bytes += await entity.length();
        await entity.delete();
        removed++;
      } on FileSystemException catch (error) {
        log.warn(_tag, 'could not remove orphaned $relative', error);
      }
    }
    if (removed > 0) {
      log.info(_tag, 'reclaimed $removed orphaned file(s), $bytes bytes');
    }
    return removed;
  }

  /// Total bytes used under the media root.
  Future<int> usedBytes() async {
    var total = 0;
    await for (final entity in root.list(recursive: true, followLinks: false)) {
      if (entity is File) {
        try {
          total += await entity.length();
        } on FileSystemException {
          // Vanished mid-walk; ignore.
        }
      }
    }
    return total;
  }

  /// First letter of the artist, uppercased, or `#` for anything else.
  static String _bucketFor(String artist) {
    final trimmed = artist.trim();
    if (trimmed.isEmpty) return '#';
    final first = trimmed[0].toUpperCase();
    return RegExp(r'[A-Z]').hasMatch(first) ? first : '#';
  }

  /// Translates an OS file error into a failure with a useful message.
  ///
  /// The errno values are what actually distinguishes "disk full" from
  /// "permission denied", and the user needs to be told which one it is.
  static XPlayFailure _mapFileError(
    FileSystemException error,
    StackTrace stackTrace,
    String operation,
  ) {
    final code = error.osError?.errorCode;
    // Windows ERROR_DISK_FULL (112) / ERROR_HANDLE_DISK_FULL (39); POSIX ENOSPC (28).
    if (code == 112 || code == 39 || code == 28) {
      return StorageFailure.diskFull(neededBytes: 0, availableBytes: 0);
    }
    // Windows ERROR_ACCESS_DENIED (5); POSIX EACCES (13) / EPERM (1).
    if (code == 5 || code == 13 || code == 1) {
      return StorageFailure.permissionDenied(path: error.path ?? 'unknown');
    }
    return StorageFailure.io(
      operation: operation,
      cause: error,
      stackTrace: stackTrace,
    );
  }
}
