import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:xplay/data/db/app_database.dart';
import 'package:xplay/data/db/playlist_dao.dart';
import 'package:xplay/data/db/schema.dart';
import 'package:xplay/data/db/track_dao.dart';
import 'package:xplay/features/playlists/playlist_view.dart';
import 'package:xplay/ui/shell.dart';
import 'package:xplay/ui/widgets/track_row.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';
import 'support/pump.dart';

/// Liked Songs: the one playlist the app owns rather than the user.
///
/// Its membership is the set of starred tracks and nothing else, so the star is
/// the only way in or out of it — and everything that edits an ordinary
/// playlist has to be closed on this one, at the database as well as in the
/// menus.
void main() {
  group('the star and the playlist are one thing', () {
    setUpTestEnv();

    test('starring puts a track in, unstarring takes it out', () {
      final env = testEnv;
      final track = env.addTrack(title: 'Nightcall');

      expect(env.library.playlistTracks(Playlist.likedId), isEmpty);

      env.library.setFavorite(track.id, favorite: true);
      expect(
        env.library.playlistTracks(Playlist.likedId).single.id,
        track.id,
      );

      env.library.setFavorite(track.id, favorite: false);
      expect(env.library.playlistTracks(Playlist.likedId), isEmpty);
    });

    test('the newest star is at the top, as on Spotify', () {
      final env = testEnv;
      final third = env.addTrack(title: 'Third');
      final first = env.addTrack(title: 'First');
      final second = env.addTrack(title: 'Second');

      for (final track in [first, second, third]) {
        env.library.setFavorite(track.id, favorite: true);
      }

      // Starred one at a time, so each one goes above the last. Appending put
      // the song the user had just starred at the bottom of a list nine
      // hundred rows long, which is where they would never see it.
      expect(
        env.library
            .playlistTracks(Playlist.likedId)
            .map((track) => track.title),
        ['Third', 'Second', 'First'],
      );
    });

    test('a batch of stars arrives at the top in the order it was given', () {
      final env = testEnv;
      final old = env.addTrack(title: 'Already there');
      env.library.setFavorite(old.id, favorite: true);

      final batch = [
        env.addTrack(title: 'One'),
        env.addTrack(title: 'Two'),
        env.addTrack(title: 'Three'),
      ];
      env.library.setFavorites(
        batch.map((track) => track.id),
        favorite: true,
      );

      // The batch is one action — an import, or a multi-select — so it keeps
      // its own order rather than being reversed a track at a time.
      expect(
        env.library
            .playlistTracks(Playlist.likedId)
            .map((track) => track.title),
        ['One', 'Two', 'Three', 'Already there'],
      );
    });

    test('re-starring what is already there does not move it', () {
      final env = testEnv;
      final first = env.addTrack(title: 'First');
      final second = env.addTrack(title: 'Second');
      env.library.setFavorites([first.id, second.id], favorite: true);

      // What a second import of the same export does: every track starred
      // again, none of them new.
      env.library.setFavorites([first.id, second.id], favorite: true);

      expect(
        env.library
            .playlistTracks(Playlist.likedId)
            .map((track) => track.title),
        ['First', 'Second'],
      );
    });

    test('starring the same track twice does not list it twice', () {
      final env = testEnv;
      final track = env.addTrack();

      env.library.setFavorite(track.id, favorite: true);
      env.library.setFavorite(track.id, favorite: true);

      expect(env.library.playlist(Playlist.likedId)!.length, 1);
    });

    test('deleting a starred track takes it out of Liked Songs', () async {
      final env = testEnv;
      final track = env.addTrack();
      env.library.setFavorite(track.id, favorite: true);

      await env.library.delete(track.id);

      expect(env.library.playlistTracks(Playlist.likedId), isEmpty);
    });

    test('a star written straight to the row is reconciled', () {
      final env = testEnv;
      // What a sync pull does: the remote track arrives with its star and is
      // written to the row, with nothing passing through the repository.
      final track = env.addTrack(favorite: true);
      final stale = env.addTrack(favorite: true);
      env.library.setFavorites([stale.id], favorite: true);
      env.tracks.upsert(stale.copyWith(favorite: false), dirty: false);

      env.library.tidy();

      expect(
        env.library.playlistTracks(Playlist.likedId).map((t) => t.id),
        [track.id],
      );
    });
  });

  group('nothing else can edit it', () {
    setUpTestEnv();

    test('adding, removing and reordering are refused', () {
      final env = testEnv;
      final starred = env.addTrack(title: 'Starred');
      final other = env.addTrack(title: 'Other');
      env.library.setFavorite(starred.id, favorite: true);

      expect(env.library.addToPlaylist(Playlist.likedId, [other.id]), 0);
      expect(env.library.removeFromPlaylist(Playlist.likedId, [starred.id]), 0);
      env.library.reorderPlaylist(Playlist.likedId, 0, 1);

      expect(
        env.library
            .playlistTracks(Playlist.likedId)
            .map((track) => track.title),
        ['Starred'],
      );
    });

    test('renaming and deleting are refused', () {
      final env = testEnv;
      env.library.setFavorite(env.addTrack().id, favorite: true);

      env.library
        ..renamePlaylist(Playlist.likedId, 'My favourites')
        ..deletePlaylist(Playlist.likedId);

      final liked = env.library.playlist(Playlist.likedId)!;
      expect(liked.name, Playlist.likedName);
      expect(liked.deleted, isFalse);
    });

    test('it is never dirty, so sync never carries it', () {
      final env = testEnv;
      final track = env.addTrack();

      env.library.setFavorite(track.id, favorite: true);

      expect(
        env.playlists.dirty().map((playlist) => playlist.id),
        isNot(contains(Playlist.likedId)),
      );
      // The star itself does travel: it is a fact about the track.
      expect(env.tracks.dirty().map((t) => t.id), contains(track.id));
    });

    test('a remote copy of it cannot overwrite the local one', () {
      final env = testEnv;
      final mine = env.addTrack(title: 'Mine');
      env.library.setFavorite(mine.id, favorite: true);

      final now = DateTime.now().toUtc().add(const Duration(days: 1));
      final applied = env.playlists.applyRemote(
        Playlist(
          id: Playlist.likedId,
          name: 'Liked Songs',
          trackIds: const ['some-other-track'],
          origin: PlaylistOrigin.liked,
          createdAt: now,
          updatedAt: now,
        ),
      );

      expect(applied, isFalse);
      expect(
        env.library.playlistTracks(Playlist.likedId).single.id,
        mine.id,
      );
    });
  });

  group('where it sits', () {
    setUpTestEnv();

    test('it comes first, however the others are arranged', () {
      final env = testEnv;
      final alpha = env.library.createPlaylist(name: 'Alpha');
      final zulu = env.library.createPlaylist(name: 'Zulu');
      env.library.setFavorite(env.addTrack().id, favorite: true);

      final now = DateTime.now().toUtc();
      env.library
          .markPlaylistPlayed(alpha.id, at: now.add(const Duration(hours: 1)));
      expect(
        env.library.playlists().map((playlist) => playlist.name),
        [Playlist.likedName, 'Alpha', 'Zulu'],
      );

      // Playing the last one lifts it above the other, but not above Liked
      // Songs, which nothing can displace.
      env.library
          .markPlaylistPlayed(zulu.id, at: now.add(const Duration(hours: 2)));
      expect(
        env.library.playlists().map((playlist) => playlist.name),
        [Playlist.likedName, 'Zulu', 'Alpha'],
      );

      // And Liked Songs stays put even when it is the stalest of the three.
      env.library.markPlaylistPlayed(
        Playlist.likedId,
        at: now.subtract(const Duration(days: 400)),
      );
      expect(
        env.library.playlists().first.name,
        Playlist.likedName,
      );
    });

    test('it is not listed while nothing is starred', () {
      final env = testEnv;
      env.library.createPlaylist(name: 'Evening');

      expect(
        env.library.playlists().map((playlist) => playlist.name),
        ['Evening'],
      );

      final track = env.addTrack();
      env.library.setFavorite(track.id, favorite: true);
      expect(env.library.playlists().first.isLiked, isTrue);

      env.library.setFavorite(track.id, favorite: false);
      expect(
        env.library.playlists().map((playlist) => playlist.name),
        ['Evening'],
      );
    });
  });

  group('an existing library moves across', () {
    /// Builds a database at v3 — the schema before Liked Songs became the
    /// app's — holding an imported Spotify playlist by that name, and migrates
    /// it the way opening the app does.
    ///
    /// This is the path every existing install takes, and the one that has to
    /// carry nine hundred songs without dropping any of them.
    ({AppDatabase database, List<String> trackIds}) migrateFromV3({
      int trackCount = 5,
      String playlistName = 'Liked Songs',
      String origin = 'spotify',
    }) {
      final directory = Directory.systemTemp.createTempSync('xplay_v3_');
      addTearDown(() => directory.deleteSync(recursive: true));
      final path = p.join(directory.path, 'library.db');

      final raw = sqlite3.open(path);
      for (var version = 0; version < 3; version++) {
        for (final statement in Schema.migrations[version]) {
          raw.execute(statement);
        }
      }
      raw.execute('PRAGMA user_version = 3');

      final now = DateTime.now().toUtc().toIso8601String();
      final trackIds = [for (var i = 0; i < trackCount; i++) 'track-$i'];
      for (final id in trackIds) {
        raw.execute(
          'INSERT INTO tracks (id, title, artist, added_at, updated_at) '
          'VALUES (?, ?, ?, ?, ?)',
          [id, 'Song $id', 'Artist', now, now],
        );
      }
      raw.execute(
        'INSERT INTO playlists (id, name, origin, created_at, updated_at) '
        'VALUES (?, ?, ?, ?, ?)',
        ['imported', playlistName, origin, now, now],
      );
      // Deliberately not in id order: the order the import left them in is the
      // order that has to survive.
      for (final (position, id) in trackIds.reversed.indexed) {
        raw.execute(
          'INSERT INTO playlist_tracks (playlist_id, position, track_id) '
          'VALUES (?, ?, ?)',
          ['imported', position, id],
        );
      }
      raw.close();

      final database = AppDatabase.open(path);
      addTearDown(database.close);
      return (database: database, trackIds: trackIds);
    }

    test('every song in the imported playlist is starred and kept', () {
      final migrated = migrateFromV3(trackCount: 905);
      final playlists = PlaylistDao(migrated.database);
      final tracks = TrackDao(migrated.database);

      final liked = playlists.byId(Playlist.likedId)!;
      expect(liked.origin, PlaylistOrigin.liked);
      expect(liked.length, 905);
      expect(
        tracks.byIds(liked.trackIds).every((track) => track.favorite),
        isTrue,
      );

      // In the order the import left them in, which is the order they were
      // stored in, not the order of their ids.
      expect(liked.trackIds, migrated.trackIds.reversed.toList());

      // The imported copy is gone from the library, as a tombstone so the
      // other devices lose it too rather than syncing it straight back.
      expect(
        playlists.all().map((playlist) => playlist.id),
        [Playlist.likedId],
      );
      final imported = playlists.byId('imported')!;
      expect(imported.deleted, isTrue);
      expect(
        playlists.dirty().map((playlist) => playlist.id),
        contains('imported'),
      );

      // And the stars travel, because they are a real change to the tracks.
      expect(tracks.dirty(limit: 1000).length, 905);
    });

    test('a hand-made playlist of the same name is left alone', () {
      final migrated = migrateFromV3(origin: 'manual');
      final playlists = PlaylistDao(migrated.database);

      final mine = playlists.byId('imported')!;
      expect(mine.deleted, isFalse);
      expect(mine.length, 5);
      // Nothing was starred, so the app's own Liked Songs is empty and stays
      // out of the list.
      expect(playlists.byId(Playlist.likedId)!.length, 0);
      expect(
        playlists.all().map((playlist) => playlist.name),
        ['Liked Songs'],
      );
    });

    test('a library with no imported liked songs still gets the playlist', () {
      final migrated = migrateFromV3(playlistName: 'Coding');
      final playlists = PlaylistDao(migrated.database);

      final liked = playlists.byId(Playlist.likedId)!;
      expect(liked.origin, PlaylistOrigin.liked);
      expect(liked.isEmpty, isTrue);
      expect(playlists.byId('Coding'.toLowerCase()), isNull);
      expect(playlists.byId('imported')!.deleted, isFalse);
    });
  });

  group('on screen', () {
    setUpTestEnv();

    testWidgets('it sits at the top of the sidebar with a heart',
        (tester) async {
      final env = testEnv;
      env.library.createPlaylist(name: 'Aardvark');
      env.library.setFavorite(env.addTrack(title: 'Nightcall').id,
          favorite: true);

      await pumpApp(tester, env);

      final rows = find.byKey(AppShell.playlistNavKey(Playlist.likedId));
      expect(rows, findsOneWidget);
      expect(
        find.descendant(of: rows, matching: find.byIcon(Icons.favorite)),
        findsOneWidget,
      );
      // Above the playlist that would otherwise sort first.
      expect(
        tester.getCenter(rows).dy,
        lessThan(
          tester
              .getCenter(
                find.byKey(
                  AppShell.playlistNavKey(
                    env.library
                        .playlists()
                        .firstWhere((playlist) => playlist.name == 'Aardvark')
                        .id,
                  ),
                ),
              )
              .dy,
        ),
      );
    });

    testWidgets('its menu offers no rename and no delete', (tester) async {
      final env = testEnv;
      env.library.setFavorite(env.addTrack().id, favorite: true);

      await pumpApp(tester, env);
      await rightClick(
        tester,
        find.byKey(AppShell.playlistNavKey(Playlist.likedId)),
      );
      await tester.pumpAndSettle();

      expect(find.text('Shuffle'), findsWidgets);
      expect(find.text('Rename'), findsNothing);
      expect(find.text('Delete playlist'), findsNothing);
    });

    testWidgets('unstarring from inside it removes the row', (tester) async {
      final env = testEnv;
      final track = env.addTrack(title: 'Nightcall', downloaded: true);
      env.library.setFavorite(track.id, favorite: true);

      await pumpApp(tester, env);
      await tester.tap(find.byKey(AppShell.playlistNavKey(Playlist.likedId)));
      await tester.pumpAndSettle();

      expect(find.byType(TrackRow), findsOneWidget);

      await tester.tap(find.byTooltip('Remove star'));
      await tester.pumpAndSettle();

      expect(env.library.track(track.id)!.favorite, isFalse);
      expect(find.byType(TrackRow), findsNothing);
      expect(find.textContaining('Nothing starred yet'), findsOneWidget);
      expect(find.byType(PlaylistView), findsOneWidget);
    });

    testWidgets('it is not offered as somewhere to add tracks', (tester) async {
      final env = testEnv;
      final track = env.addTrack(title: 'Nightcall', downloaded: true);
      env.library.setFavorite(track.id, favorite: true);
      env.library.createPlaylist(name: 'Evening');

      await pumpApp(tester, env);
      await rightClick(tester, find.byType(TrackRow).first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add to playlist'));
      await tester.pumpAndSettle();

      // The sheet lists the ordinary playlist and not Liked Songs. Scoped to
      // the sheet's own rows: the sidebar behind it names both.
      Finder sheetRow(String name) => find.descendant(
            of: find.byType(ListTile),
            matching: find.text(name),
          );

      expect(sheetRow('Evening'), findsOneWidget);
      expect(sheetRow(Playlist.likedName), findsNothing);
    });
  });
}
