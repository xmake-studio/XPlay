import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:xplay_core/xplay_core.dart';

import '../../core/app_log.dart';
import '../../downloads/download_manager.dart';
import '../../playback/player_controller.dart';
import '../settings/settings_controller.dart';
import 'media_store.dart';

/// What the move is doing right now.
enum MoveStage {
  /// Working out how much there is to move.
  measuring,

  /// Shifting files across.
  moving,

  /// Tidying the old folder and pointing the app at the new one.
  finishing,
}

/// A snapshot of a move in flight, for the progress dialog to draw.
@immutable
class MoveProgress {
  const MoveProgress({
    required this.stage,
    required this.destination,
    this.filesTotal = 0,
    this.filesDone = 0,
    this.bytesTotal = 0,
    this.bytesDone = 0,
    this.currentFile,
  });

  final MoveStage stage;
  final String destination;
  final int filesTotal;
  final int filesDone;
  final int bytesTotal;
  final int bytesDone;

  /// Name of the file being moved, without its directory.
  final String? currentFile;

  /// Fraction complete, or null while that is not yet known.
  ///
  /// Measured in bytes rather than files: a library is a few large files and a
  /// great many small ones, and a file-counting bar spends its last third
  /// standing still on the album art.
  double? get fraction {
    if (stage == MoveStage.measuring || bytesTotal <= 0) return null;
    return (bytesDone / bytesTotal).clamp(0.0, 1.0);
  }

  MoveProgress copyWith({
    MoveStage? stage,
    int? filesTotal,
    int? filesDone,
    int? bytesTotal,
    int? bytesDone,
    String? currentFile,
  }) =>
      MoveProgress(
        stage: stage ?? this.stage,
        destination: destination,
        filesTotal: filesTotal ?? this.filesTotal,
        filesDone: filesDone ?? this.filesDone,
        bytesTotal: bytesTotal ?? this.bytesTotal,
        bytesDone: bytesDone ?? this.bytesDone,
        currentFile: currentFile ?? this.currentFile,
      );
}

/// How a finished move ended.
enum MoveOutcome { moved, cancelled, alreadyThere }

/// Moves the library folder somewhere else, files and all.
///
/// The alternative — telling the user to copy the folder in Explorer and then
/// pointing Settings at it — is three steps, two of which are silent about
/// getting it wrong, and the app is the only party that knows which files are
/// actually its own. So it does the move itself, and the parts that make that
/// safe are the point of this class:
///
///  * Nothing is deleted until its copy exists somewhere else. Files are moved
///    one at a time, by rename where the drive allows it and by copy-then-
///    delete across volumes.
///  * A failure part-way puts back everything already moved, so a disk that
///    fills up or a drive that is unplugged mid-move leaves a working library
///    rather than half of one in each place.
///  * The database is never moved. It lives in the app's own folder, is open
///    for the life of the process, and holds every path *relative* to the root
///    — which is what makes the whole exercise possible.
///  * Playback and the download queue are stopped for the duration. Windows
///    will not rename a file that something has open, and one locked file
///    would otherwise undo the entire move.
class LibraryRelocator extends ChangeNotifier {
  LibraryRelocator({
    required MediaStore storage,
    required SettingsController settings,
    PlayerController? player,
    DownloadManager? downloads,
  })  : _storage = storage,
        _settings = settings,
        _player = player,
        _downloads = downloads;

  final MediaStore _storage;
  final SettingsController _settings;
  final PlayerController? _player;
  final DownloadManager? _downloads;

  static const String _tag = 'storage';

  MoveProgress? _progress;
  bool _cancelRequested = false;

  /// The move in flight, or null when nothing is moving.
  MoveProgress? get progress => _progress;

  bool get isMoving => _progress != null;

  /// Asks the current move to stop at the next file boundary.
  ///
  /// The files already moved are put back, so cancelling is safe at any point
  /// rather than merely early.
  void cancel() {
    if (_progress == null) return;
    _cancelRequested = true;
  }

