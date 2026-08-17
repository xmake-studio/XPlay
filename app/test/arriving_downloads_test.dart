import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:xplay/core/ids.dart';
import 'package:xplay/domain/download_job.dart';
import 'package:xplay/sync/sync_service.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';

/// What happens to the audio when a library arrives from somewhere else.
///
/// Neither route carries a single byte of it: an archive is metadata in a zip
/// and a pull is metadata over a socket, both by design, because audio is large
/// and every song in it can be fetched again. So the songs land named and
/// silent, and something has to notice. Nothing did — an import of a thousand
/// tracks finished with a library of a thousand rows that would not play until
/// the user went and selected them all by hand.
///
/// These are the tests for that noticing, and for the three things it must not
/// do: fetch what is already here, overrule a cancel, or retry a download that
/// has already failed on every sync from now on.
void main() {
  group('importing an archive', () {
    test('starts downloading the songs it brought in', () async {
      final away = await newTestEnv();
      final home = await newTestEnv();
      // The rows are what this test is about, not the transfers. Paused, the
      // runner leaves them where the merge put them.
      home.downloads.pause();

      final one = away.addTrack(title: 'Nightcall', artist: 'Kavinsky');
      final two = away.addTrack(title: 'Midnight City', artist: 'M83');

      final report = home.services.archive.merge(
        away.services.archive.export(),
        what: 'away.zip',
      );

      expect(report.tracksQueued, 2);
      expect(home.stateOf(one.id), DownloadState.queued);
      expect(home.stateOf(two.id), DownloadState.queued);
    });

    test('leaves songs this device already has the file for alone', () async {
      final away = await newTestEnv();
      final home = await newTestEnv();
      home.downloads.pause();

      final id = Ids.uuid();
      away.addTrack(id: id, title: 'Nightcall', addedAt: DateTime.utc(2025));
      home.addTrack(
        id: id,
        title: 'Nightcall',
        addedAt: DateTime.utc(2024),
        downloaded: true,
      );

      final report = home.services.archive.merge(
        away.services.archive.export(),
        what: 'away.zip',
      );

      // The row was updated by the merge, but the audio is here: queuing it
      // would fetch a file this device is already holding.
      expect(report.tracksQueued, 0);
      expect(home.jobFor(id), isNull);
    });

    test('does not undo a download the user cancelled', () async {
      final away = await newTestEnv();
      final home = await newTestEnv();
      home.downloads.pause();

      final id = Ids.uuid();
      away.addTrack(id: id, title: 'Nightcall', addedAt: DateTime.utc(2025));
      final mine = home.addTrack(
        id: id,
        title: 'Nightcall',
        addedAt: DateTime.utc(2024),
      );
      home.seedQueuedJob(mine, state: DownloadState.cancelled);

      final report = home.services.archive.merge(
        away.services.archive.export(),
        what: 'away.zip',
      );

      // "Stop downloading this" is a decision about the song, not about the
      // moment, and an import is not an argument against it.
      expect(report.tracksQueued, 0);
      expect(home.stateOf(id), DownloadState.cancelled);
    });

    test('does not queue a song there is nowhere to fetch from', () async {
      final away = await newTestEnv();
      final home = await newTestEnv();
      home.downloads.pause();

      // A file on the other device's disk. Nothing here can download that, so a
      // job for it could only fail.
      away.addTrack(
        title: 'Home recording',
        source: const SourceRef(provider: 'local', id: 'music/take-3.flac'),
      );

      final report = home.services.archive.merge(
        away.services.archive.export(),
        what: 'away.zip',
      );

      expect(report.tracksAdded, 1);
      expect(report.tracksQueued, 0);
      expect(home.downloads.summary.total, 0);
    });

    test('does not queue anything for a tombstone', () async {
      final away = await newTestEnv();
      final home = await newTestEnv();
      home.downloads.pause();

      final id = Ids.uuid();
      away.addTrack(id: id, title: 'Nightcall', addedAt: DateTime.utc(2024));
      home.addTrack(id: id, title: 'Nightcall', addedAt: DateTime.utc(2024));
      await away.library.delete(id);

      final report = home.services.archive.merge(
        away.services.archive.export(),
        what: 'away.zip',
      );

      expect(report.tracksQueued, 0);
      expect(home.jobFor(id), isNull);
    });

    test('really downloads them, given a working source', () async {
      final away = await newTestEnv();
      final home = await newTestEnv();

      final track = away.addTrack(title: 'Nightcall');
      // The queue resolves a stream through the source registry; this is the
      // fake one saying it has this recording.
      home.offerStream(track.source!.baseId);

      home.services.archive.merge(
        away.services.archive.export(),
        what: 'away.zip',
      );

      // The end of the whole thing: an imported song that plays, with nobody
      // having pressed anything.
      await home.waitFor(
        () => home.library.track(track.id)?.isDownloaded ?? false,
        describe: 'the imported track to finish downloading',
      );
      expect(home.library.audioPath(home.library.track(track.id)!), isNotNull);
    });
  });

  group('a sync pull', () {
    test('starts downloading the songs the server sent', () async {
      final env = await newTestEnv();
      env.downloads.pause();

      final remote = _track(title: 'Nightcall');
      final sync = _syncAgainst(env, pages: [_page([remote])]);

      await sync.synchronise();

      expect(env.stateOf(remote.id), DownloadState.queued);
      expect(sync.status.queued, 1);
    });

    test('queues each page as it lands, not once at the end', () async {
      final env = await newTestEnv();
      env.downloads.pause();

      final first = _track(title: 'Nightcall');
      final second = _track(title: 'Midnight City');
      // What a first sync of a large library looks like: the server pages, and
      // the songs on page one have no reason to wait for page nine.
      final queuedAfterFirstPage = <int>[];
      final sync = _syncAgainst(
        env,
        pages: [
          _page([first], hasMore: true),
          _page([second]),
        ],
        onPage: (index) {
          if (index == 1) queuedAfterFirstPage.add(env.downloads.summary.total);
        },
      );

      await sync.synchronise();

      expect(queuedAfterFirstPage, [1]);
      expect(env.stateOf(first.id), DownloadState.queued);
      expect(env.stateOf(second.id), DownloadState.queued);
      expect(sync.status.queued, 2);
    });

    test('ignores a row it did not have to change', () async {
      final env = await newTestEnv();
      env.downloads.pause();

      // A song this device chose not to download, echoed back by the server
      // exactly as this device pushed it. A pull that queued this would be
      // deciding something the user already decided.
      final mine = env.addTrack(title: 'Nightcall');

      final sync = _syncAgainst(env, pages: [_page([mine])]);
      await sync.synchronise();

      expect(env.jobFor(mine.id), isNull);
      expect(sync.status.queued, 0);
    });

    test('skips tombstones', () async {
      final env = await newTestEnv();
      env.downloads.pause();

      final gone = _track(title: 'Nightcall').copyWith(deleted: true);
      final sync = _syncAgainst(env, pages: [_page([gone])]);

      await sync.synchronise();

      expect(env.jobFor(gone.id), isNull);
      expect(sync.status.queued, 0);
    });
  });
}

