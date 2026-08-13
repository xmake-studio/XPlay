import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:xplay/data/storage/library_relocator.dart';
import 'package:xplay/data/storage/media_store.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';

/// Moving the library is the one feature that can lose a user's music, so the
/// tests are about what is on disk afterwards rather than what was reported.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late TestEnv env;
  late Directory destination;

  /// Stands in for the OS's app-support directory, so the relocator can ask
  /// where "the default folder" is without a real platform behind it.
  late Directory appSupport;

  setUp(() async {
    appSupport = await Directory.systemTemp.createTemp('xplay_support_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => appSupport.path,
    );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        null,
      );
      if (appSupport.existsSync()) {
        try {
          appSupport.deleteSync(recursive: true);
        } on FileSystemException {
          // A temp directory; Windows can keep it if it insists.
        }
      }
    });

    env = await newTestEnv();
    destination = await Directory.systemTemp.createTemp('xplay_move_');
    addTearDown(() {
      if (destination.existsSync()) {
        try {
          destination.deleteSync(recursive: true);
        } on FileSystemException {
          // Windows sometimes still holds a handle; it is a temp directory.
        }
      }
    });
  });

  LibraryRelocator relocator() => LibraryRelocator(
        storage: env.storage,
        settings: env.settings,
        player: env.player,
        downloads: env.downloads,
      );

  /// The absolute path a track's audio *claims* to be at, whether or not it is.
  String claimedPath(Track track) =>
      env.storage.absolutePath(track.audio!.relativePath);

  group('LibraryRelocator', () {
    test('moves the audio across and leaves it playable', () async {
      final track = env.addTrack(downloaded: true);
      final before = File(claimedPath(track));
      expect(before.existsSync(), isTrue);

      final outcome = await relocator().moveTo(destination.path);

      expect(outcome, MoveOutcome.moved);
      expect(before.existsSync(), isFalse, reason: 'the old copy is gone');
      expect(env.storage.root.path, destination.path);
      // The row was never touched: the path is relative, and resolving it now
      // finds the file in its new home.
      expect(File(claimedPath(track)).existsSync(), isTrue);
      expect(env.library.audioPath(track), isNotNull);
    });

    test('keeps the folder structure, so buckets survive', () async {
      env.addTrack(
        downloaded: true,
        relativePath: p.join('audio', 'Q', 'deep', 'song.opus'),
      );

      await relocator().moveTo(destination.path);

      expect(
        File(p.join(destination.path, 'audio', 'Q', 'deep', 'song.opus'))
            .existsSync(),
        isTrue,
      );
    });

    test('records the new folder so the next start finds it', () async {
      env.addTrack(downloaded: true);

      await relocator().moveTo(destination.path);

      expect(env.settings.value.mediaRootOverride, destination.path);
    });

    test('leaves the database and anything else in the old folder', () async {
      // The database is open for the life of the process and lives beside the
      // library rather than inside it; moving it is how a move loses a library.
      final database = File(p.join(env.storage.root.path, 'library.db'))
        ..writeAsStringSync('not really a database');
      env.addTrack(downloaded: true);

      await relocator().moveTo(destination.path);

      expect(database.existsSync(), isTrue);
      expect(
        File(p.join(destination.path, 'library.db')).existsSync(),
        isFalse,
      );
    });

    test('empties the directories it moved out of', () async {
      env.addTrack(downloaded: true);
      final oldRoot = env.storage.root.path;

      await relocator().moveTo(destination.path);

      expect(Directory(p.join(oldRoot, 'audio')).existsSync(), isFalse);
    });

    test('refuses a folder inside the current library folder', () async {
      final inside = p.join(env.storage.root.path, 'nested');

      await expectLater(
        relocator().moveTo(inside),
        throwsA(
          isA<StorageFailure>()
              .having((f) => f.code, 'code', 'storage.bad_library_folder'),
        ),
      );
      expect(env.storage.root.path, isNot(inside));
    });

    test('refuses a folder that contains the current one', () async {
      final parent = p.dirname(env.storage.root.path);

      await expectLater(
        relocator().moveTo(parent),
        throwsA(isA<StorageFailure>()),
      );
    });

    test('moving to where it already is does nothing', () async {
      final track = env.addTrack(downloaded: true);
      final root = env.storage.root.path;

      final outcome = await relocator().moveTo(root);

      expect(outcome, MoveOutcome.alreadyThere);
      expect(env.storage.root.path, root);
      expect(File(claimedPath(track)).existsSync(), isTrue);
    });

    test('puts everything back when a file cannot be moved', () async {
      final first = env.addTrack(
        title: 'Fine',
        downloaded: true,
        relativePath: p.join('audio', 'A', 'fine.opus'),
      );
      final blocked = env.addTrack(
        title: 'Blocked',
        downloaded: true,
        relativePath: p.join('audio', 'A', 'blocked.opus'),
      );
      // A directory sitting exactly where a file has to land: neither rename
      // nor copy can win, which is what a full disk or a revoked permission
      // looks like from here.
      Directory(p.join(destination.path, 'audio', 'A', 'blocked.opus'))
          .createSync(recursive: true);

      await expectLater(
        relocator().moveTo(destination.path),
        throwsA(
          isA<StorageFailure>()
              .having((f) => f.code, 'code', 'storage.move_failed'),
        ),
      );

      // The library is exactly as it was: same root, both files readable.
      expect(env.storage.root.path, isNot(destination.path));
      expect(File(claimedPath(first)).existsSync(), isTrue);
      expect(File(claimedPath(blocked)).existsSync(), isTrue);
      expect(env.settings.value.mediaRootOverride, isNot(destination.path));
    });

    test('cancelling mid-move puts back what had already gone', () async {
      final tracks = [
        for (var i = 0; i < 8; i++)
          env.addTrack(
            title: 'Song $i',
            downloaded: true,
            relativePath: p.join('audio', 'A', 'song$i.opus'),
          ),
      ];

      final mover = relocator();
      // Cancellation is checked between files, so asking for it as soon as the
      // first one is under way exercises the half-finished case.
      mover.addListener(() {
        if (mover.progress?.stage == MoveStage.moving) mover.cancel();
      });

      final outcome = await mover.moveTo(destination.path);

      expect(outcome, MoveOutcome.cancelled);
      expect(env.storage.root.path, isNot(destination.path));
      for (final track in tracks) {
        expect(
          File(claimedPath(track)).existsSync(),
          isTrue,
          reason: '${track.title} came back',
        );
      }
    });

    test('reports progress in bytes as it goes', () async {
      for (var i = 0; i < 4; i++) {
        env.addTrack(
          downloaded: true,
          relativePath: p.join('audio', 'A', 'song$i.opus'),
        );
      }

      final mover = relocator();
      final seen = <MoveProgress>[];
      mover.addListener(() {
        final progress = mover.progress;
        if (progress != null) seen.add(progress);
      });

      await mover.moveTo(destination.path);

      expect(seen.any((p) => p.stage == MoveStage.measuring), isTrue);
      expect(seen.last.bytesTotal, 4 * 1024);
      expect(seen.last.filesDone, 4);
      expect(seen.last.fraction, 1.0);
      expect(mover.isMoving, isFalse);
    });

    test('the download queue is paused for the duration', () async {
      env.addTrack(downloaded: true);
      var pausedDuringMove = false;

      final mover = relocator();
      mover.addListener(() {
        if (mover.progress != null && env.downloads.isPaused) {
          pausedDuringMove = true;
        }
      });

      await mover.moveTo(destination.path);

      expect(pausedDuringMove, isTrue);
    });

    test('the playing file is released and reopened where it landed', () async {
      final track = env.addTrack(downloaded: true);
      await env.player.playTrack(track);
      expect(env.engine.loaded, hasLength(1));

      await relocator().moveTo(destination.path);

      expect(env.engine.stopCalls, greaterThan(0));
      expect(env.engine.loaded.last, startsWith(destination.path));
    });

    test('landing on the default folder clears the override', () async {
      // The default root is where a fresh install puts things; a library that
      // ends up there should not be pinned to that path by an override.
      final defaultRoot = await MediaStore.defaultRootPath();
      env.addTrack(downloaded: true);

      await relocator().moveTo(defaultRoot);

      expect(env.settings.value.mediaRootOverride, isNull);
    });
  });
}