  /// Moves the library into [destination] and points the app at it.
  ///
  /// Returns when the app is reading from the new folder. Throws
  /// [StorageFailure] if the folder is unusable or the move had to be undone.
  Future<MoveOutcome> moveTo(String destination) async {
    if (_progress != null) {
      throw StateError('a library move is already running');
    }

    final target = Directory(p.normalize(p.absolute(destination)));
    final source = Directory(p.normalize(p.absolute(_storage.root.path)));
    if (p.equals(source.path, target.path)) return MoveOutcome.alreadyThere;
    _validate(source: source, target: target);

    _cancelRequested = false;
    _progress = MoveProgress(
      stage: MoveStage.measuring,
      destination: target.path,
    );
    notifyListeners();

    // Both of these hold files open, and a file that is open is a file that
    // cannot be moved. The queue is paused rather than cancelled: pausing puts
    // its rows back where `resume` can pick them up again.
    final wasPaused = _downloads?.isPaused ?? true;
    _downloads?.pause();
    final resumePlayback = await _player?.suspendForFileMove();

    try {
      await _storage.cleanPartials();
      final files = await _measure(source);
      final outcome =
          await _transfer(source: source, target: target, files: files);
      if (outcome == MoveOutcome.moved) {
        await _finish(source: source, target: target);
      }
      return outcome;
    } finally {
      _progress = null;
      _cancelRequested = false;
      notifyListeners();
      // Restored in the reverse order they were stopped, and after the root
      // has been retargeted: the player reopens by relative path and would
      // otherwise reopen the file it just let go of, in the old folder.
      await resumePlayback?.call();
      if (!wasPaused) _downloads?.resume();
    }
  }

  /// Rejects the folders that cannot work, before anything has been moved.
  void _validate({required Directory source, required Directory target}) {
    if (p.isWithin(source.path, target.path)) {
      throw StorageFailure.badLibraryFolder(
        reason: 'It is inside the current library folder, which would mean '
            'moving the library into itself.',
      );
    }
    if (p.isWithin(target.path, source.path)) {
      // Moving up into a parent is fine in principle, but `audio` and
      // `artwork` would then exist both above and below, and the old root
      // ends up nested inside the new one for good.
      throw StorageFailure.badLibraryFolder(
        reason: 'It contains the current library folder. Pick a folder '
            'outside it, or a new folder of its own.',
      );
    }

    try {
      if (!target.existsSync()) target.createSync(recursive: true);
      // Proof rather than a guess: a network share or a read-only drive
      // answers "yes, it exists" and then refuses every write.
      final probe = File(p.join(target.path, '.xplay-write-test'));
      probe.writeAsStringSync('');
      probe.deleteSync();
    } on FileSystemException catch (error, stackTrace) {
      log.error(_tag, 'cannot write to ${target.path}', error, stackTrace);
      throw StorageFailure.permissionDenied(path: target.path);
    }
  }

