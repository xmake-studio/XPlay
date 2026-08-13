import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/imports/import_service.dart';
import 'package:xplay/sources/source_models.dart';
import 'package:xplay/ui/shell.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';
import 'support/pump.dart';

/// The import screen: picking what to take, and how to treat a compilation.
void main() {
  /// A description in the shape compilations actually use.
  const trackList = '''
Tracklist:
0:00 Artist One - First Song
3:30 Artist Two - Second Song
7:10 Artist Three - Third Song
11:00 Artist Four - Fourth Song
''';

  SourceTrack video({
    required String id,
    String title = 'A Song',
    String artist = 'An Artist',
    Duration duration = const Duration(minutes: 4),
    String? description,
  }) =>
      SourceTrack(
        ref: SourceRef(provider: 'youtube', id: id),
        title: title,
        artist: artist,
        duration: duration,
        description: description,
      );

  Future<void> lookUp(WidgetTester tester, String input) async {
    await goToSection(tester, AppSection.search);
    await tester.enterText(find.byType(TextField).last, input);
    await tester.tap(find.text('Look up'));
    await tester.pumpAndSettle();
  }

  group('choosing what to import', () {
    setUpTestEnv();

    testWidgets('a playlist arrives fully ticked and can be narrowed',
        (tester) async {
      final env = testEnv;
      env.spotify.result = SourceCollection(
        title: 'Road trip',
        origin: PlaylistOrigin.spotify,
        tracks: [
          for (var i = 0; i < 3; i++)
            SourceTrack(
              ref: SourceRef(provider: 'spotify', id: 'p$i'),
              title: 'Track $i',
              artist: 'Artist',
              duration: const Duration(minutes: 3),
            ),
        ],
      );

      await pumpApp(tester, env);
      await lookUp(tester, 'https://open.spotify.com/playlist/abc123');

      // Selection used to be offered for search results only, so importing a
      // playlist was all or nothing.
      expect(find.text('3 of 3 selected'), findsOneWidget);
      expect(find.text('Import 3'), findsOneWidget);

      await tester.tap(find.byType(Checkbox).first);
      await tester.pump();

      expect(find.text('2 of 3 selected'), findsOneWidget);
      expect(find.text('Import 2'), findsOneWidget);
    });

    testWidgets('the whole panel scrolls, so the track list gets the window',
        (tester) async {
      // The header — size summary, quality picker, chapter modes, a switch —
      // used to be fixed above a list that scrolled inside whatever was left,
      // which on a laptop was a few rows. Now there is one scroll view over
      // the lot and the tracks get the full height.
      final env = testEnv;
      env.spotify.result = SourceCollection(
        title: 'Long one',
        origin: PlaylistOrigin.spotify,
        tracks: [
          for (var i = 0; i < 40; i++)
            SourceTrack(
              ref: SourceRef(provider: 'spotify', id: 'p$i'),
              title: 'Track $i',
              artist: 'Artist',
              duration: const Duration(minutes: 3),
            ),
        ],
      );

      await pumpApp(tester, env, size: const Size(1000, 700));
      await lookUp(tester, 'https://open.spotify.com/playlist/abc123');

      final scroller = find.descendant(
        of: find.byType(CustomScrollView),
        matching: find.byType(Scrollable),
      );
      expect(scroller, findsWidgets);

      // The header scrolls away with everything else, which is what frees the
      // vertical space the list was starved of.
      expect(find.text('Download size'), findsOneWidget);
      expect(find.text('Track 0'), findsOneWidget);

      await tester.drag(find.byType(CustomScrollView), const Offset(0, -900));
      await tester.pump();

      expect(find.text('Download size'), findsNothing);
      expect(find.text('Track 0'), findsNothing);

      // Scrolled to rather than asserted at a fixed offset: which row a 900
      // pixel drag lands on depends on how tall the header above it happens
      // to be, and the claim here is that the list keeps going inside the one
      // scroll view — not that it is exactly this far down.
      await tester.scrollUntilVisible(
        find.text('Track 15'),
        200,
        scrollable: scroller.first,
      );
      expect(find.text('Track 15'), findsOneWidget);
    });

    testWidgets('only the ticked tracks reach the library', (tester) async {
      final env = testEnv;
      env.spotify.result = SourceCollection(
        title: 'Road trip',
        origin: PlaylistOrigin.spotify,
        tracks: [
          for (var i = 0; i < 3; i++)
            SourceTrack(
              ref: SourceRef(provider: 'spotify', id: 'q$i'),
              title: 'Track $i',
              artist: 'Artist',
              duration: const Duration(minutes: 3),
            ),
        ],
      );

      await pumpApp(tester, env);
      await lookUp(tester, 'https://open.spotify.com/playlist/abc123');

      await tester.tap(find.text('Select none'));
      await tester.pump();
      expect(find.text('0 of 3 selected'), findsOneWidget);

      await tester.tap(find.byType(Checkbox).at(1));
      await tester.pump();
      await tester.tap(find.text('Import'));
      await tester.pumpAndSettle();

      expect(
        env.library.search(LibraryQuery.all).map((t) => t.title),
        ['Track 1'],
      );
    });
  });

  group('a long video with a track list', () {
    setUpTestEnv();

    testWidgets('offers all three ways to treat it, split by default',
        (tester) async {
      final env = testEnv;
      env.audio.detailsById['mix12345678'] = video(
        id: 'mix12345678',
        title: 'Two hours of something',
        duration: const Duration(minutes: 15),
        description: trackList,
      );
      env.offerStream('mix12345678');

      await pumpApp(tester, env);
      await lookUp(tester, 'https://www.youtube.com/watch?v=mix12345678');

      expect(
        find.textContaining('track list of 4 songs was found'),
        findsOneWidget,
      );
      for (final mode in ChapterMode.values) {
        expect(find.text(mode.label), findsOneWidget, reason: mode.label);
      }

      final selected = tester
          .widgetList<RadioListTile<ChapterMode>>(
            find.byType(RadioListTile<ChapterMode>),
          )
          .toList();
      expect(selected.length, 3);
      // Splitting is the point of importing a long video.
      expect(find.text('4 of 4 selected'), findsOneWidget);
    });

    testWidgets('the track-list-only mode imports names, not the video',
        (tester) async {
      final env = testEnv;
      env.audio.detailsById['mix12345678'] = video(
        id: 'mix12345678',
        duration: const Duration(minutes: 15),
        description: trackList,
      );
      env.offerStream('mix12345678');
      env.downloads.pause();

      await pumpApp(tester, env);
      await lookUp(tester, 'https://www.youtube.com/watch?v=mix12345678');

      await tester.tap(find.text(ChapterMode.separateSources.label));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Import 4'));
      await tester.pumpAndSettle();

      final tracks = env.library.search(LibraryQuery.all);
      expect(tracks.length, 4);
      expect(
        tracks.every((track) => track.source!.needsMatching),
        isTrue,
        reason: 'each song is sourced on its own rather than clipped out of '
            'the video',
      );
    });

    testWidgets('switching mode re-ticks everything in the new list',
        (tester) async {
      final env = testEnv;
      env.audio.detailsById['mix12345678'] = video(
        id: 'mix12345678',
        duration: const Duration(minutes: 15),
        description: trackList,
      );
      env.offerStream('mix12345678');

      await pumpApp(tester, env);
      await lookUp(tester, 'https://www.youtube.com/watch?v=mix12345678');

      await tester.tap(find.byType(Checkbox).first);
      await tester.pump();
      expect(find.text('3 of 4 selected'), findsOneWidget);

      // Each mode has its own source ids, so a selection made against one
      // means nothing against another.
      await tester.tap(find.text(ChapterMode.separateSources.label));
      await tester.pumpAndSettle();
      expect(find.text('4 of 4 selected'), findsOneWidget);
    });

    testWidgets('keeping it whole imports the one video', (tester) async {
      final env = testEnv;
      env.audio.detailsById['mix12345678'] = video(
        id: 'mix12345678',
        title: 'Two hours of something',
        duration: const Duration(minutes: 15),
        description: trackList,
      );
      env.offerStream('mix12345678');
      env.downloads.pause();

      await pumpApp(tester, env);
      await lookUp(tester, 'https://www.youtube.com/watch?v=mix12345678');

      await tester.tap(find.text(ChapterMode.wholeVideo.label));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Import'));
      await tester.pumpAndSettle();

      expect(
        env.library.search(LibraryQuery.all).map((t) => t.title),
        ['Two hours of something'],
      );
    });
  });

  group('importing a Spotify export', () {
    setUpTestEnv();

    testWidgets('the export dialog explains where the zip comes from',
        (tester) async {
      await pumpApp(tester, testEnv);
      await goToSection(tester, AppSection.search);

      await tester.tap(find.text('Spotify export'));
      await tester.pumpAndSettle();

      expect(find.text('Import from a Spotify export'), findsOneWidget);
      expect(find.textContaining('Download your data'), findsOneWidget);
      expect(find.text('Choose the zip'), findsOneWidget);
      expect(find.text('Choose a folder'), findsOneWidget);

      // Nothing has been read yet, so there is nothing to import.
      final import = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, 'Import'),
      );
      expect(import.onPressed, isNull);

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.text('Import from a Spotify export'), findsNothing);
    });
  });
}