/// A track as it would arrive from the server: no audio, since none travels.
Track _track({required String title, String artist = 'Artist'}) {
  final id = Ids.uuid();
  final now = DateTime.now().toUtc();
  return Track(
    id: id,
    title: title,
    artist: artist,
    duration: const Duration(minutes: 3),
    source: SourceRef(provider: 'youtube', id: id),
    addedAt: now,
    updatedAt: now,
  );
}

String _page(List<Track> tracks, {bool hasMore = false}) => jsonEncode(
      SyncPull(
        cursor: Ids.uuid(),
        serverTime: DateTime.now().toUtc(),
        tracks: tracks,
        hasMore: hasMore,
      ).toJson(),
    );

/// A [SyncService] wired to [env]'s database and to a server that replies with
/// [pages] in order, one per request.
///
/// [onPage] is called with the index of the request about to be answered, which
/// is how a test observes what the previous page had already set in motion.
SyncService _syncAgainst(
  TestEnv env, {
  required List<String> pages,
  void Function(int index)? onPage,
}) {
  env.settings.update(
    (current) => current.copyWith(
      syncServerUrl: 'https://sync.invalid',
      syncToken: 'test-token',
    ),
  );

  var index = 0;
  final sync = SyncService(
    database: env.database,
    tracks: env.tracks,
    playlists: env.playlists,
    settings: env.settings,
    client: MockClient((_) async {
      final page = pages[index < pages.length ? index : pages.length - 1];
      onPage?.call(index);
      index++;
      return http.Response(
        page,
        200,
        headers: {'content-type': 'application/json'},
      );
    }),
  )..onTracksArrived = env.downloads.queueMissing;
  addTearDown(sync.dispose);
  return sync;
}