  /// Lists what will move, with sizes, so the bar can mean something.
  Future<List<_Movable>> _measure(Directory source) async {
    final files = <_Movable>[];
    var bytes = 0;
    for (final name in MediaStore.movableDirectories) {
      final directory = Directory(p.join(source.path, name));
      if (!directory.existsSync()) continue;
      await for (final entity
          in directory.list(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        int size;
        try {
          size = await entity.length();
        } on FileSystemException {
          continue; // Vanished mid-walk; nothing to move.
        }
        files.add(
          _Movable(
            relativePath: p.relative(entity.path, from: source.path),
            bytes: size,
          ),
        );
        bytes += size;
      }
    }
    _emit(
      _progress!.copyWith(
        stage: MoveStage.moving,
        filesTotal: files.length,
        bytesTotal: bytes,
      ),
    );
    return files;
  }

  /// Moves every file, undoing the lot if any single one fails.
  Future<MoveOutcome> _transfer({
    required Directory source,
    required Directory target,
    required List<_Movable> files,
  }) async {
    final moved = <_Movable>[];
    var filesDone = 0;
    var bytesDone = 0;

    for (final file in files) {
      if (_cancelRequested) {
        log.info(_tag, 'library move cancelled; putting files back');
        await _rollback(moved, source: source, target: target);
        return MoveOutcome.cancelled;
      }

      _emit(
        _progress!.copyWith(
          filesDone: filesDone,
          bytesDone: bytesDone,
          currentFile: p.basename(file.relativePath),
        ),
      );

      try {
        await _moveOne(
          from: p.join(source.path, file.relativePath),
          to: p.join(target.path, file.relativePath),
        );
      } on FileSystemException catch (error, stackTrace) {
        log.error(_tag, 'move failed at ${file.relativePath}', error, stackTrace);
        await _rollback(moved, source: source, target: target);
        throw StorageFailure.moveFailed(
          path: source.path,
          cause: error,
          stackTrace: stackTrace,
        );
      }

      moved.add(file);
      filesDone++;
      bytesDone += file.bytes;
    }

    _emit(
      _progress!.copyWith(
        stage: MoveStage.finishing,
        filesDone: filesDone,
        bytesDone: bytesDone,
      ),
    );
    return MoveOutcome.moved;
  }

  static Future<void> _moveOne({required String from, required String to}) async {
    final file = File(from);
    await Directory(p.dirname(to)).create(recursive: true);
    try {
      await file.rename(to);
    } on FileSystemException {
      // Rename only works within a volume, and moving to another drive is the
      // main reason anyone does this at all.
      await file.copy(to);
      await file.delete();
    }
  }

  /// Puts back everything this move had already shifted.
  ///
  /// Errors here are logged and not thrown: something has already gone wrong,
  /// and the useful thing is to restore as much as possible and report the
  /// original problem rather than a second one on top of it.
  Future<void> _rollback(
    List<_Movable> moved, {
    required Directory source,
    required Directory target,
  }) async {
    for (final file in moved.reversed) {
      try {
        await _moveOne(
          from: p.join(target.path, file.relativePath),
          to: p.join(source.path, file.relativePath),
        );
      } on FileSystemException catch (error) {
        log.error(_tag, 'could not restore ${file.relativePath}', error);
      }
    }
    await _pruneEmptyDirectories(target);
  }

  /// Switches the app over to the new folder and clears out the old one.
  Future<void> _finish({
    required Directory source,
    required Directory target,
  }) async {
    // A move that lands exactly on the default folder clears the override
    // rather than recording it, so a library sitting in the default place is
    // not pinned to a path that only happens to be the default today.
    String? override = target.path;
    try {
      if (p.equals(target.path, await MediaStore.defaultRootPath())) {
        override = null;
      }
    } on Object catch (error) {
      // Not knowing where the default is costs nothing here — the explicit
      // path is right either way — and the files have already moved, so this
      // is far too late to fail the move over.
      log.warn(_tag, 'could not resolve the default library folder', error);
    }

    _settings.update((current) => current.copyWith(mediaRootOverride: override));
    // Written now rather than in four hundred milliseconds' time: the files
    // are already at the new location, and a crash in between would leave the
    // app looking for them at the old one.
    _settings.flush();

    await _storage.retarget(target.path);
    await _pruneEmptyDirectories(source);
    log.info(_tag, 'library moved to ${target.path}');
  }

  /// Removes the directories the move emptied, deepest first.
  ///
  /// Only ever the library's own subdirectories, and only when empty, so
  /// anything the user keeps in the same folder is left alone.
  static Future<void> _pruneEmptyDirectories(Directory root) async {
    for (final name in MediaStore.movableDirectories) {
      final directory = Directory(p.join(root.path, name));
      if (!directory.existsSync()) continue;
      final children = await directory
          .list(recursive: true, followLinks: false)
          .toList();
      for (final entity in children.reversed) {
        if (entity is! Directory) continue;
        try {
          if (await entity.list().isEmpty) await entity.delete();
        } on FileSystemException {
          // Something else is in it, or holding it. Leaving it is harmless.
        }
      }
      try {
        if (await directory.list().isEmpty) await directory.delete();
      } on FileSystemException {
        // As above.
      }
    }
  }

  void _emit(MoveProgress progress) {
    _progress = progress;
    notifyListeners();
  }
}

/// One file to move, and what it costs.
@immutable
class _Movable {
  const _Movable({required this.relativePath, required this.bytes});

  final String relativePath;
  final int bytes;
}
