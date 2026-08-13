import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';

/// Library reads, writes, deletion and ordering, against a real database.
void main() {
  group('sorting', () {
    /// The same fixture set every ordering test works from.
    ///
    /// Deliberately full of ties and nulls, and the insertion order is *not*
    /// the alphabetical order: a tie is where two orderings drift apart, and a
    /// comparator with no tie-break silently falls back to insertion order
    /// while SQL falls back to whatever the query planner feels like.
    List<Track> seed(TestEnv env) {
      final base = DateTime.utc(2026, 1, 1);
      return [
        env.addTrack(
          title: 'apple',
          artist: 'Zed',
          album: 'Beta',
          trackNumber: 2,
          duration: const Duration(minutes: 5),
          playCount: 5,
          addedAt: base.add(const Duration(days: 1)),
          lastPlayedAt: DateTime.utc(2026, 2, 1),
        ),
        env.addTrack(
          title: 'Banana',
          artist: 'alice',
          album: 'Alpha',
          trackNumber: 1,
          duration: const Duration(minutes: 5),
          playCount: 5,
          addedAt: base.add(const Duration(days: 1)),
          lastPlayedAt: DateTime.utc(2026, 2, 1),
        ),
        env.addTrack(
          title: 'cherry',
          artist: 'Alice',
          album: null,
          duration: const Duration(minutes: 9),
          playCount: 9,
          addedAt: base.add(const Duration(days: 2)),
          lastPlayedAt: DateTime.utc(2026, 3, 1),
        ),
        env.addTrack(
          title: 'Apple pie',
          artist: 'bob',
          album: 'Beta',
          trackNumber: 1,
          duration: const Duration(minutes: 2),
          playCount: 5,
          addedAt: base,
        ),
      ];
    }

    for (final sort in TrackSort.values) {
      test('${sort.name}: SQL matches the in-memory reference', () async {
        final env = await newTestEnv();
        final tracks = seed(env);
        final query = LibraryQuery(sort: sort);

        // LibraryQuery.matches/apply is documented as the reference
        // implementation; the SQL builder has to agree with it exactly.
        final fromSql = env.library.search(query).map((t) => t.id).toList();
        final fromDart = query.apply(tracks).map((t) => t.id).toList();

        expect(fromSql, fromDart, reason: 'ordering for ${sort.label}');
      });
    }

    test('recently played puts never-played tracks last', () async {
      final env = await newTestEnv();
      seed(env);
      final ordered = env.library
          .search(const LibraryQuery(sort: TrackSort.recentlyPlayed));
      expect(ordered.first.title, 'cherry');
      expect(ordered.last.lastPlayedAt, isNull);
    });

    test('title sort ignores case', () async {
      final env = await newTestEnv();
      seed(env);
      final titles = env.library
          .search(const LibraryQuery(sort: TrackSort.titleAsc))
          .map((t) => t.title)
          .toList();
      expect(titles, ['apple', 'Apple pie', 'Banana', 'cherry']);
    });
  });

  group('filtering', () {
    test('downloaded-only hides tracks with no file', () async {
      final env = await newTestEnv();
      env.addTrack(title: 'Local', downloaded: true);
      env.addTrack(title: 'Remote');

      final found =
          env.library.search(const LibraryQuery(downloadedOnly: true));
      expect(found.map((t) => t.title), ['Local']);
    });

    test('starred-only hides everything else', () async {
      final env = await newTestEnv();
      env.addTrack(title: 'Loved', favorite: true);
      env.addTrack(title: 'Meh');

      final found =
          env.library.search(const LibraryQuery(favouritesOnly: true));
      expect(found.map((t) => t.title), ['Loved']);
    });

    test('genres are OR-ed within the facet and AND-ed across facets',
        () async {
      final env = await newTestEnv();
      env.addTrack(title: 'A', genres: {'Rock'}, moods: {'Chill'});
      env.addTrack(title: 'B', genres: {'Jazz'}, moods: {'Dark'});
      env.addTrack(title: 'C', genres: {'Rock'}, moods: {'Dark'});

      final byGenre = env.library.search(
        const LibraryQuery(genres: {'Rock', 'Jazz'}),
      );
      expect(byGenre.length, 3);

      final both = env.library.search(
        const LibraryQuery(genres: {'Rock'}, moods: {'Dark'}),
      );
      expect(both.map((t) => t.title), ['C']);
    });

    test('facet matching ignores case', () async {
      final env = await newTestEnv();
      env.addTrack(title: 'A', genres: {'Drum & Bass'});
      expect(
        env.library.search(const LibraryQuery(genres: {'drum & bass'})).length,
        1,
      );
    });

    test('text search covers title, artist and album', () async {
      final env = await newTestEnv();
      env.addTrack(title: 'Nightcall', artist: 'Kavinsky', album: 'OutRun');
      env.addTrack(title: 'Roadgame', artist: 'Kavinsky', album: 'OutRun');
      env.addTrack(title: 'Something else', artist: 'Nobody');

      expect(env.library.search(const LibraryQuery(text: 'kavinsky')).length, 2);
      expect(env.library.search(const LibraryQuery(text: 'outrun')).length, 2);
      expect(env.library.search(const LibraryQuery(text: 'night')).length, 1);
    });

    test('wildcards typed by the user are searched literally', () async {
      final env = await newTestEnv();
      env.addTrack(title: '100% Pure Love');
      env.addTrack(title: 'Ordinary Song');

      // Without LIKE escaping, '%' would match every row.
      expect(
        env.library.search(const LibraryQuery(text: '%')).map((t) => t.title),
        ['100% Pure Love'],
      );
      expect(env.library.search(const LibraryQuery(text: '_')).length, 0);
    });

    test('deleted tracks disappear from every view', () async {
      final env = await newTestEnv();
      final track = env.addTrack(title: 'Gone', genres: {'Rock'});
      await env.library.delete(track.id);

      expect(env.library.search(LibraryQuery.all), isEmpty);
      expect(env.library.genres(), isEmpty);
      expect(env.library.stats().trackCount, 0);
      expect(env.library.trackBySource(track.source!), isNull);
    });
  });

  group('deleting a track', () {
    test('removes the audio file and leaves a tombstone', () async {
      final env = await newTestEnv();
      final track = env.addTrack(downloaded: true);
      final path = env.storage.absolutePath(track.audio!.relativePath);
      expect(File(path).existsSync(), isTrue);

      await env.library.delete(track.id);

      expect(File(path).existsSync(), isFalse);
      expect(env.library.track(track.id)!.deleted, isTrue,
          reason: 'the tombstone is what carries the delete to other devices');
    });

    test('keeps a shared recording while other chapters still use it',
        () async {
      final env = await newTestEnv();
      const shared = 'audio/M/mix.opus';
      final first = env.addTrack(
        title: 'Chapter 1',
        downloaded: true,
        relativePath: shared,
        source: const SourceRef(provider: 'youtube', id: 'mix#0'),
      );
      final second = env.addTrack(
        title: 'Chapter 2',
        downloaded: true,
        relativePath: shared,
        source: const SourceRef(provider: 'youtube', id: 'mix#120'),
      );
      final path = env.storage.absolutePath(shared);

      await env.library.delete(first.id);
      expect(File(path).existsSync(), isTrue,
          reason: 'chapter 2 still points at this file');

      await env.library.delete(second.id);
      expect(File(path).existsSync(), isFalse,
          reason: 'the last user is gone, so the file goes too');
    });

    test('drops the track from playlists it belonged to', () async {
      final env = await newTestEnv();
      final keep = env.addTrack(title: 'Keep');
      final drop = env.addTrack(title: 'Drop');
      final playlist = env.library.createPlaylist(
        name: 'Mix',
        trackIds: [keep.id, drop.id],
      );

      await env.library.delete(drop.id);

      expect(
        env.library.playlistTracks(playlist.id).map((t) => t.title),
        ['Keep'],
        reason: 'a deleted track must not linger in a playlist view',
      );
    });

    test('the playlist stops counting it, straight away', () async {
      // The list of tracks filtered tombstones out when it read them, but the
      // caption in the sidebar counts `trackIds` — so a playlist showed nine
      // songs under a "10 tracks" heading until the next launch, when startup
      // housekeeping happened to prune the dangling row.
      final env = await newTestEnv();
      final keep = env.addTrack(title: 'Keep');
      final drop = env.addTrack(title: 'Drop');
      final playlist = env.library.createPlaylist(
        name: 'Mix',
        trackIds: [keep.id, drop.id],
      );
      expect(env.library.playlist(playlist.id)!.length, 2);

      await env.library.delete(drop.id);

      expect(env.library.playlist(playlist.id)!.length, 1);
      expect(
        env.library.playlists().single.length,
        1,
        reason: 'the sidebar reads the count from this list',
      );
    });

    test('deleting something that is not there is a no-op', () async {
      final env = await newTestEnv();
      await env.library.delete('no-such-id');
      expect(env.library.stats().trackCount, 0);
    });
  });

  group('removing only the download', () {
    test('clears the file but keeps the library entry', () async {
      final env = await newTestEnv();
      final track = env.addTrack(title: 'Keeper', downloaded: true);
      final path = env.storage.absolutePath(track.audio!.relativePath);

      await env.library.removeDownload(track.id);

      final after = env.library.track(track.id)!;
      expect(after.audio, isNull);
      expect(after.deleted, isFalse);
      expect(after.title, 'Keeper');
      expect(File(path).existsSync(), isFalse);
      expect(env.library.search(LibraryQuery.all).length, 1);
    });

    test('keeps a file that other chapters still share', () async {
      final env = await newTestEnv();
      const shared = 'audio/M/mix.opus';
      final first = env.addTrack(
        downloaded: true,
        relativePath: shared,
        source: const SourceRef(provider: 'youtube', id: 'mix#0'),
      );
      env.addTrack(
        downloaded: true,
        relativePath: shared,
        source: const SourceRef(provider: 'youtube', id: 'mix#120'),
      );

      await env.library.removeDownload(first.id);

      expect(env.library.track(first.id)!.audio, isNull);
      expect(File(env.storage.absolutePath(shared)).existsSync(), isTrue);
    });

    test('a re-download is possible afterwards', () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        downloaded: true,
        source: const SourceRef(provider: 'youtube', id: 'again'),
      );
      await env.library.removeDownload(track.id);
      env.offerStream('again');

      env.downloads.enqueue(env.library.track(track.id)!);
      await env.waitForIdle();

      expect(env.library.track(track.id)!.audio, isNotNull);
    });
  });

  group('storage accounting', () {
    test('counts a shared recording once, not once per chapter', () async {
      final env = await newTestEnv();
      const shared = 'audio/M/mix.opus';
      for (var i = 0; i < 4; i++) {
        env.addTrack(
          downloaded: true,
          relativePath: shared,
          source: SourceRef(provider: 'youtube', id: 'mix#${i * 60}'),
        );
      }

      expect(env.library.stats().audioBytes, 1024);
      expect(env.library.stats().downloadedCount, 4);
    });
  });

  group('missing files', () {
    test('audioPath reports nothing when the file went away', () async {
      final env = await newTestEnv();
      final track = env.addTrack(downloaded: true);
      File(env.storage.absolutePath(track.audio!.relativePath)).deleteSync();

      expect(env.library.audioPath(track), isNull,
          reason: 'a stale row must not hand out a path to a missing file');
    });
  });

  group('importing the same thing twice', () {
    test('addOrGet returns the existing entry for a known source', () async {
      final env = await newTestEnv();
      const source = SourceRef(provider: 'youtube', id: 'dupe');
      final first = env.addTrack(title: 'First', source: source);

      final second = env.library.addOrGet(
        env.library.create(
          title: 'Second',
          artist: 'Someone',
          duration: const Duration(minutes: 1),
          source: source,
        ),
      );

      expect(second.id, first.id);
      expect(env.library.search(LibraryQuery.all).length, 1);
    });

    test('a deleted track can be imported again', () async {
      final env = await newTestEnv();
      const source = SourceRef(provider: 'youtube', id: 'revive');
      final first = env.addTrack(source: source);
      await env.library.delete(first.id);

      final again = env.library.addOrGet(
        env.library.create(
          title: 'Back again',
          artist: 'Someone',
          duration: const Duration(minutes: 1),
          source: source,
        ),
      );

      expect(again.id, isNot(first.id));
      expect(
        env.library.search(LibraryQuery.all).map((t) => t.title),
        ['Back again'],
      );
    });
  });

  group('playlists', () {
    test('adding tracks appends them and refuses repeats', () async {
      final env = await newTestEnv();
      final one = env.addTrack(title: 'One');
      final two = env.addTrack(title: 'Two');
      final playlist = env.library.createPlaylist(name: 'Evening');

      expect(env.library.addToPlaylist(playlist.id, [one.id, two.id]), 2);
      expect(
        env.library.addToPlaylist(playlist.id, [one.id]),
        0,
        reason: 'a bulk add is never how someone means to create a duplicate',
      );
      expect(
        env.library.playlistTracks(playlist.id).map((t) => t.title),
        ['One', 'Two'],
      );
    });

    test('adding reports how many actually landed', () async {
      final env = await newTestEnv();
      final one = env.addTrack(title: 'One');
      final two = env.addTrack(title: 'Two');
      final playlist =
          env.library.createPlaylist(name: 'Evening', trackIds: [one.id]);

      expect(
        env.library.addToPlaylist(playlist.id, [one.id, two.id]),
        1,
        reason: '"added 2" would be a lie when one was already there',
      );
    });

    test('an id that is not a track is not added', () async {
      final env = await newTestEnv();
      final playlist = env.library.createPlaylist(name: 'Evening');
      expect(env.library.addToPlaylist(playlist.id, ['no-such-track']), 0);
      expect(env.library.playlist(playlist.id)!.trackIds, isEmpty);
    });

    test('removing takes the track out of the playlist, not the library',
        () async {
      final env = await newTestEnv();
      final one = env.addTrack(title: 'One');
      final two = env.addTrack(title: 'Two');
      final playlist = env.library
          .createPlaylist(name: 'Evening', trackIds: [one.id, two.id]);

      expect(env.library.removeFromPlaylist(playlist.id, [one.id]), 1);

      expect(
        env.library.playlistTracks(playlist.id).map((t) => t.title),
        ['Two'],
      );
      expect(
        env.library.track(one.id)?.deleted,
        isFalse,
        reason: 'taking a song out of a playlist must not delete it',
      );
    });

    test('deleting with its tracks empties both the playlist and the library',
        () async {
      final env = await newTestEnv();
      final one = env.addTrack(title: 'One');
      final two = env.addTrack(title: 'Two');
      final other = env.addTrack(title: 'Other');
      final playlist = env.library
          .createPlaylist(name: 'Evening', trackIds: [one.id, two.id]);
      final keep =
          env.library.createPlaylist(name: 'Keep', trackIds: [two.id, other.id]);

      await env.library.deletePlaylistWithTracks(playlist.id);

      expect(env.library.playlist(playlist.id)!.deleted, isTrue);
      expect(env.library.track(one.id)!.deleted, isTrue);
      expect(env.library.track(two.id)!.deleted, isTrue);
      expect(
        env.library.track(other.id)!.deleted,
        isFalse,
        reason: 'a track that was never in the playlist is untouched',
      );
      expect(
        env.library.playlistTracks(keep.id).map((t) => t.title),
        ['Other'],
        reason: 'a shared track leaves the playlists that also held it',
      );
    });

    test('deleting with its tracks refuses Liked Songs', () async {
      final env = await newTestEnv();
      final track = env.addTrack(title: 'One');
      env.library.setFavorite(track.id, favorite: true);

      await env.library.deletePlaylistWithTracks(Playlist.likedId);

      expect(env.library.track(track.id)!.deleted, isFalse);
      expect(env.library.likedSongs()!.trackIds, [track.id]);
    });

    test('reordering moves one entry and keeps the rest in order', () async {
      final env = await newTestEnv();
      final tracks = [
        for (final title in ['A', 'B', 'C'])
          env.addTrack(title: title),
      ];
      final playlist = env.library.createPlaylist(
        name: 'Evening',
        trackIds: [for (final track in tracks) track.id],
      );

      env.library.reorderPlaylist(playlist.id, 0, 2);

      expect(
        env.library.playlistTracks(playlist.id).map((t) => t.title),
        ['B', 'C', 'A'],
      );
    });

    test('playlists sort by the one played most recently', () async {
      final env = await newTestEnv();
      final zephyr = env.library.createPlaylist(name: 'Zephyr');
      final anvil = env.library.createPlaylist(name: 'Anvil');
      final marigold = env.library.createPlaylist(name: 'Marigold');

      // Later than every creation time, so the played ones lead regardless of
      // when the three above happened to be made.
      final now = DateTime.now().toUtc();
      env.library
          .markPlaylistPlayed(anvil.id, at: now.add(const Duration(hours: 1)));
      env.library
          .markPlaylistPlayed(zephyr.id, at: now.add(const Duration(hours: 2)));

      expect(
        env.library.playlists().map((p) => p.name),
        ['Zephyr', 'Anvil', 'Marigold'],
        reason: 'played ones first, newest first; never played sorts last',
      );

      env.library.markPlaylistPlayed(
        marigold.id,
        at: now.add(const Duration(hours: 3)),
      );
      expect(
        env.library.playlists().map((p) => p.name),
        ['Marigold', 'Zephyr', 'Anvil'],
      );

      // And the order survives an unrelated edit to one of them.
      env.library.renamePlaylist(marigold.id, 'Sunflower');
      expect(
        env.library.playlists().map((p) => p.name),
        ['Sunflower', 'Zephyr', 'Anvil'],
      );
    });

    test('renaming keeps the membership', () async {
      final env = await newTestEnv();
      final track = env.addTrack(title: 'One');
      final playlist =
          env.library.createPlaylist(name: 'Old', trackIds: [track.id]);

      env.library.renamePlaylist(playlist.id, 'New');

      expect(env.library.playlist(playlist.id)!.name, 'New');
      expect(env.library.playlistTracks(playlist.id).length, 1);
    });

    test('an empty rename is ignored rather than blanking the name', () async {
      final env = await newTestEnv();
      final playlist = env.library.createPlaylist(name: 'Keep me');
      env.library.renamePlaylist(playlist.id, '   ');
      expect(env.library.playlist(playlist.id)!.name, 'Keep me');
    });

    test('deleting a playlist leaves its tracks alone', () async {
      final env = await newTestEnv();
      final track = env.addTrack(title: 'One');
      final playlist =
          env.library.createPlaylist(name: 'Doomed', trackIds: [track.id]);

      env.library.deletePlaylist(playlist.id);

      expect(env.library.playlists(), isEmpty);
      expect(env.library.search(LibraryQuery.all).length, 1);
    });

    test('the cover preview takes the first four different covers', () async {
      final env = await newTestEnv();
      final ids = <String>[];
      for (var i = 0; i < 6; i++) {
        final track = env.addTrack(title: 'Track $i');
        env.library.save(track.copyWith(artworkPath: 'artwork/$i.jpg'));
        ids.add(track.id);
      }
      final playlist = env.library.createPlaylist(name: 'Mixed', trackIds: ids);

      expect(
        env.library.playlistCoverPaths(playlist.id),
        ['artwork/0.jpg', 'artwork/1.jpg', 'artwork/2.jpg', 'artwork/3.jpg'],
      );
    });

    test('one cover shared by every track is not a mosaic', () async {
      // Every chapter cut out of one video carries the same still, and four
      // copies of it side by side is not a preview of anything.
      final env = await newTestEnv();
      final ids = <String>[];
      for (var i = 0; i < 4; i++) {
        final track = env.addTrack(title: 'Chapter $i');
        env.library.save(track.copyWith(artworkPath: 'artwork/mix.jpg'));
        ids.add(track.id);
      }
      final playlist =
          env.library.createPlaylist(name: 'One long video', trackIds: ids);

      expect(env.library.playlistCoverPaths(playlist.id), ['artwork/mix.jpg']);
    });

    test('tracks with no cover are skipped rather than counted', () async {
      final env = await newTestEnv();
      final bare = env.addTrack(title: 'No cover');
      final covered = env.addTrack(title: 'Has one');
      env.library.save(covered.copyWith(artworkPath: 'artwork/only.jpg'));
      final playlist = env.library.createPlaylist(
        name: 'Half done',
        trackIds: [bare.id, covered.id],
      );

      expect(env.library.playlistCoverPaths(playlist.id), ['artwork/only.jpg']);
    });

    test('a track knows which playlists it is in', () async {
      final env = await newTestEnv();
      final track = env.addTrack(title: 'One');
      final first =
          env.library.createPlaylist(name: 'First', trackIds: [track.id]);
      env.library.createPlaylist(name: 'Second');

      expect(env.library.playlistIdsContaining(track.id), {first.id});
    });
  });
}
