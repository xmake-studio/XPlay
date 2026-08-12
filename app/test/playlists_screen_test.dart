import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/features/player/player_bar.dart';
import 'package:xplay/features/playlists/playlist_view.dart';
import 'package:xplay/ui/shell.dart';
import 'package:xplay/ui/widgets/playing_bars.dart';
import 'package:xplay/ui/widgets/track_artwork.dart';
import 'package:xplay/ui/widgets/track_row.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';
import 'support/pump.dart';

/// The playlists section, driven the way a person drives it.
///
/// Playlists live in the sidebar rather than behind a tab of their own, and
/// opening one happens inside the shell: the navigation and the player bar
/// stay where they are.
void main() {
  group('playlists in the sidebar', () {
    setUpTestEnv();

    /// The sidebar row for [name], and nothing else that says the same word —
    /// the list of all playlists is alive in the `IndexedStack` behind
    /// whatever is showing, and says every name a second time.
    Finder sidebarRow(TestEnv env, String name) => find.byKey(
          AppShell.playlistNavKey(
            env.library.playlists().firstWhere((p) => p.name == name).id,
          ),
        );

    testWidgets('an import that made a playlist shows it', (tester) async {
      final env = testEnv;
      final tracks = [
        env.addTrack(title: 'One', downloaded: true),
        env.addTrack(title: 'Two', downloaded: true),
      ];
      env.library.createPlaylist(
        name: 'Road trip',
        trackIds: [for (final track in tracks) track.id],
        origin: PlaylistOrigin.youtube,
      );

      await pumpApp(tester, env);

      // Straight away, without going anywhere: that is the point of the
      // sidebar.
      final row = sidebarRow(env, 'Road trip');
      expect(row, findsOneWidget);
      expect(
        find.descendant(of: row, matching: find.text('Road trip')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: row, matching: find.text('2 tracks')),
        findsOneWidget,
      );
    });

    testWidgets('an empty sidebar says where playlists come from',
        (tester) async {
      await pumpApp(tester, testEnv);

      expect(find.textContaining('No playlists yet'), findsWidgets);
      expect(find.textContaining('Make one with +'), findsOneWidget);
    });

    testWidgets('a playlist can be made from the sidebar', (tester) async {
      final env = testEnv;
      await pumpApp(tester, env);

      await tester.tap(find.byTooltip('New playlist'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, 'Evening');
      await tester.tap(find.widgetWithText(FilledButton, 'Create'));
      await tester.pumpAndSettle();

      expect(env.library.playlists().single.name, 'Evening');
      // Making one drops you straight into it, which is where you were going.
      expect(find.byType(PlaylistView), findsOneWidget);
    });

    testWidgets('opening a playlist lists its tracks in order', (tester) async {
      final env = testEnv;
      final tracks = [
        env.addTrack(title: 'First', downloaded: true),
        env.addTrack(title: 'Second', downloaded: true),
      ];
      env.library.createPlaylist(
        name: 'Ordered',
        trackIds: [for (final track in tracks) track.id],
      );

      await pumpApp(tester, env);
      await tester.tap(sidebarRow(env, 'Ordered'));
      await tester.pumpAndSettle();

      expect(find.byType(TrackRow), findsNWidgets(2));
      expect(find.text('First'), findsOneWidget);
    });

    testWidgets('opening one keeps the player and the navigation on screen',
        (tester) async {
      // The regression: a playlist was a route pushed over everything, so
      // opening one hid the transport controls for the music it was about to
      // play, and the way back to the library with them.
      final env = testEnv;
      final track = env.addTrack(title: 'Nightcall', downloaded: true);
      env.library.createPlaylist(name: 'Evening', trackIds: [track.id]);

      await pumpApp(tester, env);
      await env.player.playTrack(track);
      await tester.tap(sidebarRow(env, 'Evening'));
      await tester.pumpAndSettle();

      expect(find.byType(PlaylistView), findsOneWidget);
      expect(find.byType(PlayerBar), findsOneWidget);
      expect(find.byKey(AppShell.navKeyFor(AppSection.library)), findsOneWidget);
      expect(find.byKey(AppShell.navKeyFor(AppSection.settings)), findsOneWidget);
    });

    testWidgets('a playlist plays without being opened', (tester) async {
      final env = testEnv;
      final inPlaylist = [
        env.addTrack(title: 'Mine 1', downloaded: true),
        env.addTrack(title: 'Mine 2', downloaded: true),
      ];
      env.addTrack(title: 'Not in it', downloaded: true);
      env.library.createPlaylist(
        name: 'Just mine',
        trackIds: [for (final track in inPlaylist) track.id],
      );

      await pumpApp(tester, env);
      final row = sidebarRow(env, 'Just mine');
      await hoverOver(tester, row);
      await tester.tap(find.descendant(of: row, matching: find.byTooltip('Play')));
      await tester.pump();

      expect(env.player.queue.length, 2);
      expect(env.player.currentTrack?.title, 'Mine 1');
      // Still in the library: hearing a playlist and looking at one are
      // different things to ask for.
      expect(find.byType(PlaylistView), findsNothing);
      expect(find.text('Not in it'), findsOneWidget);
    });

    testWidgets('on a phone the tab lists them and one opens in place',
        (tester) async {
      // There is no sidebar on a narrow window, so the section still has to be
      // both the list and the playlist — with a way back out.
      final env = testEnv;
      final track = env.addTrack(title: 'Nightcall', downloaded: true);
      env.library.createPlaylist(name: 'Evening', trackIds: [track.id]);

      await pumpApp(tester, env, size: const Size(420, 900));
      await goToSection(tester, AppSection.playlists);
      await tester.tap(find.text('Evening'));
      await tester.pumpAndSettle();
      expect(find.byType(PlaylistView), findsOneWidget);
      expect(find.byType(PlayerBar), findsOneWidget);

      await tester.tap(find.byTooltip('All playlists'));
      await tester.pump();

      expect(find.byType(PlaylistView), findsNothing);
      expect(find.text('Evening'), findsOneWidget);
    });

    testWidgets('deleting a playlist keeps its tracks', (tester) async {
      final env = testEnv;
      final track = env.addTrack(title: 'Survivor', downloaded: true);
      env.library.createPlaylist(name: 'Doomed', trackIds: [track.id]);

      await pumpApp(tester, env);
      final row = sidebarRow(env, 'Doomed');
      await hoverOver(tester, row);
      await tester.tap(
        find.descendant(of: row, matching: find.byTooltip('Playlist options')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete playlist'));
      await tester.pumpAndSettle();

      expect(env.library.playlists(), isEmpty);
      expect(env.library.stats().trackCount, 1);
    });

    testWidgets('a right-click on a sidebar playlist opens its menu',
        (tester) async {
      final env = testEnv;
      final track = env.addTrack(title: 'Something', downloaded: true);
      env.library.createPlaylist(name: 'Evening', trackIds: [track.id]);

      await pumpApp(tester, env);
      await rightClick(tester, sidebarRow(env, 'Evening'));
      await tester.pumpAndSettle();

      // The same entries the ⋯ button offers, opened where the cursor is —
      // the gesture the app had no answer for at all.
      expect(find.text('Rename'), findsOneWidget);
      expect(find.text('Delete playlist'), findsOneWidget);
      expect(find.text('Find artwork and lyrics'), findsOneWidget);
    });

    testWidgets('the playlist being listened to is marked in the sidebar',
        (tester) async {
      final env = testEnv;
      final track = env.addTrack(title: 'Something', downloaded: true);
      final playlist =
          env.library.createPlaylist(name: 'Evening', trackIds: [track.id]);
      env.library.createPlaylist(name: 'Morning');

      await pumpApp(tester, env);
      expect(find.byType(PlayingBars), findsNothing);

      await env.player.playAll([track], collectionId: playlist.id);
      await tester.pump();

      // One marker, on the playlist the queue came from — not on the other.
      expect(
        find.descendant(
          of: sidebarRow(env, 'Evening'),
          matching: find.byType(PlayingBars),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: sidebarRow(env, 'Morning'),
          matching: find.byType(PlayingBars),
        ),
        findsNothing,
      );
    });

    testWidgets('deleting the open one leaves the list rather than a blank',
        (tester) async {
      final env = testEnv;
      final track = env.addTrack(title: 'Survivor', downloaded: true);
      env.library.createPlaylist(name: 'Doomed', trackIds: [track.id]);

      await pumpApp(tester, env);
      await tester.tap(sidebarRow(env, 'Doomed'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(PlaylistView),
          matching: find.byTooltip('Playlist options'),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete playlist'));
      await tester.pumpAndSettle();

      expect(find.byType(PlaylistView), findsNothing);
      expect(find.text('Playlists'), findsWidgets);
    });
  });

  group('putting tracks into a playlist', () {
    setUpTestEnv();

    testWidgets('the row menu offers it and the sheet does it', (tester) async {
      final env = testEnv;
      env.addTrack(title: 'Nightcall', downloaded: true);
      final playlist = env.library.createPlaylist(name: 'Evening');

      await pumpApp(tester, env);
      await tester.tap(find.byTooltip('More').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add to playlist'));
      await tester.pumpAndSettle();
      // The sidebar lists 'Evening' too; this has to be the sheet's row.
      await tester.tap(find.widgetWithText(ListTile, 'Evening'));
      await tester.pumpAndSettle();

      expect(
        env.library.playlistTracks(playlist.id).map((t) => t.title),
        ['Nightcall'],
      );
    });

    testWidgets('a whole selection goes in at once', (tester) async {
      final env = testEnv;
      env.addTrack(title: 'One', downloaded: true);
      env.addTrack(title: 'Two', downloaded: true);
      final playlist = env.library.createPlaylist(name: 'Evening');

      await pumpApp(tester, env);
      await tester.tap(find.byTooltip('Select tracks'));
      await tester.pump();
      await tester.tap(find.text('Select all'));
      await tester.pump();
      await tester.tap(find.byTooltip('Add to playlist'));
      await tester.pumpAndSettle();
      // The sidebar lists 'Evening' too; this has to be the sheet's row.
      await tester.tap(find.widgetWithText(ListTile, 'Evening'));
      await tester.pumpAndSettle();

      expect(env.library.playlistTracks(playlist.id).length, 2);
    });
  });

  group('selecting tracks in the library', () {
    setUpTestEnv();

    testWidgets('the toolbar counts what is ticked', (tester) async {
      final env = testEnv;
      env.addTrack(title: 'One', downloaded: true);
      env.addTrack(title: 'Two', downloaded: true);
      env.addTrack(title: 'Three', downloaded: true);

      await pumpApp(tester, env);
      await tester.tap(find.byTooltip('Select tracks'));
      await tester.pump();

      expect(find.text('0 tracks selected'), findsOneWidget);

      await tester.tap(find.byType(Checkbox).first);
      await tester.pump();
      expect(find.text('1 track selected'), findsOneWidget);

      await tester.tap(find.text('Select all'));
      await tester.pump();
      expect(find.text('3 tracks selected'), findsOneWidget);
    });

    testWidgets('a selection can be removed in one go', (tester) async {
      final env = testEnv;
      // Deliberately not downloaded: `testWidgets` runs in a fake-async zone
      // where real file deletion never completes, so a downloaded fixture
      // would hang the first removal rather than test the second.
      env.addTrack(title: 'One');
      env.addTrack(title: 'Two');
      env.addTrack(title: 'Keep me');

      await pumpApp(tester, env);
      await tester.tap(find.byTooltip('Select tracks'));
      await tester.pump();
      await tester.tap(find.byType(Checkbox).at(0));
      await tester.pump();
      await tester.tap(find.byType(Checkbox).at(1));
      await tester.pump();

      await tester.tap(find.byTooltip('Remove'));
      await tester.pumpAndSettle();
      // Removing several at once is worth confirming.
      expect(find.text('Remove 2 tracks?'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
      await tester.pumpAndSettle();

      expect(env.library.stats().trackCount, 1);
      expect(find.byType(TrackRow), findsOneWidget);
    });

    testWidgets('a selection can be queued for download again', (tester) async {
      final env = testEnv;
      env.downloads.pause();
      // See above: a downloaded fixture would stall on the file delete inside
      // `testWidgets`. That the audio is thrown away first is covered by the
      // repository tests; what matters here is that the button reaches the
      // queue at all.
      final track = env.addTrack(title: 'Redo me');

      await pumpApp(tester, env);
      await tester.tap(find.byTooltip('Select tracks'));
      await tester.pump();
      await tester.tap(find.byType(Checkbox).first);
      await tester.pump();
      await tester.tap(find.byTooltip('Download again'));
      await tester.pumpAndSettle();

      expect(env.downloadDao.byTrack(track.id), isNotNull);
      expect(find.textContaining('Queued'), findsOneWidget);
    });

    testWidgets('leaving selection mode clears the ticks', (tester) async {
      final env = testEnv;
      env.addTrack(title: 'One', downloaded: true);

      await pumpApp(tester, env);
      await tester.tap(find.byTooltip('Select tracks'));
      await tester.pump();
      await tester.tap(find.byType(Checkbox).first);
      await tester.pump();
      await tester.tap(find.byTooltip('Done selecting'));
      await tester.pump();

      // The tick box stays — it is how a selection is started now — but it is
      // no longer ticked, and the header is back.
      expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isFalse);
      expect(find.byTooltip('Select tracks'), findsOneWidget);
    });

    testWidgets('a tick box is offered before any selection has started',
        (tester) async {
      final env = testEnv;
      env.addTrack(title: 'One', downloaded: true);

      await pumpApp(tester, env);

      // Nothing selected, no toolbar, and still a way in that does not require
      // knowing about long presses.
      expect(find.byTooltip('Done selecting'), findsNothing);
      expect(find.byType(Checkbox), findsOneWidget);

      await tester.tap(find.byType(Checkbox));
      await tester.pump();

      expect(find.text('1 track selected'), findsOneWidget);
    });

    testWidgets('the artwork stays visible while a row is selected',
        (tester) async {
      final env = testEnv;
      env.addTrack(title: 'One', downloaded: true);

      await pumpApp(tester, env);
      expect(find.byType(TrackArtwork), findsWidgets);
      final before = find.byType(TrackArtwork).evaluate().length;

      await tester.tap(find.byType(Checkbox));
      await tester.pump();

      // The tick box used to replace the cover, which took away the one thing
      // that identified the row being ticked.
      expect(find.byType(TrackArtwork), findsNWidgets(before));
    });

    testWidgets('a tap plays again once selection is over', (tester) async {
      final env = testEnv;
      env.addTrack(title: 'Nightcall', downloaded: true);

      await pumpApp(tester, env);
      await tester.tap(find.byTooltip('Select tracks'));
      await tester.pump();
      await tester.tap(find.byTooltip('Done selecting'));
      await tester.pump();
      await tester.tap(find.byType(TrackRow));
      await tester.pump();

      expect(env.player.currentTrack?.title, 'Nightcall');
    });
  });

  group('cover art on screen', () {
    setUpTestEnv();

    testWidgets('a track with a cached cover draws it in the list and the bar',
        (tester) async {
      final env = testEnv;
      final track = env.addTrack(title: 'Nightcall', downloaded: true);

      // A real one-pixel PNG, written where the row will look for it.
      final relative = env.storage.artworkPathFor(track);
      final file = File(env.storage.absolutePath(relative))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(_onePixelPng);
      expect(file.existsSync(), isTrue);
      env.library.save(
        env.library.track(track.id)!.copyWith(artworkPath: relative),
      );

      await pumpApp(tester, env);
      await env.player.playTrack(env.library.track(track.id)!);
      await tester.pump();

      // Two: the library row and the player bar. Both used to draw a note.
      expect(find.byType(Image), findsNWidgets(2));
    });

    testWidgets('a playlist previews the covers of its first four tracks',
        (tester) async {
      final env = testEnv;
      final ids = <String>[];
      for (var i = 0; i < 4; i++) {
        final track = env.addTrack(title: 'Track $i', downloaded: true);
        final relative = 'artwork/cover$i.jpg';
        File(env.storage.absolutePath(relative))
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(_onePixelPng);
        env.library
            .save(env.library.track(track.id)!.copyWith(artworkPath: relative));
        ids.add(track.id);
      }
      env.library.createPlaylist(name: 'Four covers', trackIds: ids);

      await pumpApp(tester, env);

      final row = find.byKey(
        AppShell.playlistNavKey(env.library.playlists().single.id),
      );
      expect(
        find.descendant(of: row, matching: find.byType(Image)),
        findsNWidgets(4),
      );
    });

    testWidgets("an imported playlist's own thumbnail wins over the mosaic",
        (tester) async {
      final env = testEnv;
      final ids = <String>[];
      for (var i = 0; i < 4; i++) {
        final track = env.addTrack(title: 'Track $i', downloaded: true);
        final relative = 'artwork/cover$i.jpg';
        File(env.storage.absolutePath(relative))
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(_onePixelPng);
        env.library
            .save(env.library.track(track.id)!.copyWith(artworkPath: relative));
        ids.add(track.id);
      }
      final playlist = env.library.createPlaylist(
        name: 'Imported',
        trackIds: ids,
        origin: PlaylistOrigin.youtube,
      );
      final thumbnail = env.storage.playlistArtworkPathFor(playlist);
      File(env.storage.absolutePath(thumbnail))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(_onePixelPng);
      env.library.savePlaylist(playlist.copyWith(artworkPath: thumbnail));

      await pumpApp(tester, env);

      final row = find.byKey(AppShell.playlistNavKey(playlist.id));
      expect(
        find.descendant(of: row, matching: find.byType(Image)),
        findsOneWidget,
        reason: 'the picture the playlist came with is the whole cover',
      );
    });

    testWidgets('a track with no cover falls back to the placeholder',
        (tester) async {
      final env = testEnv;
      env.addTrack(title: 'Coverless', downloaded: true);

      await pumpApp(tester, env);

      expect(find.byType(Image), findsNothing);
      expect(find.byIcon(Icons.music_note), findsWidgets);
    });
  });
}

/// The smallest valid PNG, so `Image.file` has something real to decode.
const List<int> _onePixelPng = [
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
  0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
  0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
  0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
  0x42, 0x60, 0x82,
];
