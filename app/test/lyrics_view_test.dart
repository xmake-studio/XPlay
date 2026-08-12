import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/features/player/player_bar.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';
import 'support/pump.dart';

/// The lyrics panel in the full player.
void main() {
  group('the lyrics panel', () {
    setUpTestEnv();

    Future<void> openPlayer(WidgetTester tester, TestEnv env, Track track) async {
      await pumpApp(tester, env);
      await env.player.playTrack(track);
      await tester.pump();
      await tester.tap(
        find.descendant(
          of: find.byType(PlayerBar),
          matching: find.text(track.title),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('a track nobody has looked lyrics up for gets looked up',
        (tester) async {
      // The panel used to say "Looking for lyrics" while nothing was looking:
      // the only lookup ever made was the one the download queue ran when the
      // audio landed, so anything imported before that worked sat there being
      // not-searched-for, behind a button the user had to know to press.
      final env = testEnv;
      final track = env.addTrack(title: 'Nightcall', downloaded: true);
      env.lyrics.result = Lyrics(
        trackId: track.id,
        source: 'lrclib',
        fetchedAt: DateTime.now().toUtc(),
        plainText: 'The words',
      );

      await openPlayer(tester, env, track);
      await tester.pumpAndSettle();

      expect(env.lyrics.findCalls, 1);
      expect(find.text('The words'), findsOneWidget);
      expect(env.library.lyrics(track.id)?.plainText, 'The words');
    });

    testWidgets('a miss is remembered rather than searched for forever',
        (tester) async {
      final env = testEnv;
      final track = env.addTrack(title: 'Nightcall', downloaded: true);
      env.lyrics.result = null;

      await openPlayer(tester, env, track);
      await tester.pumpAndSettle();

      expect(env.lyrics.findCalls, 1);
      expect(find.text('No lyrics found'), findsOneWidget);
      expect(
        env.library.lyricsChecked(track.id),
        isTrue,
        reason: 'a miss is stored so the next play does not re-query',
      );
    });

    testWidgets('a miss can be searched for again by hand', (tester) async {
      final env = testEnv;
      final track = env.addTrack(title: 'Nightcall', downloaded: true);
      env.lyrics.result = null;

      await openPlayer(tester, env, track);
      await tester.pumpAndSettle();

      // The provider was having a bad minute; now it is not.
      env.lyrics.result = Lyrics(
        trackId: track.id,
        source: 'lrclib',
        fetchedAt: DateTime.now().toUtc(),
        plainText: 'Found this time',
      );
      await tester.tap(find.text('Search again'));
      await tester.pumpAndSettle();

      expect(env.lyrics.findCalls, 2);
      expect(find.text('Found this time'), findsOneWidget);
    });

    testWidgets('stored lyrics are shown without another lookup',
        (tester) async {
      final env = testEnv;
      final track = env.addTrack(title: 'Nightcall', downloaded: true);
      env.library.saveLyrics(
        Lyrics(
          trackId: track.id,
          source: 'lrclib',
          fetchedAt: DateTime.now().toUtc(),
          plainText: 'Already here',
        ),
      );

      await openPlayer(tester, env, track);
      await tester.pumpAndSettle();

      expect(env.lyrics.findCalls, 0);
      expect(find.text('Already here'), findsOneWidget);
    });

    testWidgets('synced lyrics follow the playhead', (tester) async {
      final env = testEnv;
      final track = env.addTrack(title: 'Nightcall', downloaded: true);
      env.library.saveLyrics(
        Lyrics.parseLrc(
          '[00:05.00]First line\n[00:30.00]Second line',
          trackId: track.id,
          source: 'lrclib',
        ),
      );

      await openPlayer(tester, env, track);
      await tester.pumpAndSettle();

      expect(find.text('First line'), findsOneWidget);
      expect(find.text('Second line'), findsOneWidget);

      env.engine.emitPosition(const Duration(seconds: 31));
      await tester.pump();

      final active = tester.widget<Text>(find.text('Second line'));
      expect(active.style?.fontWeight, FontWeight.w700);
    });
  });
}
