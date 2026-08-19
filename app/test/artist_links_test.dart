import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/features/library/collection_screen.dart';
import 'package:xplay/features/player/now_playing_screen.dart';
import 'package:xplay/features/player/player_bar.dart';
import 'package:xplay/ui/navigation.dart';

import 'support/env.dart';
import 'support/pump.dart';

/// Getting from a track to the people who made it, and back.
void main() {
  setUpTestEnv();

  group('the credit line', () {
    testWidgets('every name on it is its own way in', (tester) async {
      final env = testEnv;
      env.addTrack(
        title: 'Nightcall',
        artist: 'Kavinsky',
        additionalArtists: ['Lovefoxxx'],
        downloaded: true,
      );
      env.addTrack(title: 'Solo', artist: 'Lovefoxxx', downloaded: true);

      await pumpApp(tester, env);

      // The guest, not the act. A single link over the whole line could only
      // ever have meant one of them, which is why it used to stop and ask.
      await tester.tap(find.text('Lovefoxxx').first);
      await tester.pumpAndSettle();

      expect(find.byType(CollectionScreen), findsOneWidget);
      expect(find.text('ARTIST'), findsOneWidget);
      expect(find.text('Solo'), findsOneWidget);
      expect(
        find.text('Nightcall'),
        findsWidgets,
        reason: 'the collaboration belongs on the guest\'s page too',
      );
    });

    testWidgets('the main artist still goes to their own page',
        (tester) async {
      final env = testEnv;
      env.addTrack(
        title: 'Nightcall',
        artist: 'Kavinsky',
        additionalArtists: ['Lovefoxxx'],
        downloaded: true,
      );

      await pumpApp(tester, env);
      await tester.tap(find.text('Kavinsky').first);
      await tester.pumpAndSettle();

      expect(find.byType(CollectionScreen), findsOneWidget);
      expect(find.widgetWithText(AppBar, 'Kavinsky'), findsOneWidget);
    });
  });

  group('the artist page', () {
    testWidgets('keeps the transport on screen', (tester) async {
      // It is pushed over the shell, so the bar down there is covered. Without
      // one of its own, opening an artist from the song you are listening to
      // took away every control for it — pause included.
      final env = testEnv;
      env.addTrack(title: 'Nightcall', artist: 'Kavinsky', downloaded: true);

      await pumpApp(tester, env);
      await tester.tap(find.text('Kavinsky').first);
      await tester.pumpAndSettle();

      expect(find.byType(CollectionScreen), findsOneWidget);
      expect(find.byType(PlayerBar), findsOneWidget);
    });
  });

  group('the library menu', () {
    testWidgets('offers to find only the covers that are missing',
        (tester) async {
      final env = testEnv;
      env.addTrack(title: 'One', downloaded: true);
      env.addTrack(title: 'Two', downloaded: true);

      await pumpApp(tester, env);
      await tester.tap(find.byTooltip('Library options'));
      await tester.pumpAndSettle();

      // Counted, so the difference between "the whole library" and "the four
      // that need it" is never a guess.
      expect(find.text('Find missing artwork (2 tracks)'), findsOneWidget);
      expect(find.textContaining('Find artwork and lyrics'), findsOneWidget);
    });
  });

  group('the full player', () {
    testWidgets('carries the track menu and a flat volume slider',
        (tester) async {
      final env = testEnv;
      final track = env.addTrack(title: 'Nightcall', downloaded: true);
      await pumpApp(tester, env);
      await env.player.playTrack(track);
      await tester.pump();

      await tester.tap(find.byTooltip('Open now playing').first);
      await tester.pumpAndSettle();

      expect(find.byType(NowPlayingScreen), findsOneWidget);
      // Two sliders: the scrubber and the volume. Behind a popup the second
      // was two interactions from the screen whose whole job is this.
      expect(find.byType(Slider), findsNWidgets(2));

      await tester.tap(
        find.descendant(
          of: find.byType(NowPlayingScreen),
          matching: find.byTooltip('More'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Pick a source…'), findsOneWidget);
    });
  });

  group('the artist filter chip', () {
    testWidgets('a guest is a name the library knows', (tester) async {
      final env = testEnv;
      env.addTrack(
        title: 'Nightcall',
        artist: 'Kavinsky',
        additionalArtists: ['Lovefoxxx'],
        downloaded: true,
      );
      await pumpApp(tester, env);
      await goToSection(tester, AppSection.library);

      // Read from track_tags, which is where both names are written: a track
      // where somebody is the guest belongs on their page as much as one where
      // they are the act.
      expect(env.library.tracksByArtist('Lovefoxxx'), hasLength(1));
    });
  });
}
