import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/sources/source_models.dart';
import 'package:xplay/sources/title_parser.dart';
import 'package:xplay/ui/navigation.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';
import 'support/pump.dart';

/// Puts one mis-matched track in the library and checks it.
///
/// The whole screen is downstream of a scan having run, so every test here
/// starts by running one — against the fake source, so no network is involved.
Future<Track> _flagOne(
  TestEnv env, {
  String title = 'UTOPIA - slowed',
  String artist = 'LXST CXNTURY',
  String upload = 'LXST CXNTURY - UTOPIA',
  String channel = 'WHY Z MUSIC',
}) async {
  final track = env.addTrack(
    id: 'wrong',
    title: title,
    artist: artist,
    downloaded: true,
    source: const SourceRef(provider: 'youtube', id: 'video'),
  );
  env.library.claimSource(
    track.id,
    const SourceRef(provider: 'spotify', id: 'spotify-1'),
  );

  final parsed = TitleParser.parse(upload, uploader: channel);
  env.audio.detailsById['video'] = SourceTrack(
    ref: const SourceRef(provider: 'youtube', id: 'video'),
    title: parsed.title,
    artist: parsed.artist,
    duration: Duration.zero,
    variant: parsed.variant,
    uploaderName: channel,
  );

  await env.services.matchAudit.scanAll();
  return track;
}

void main() {
  // Built in `setUp`, not in the test body: `testWidgets` runs its body in a
  // fake-async zone where the real file I/O behind the media root never
  // completes. See [setUpTestEnv].
  setUpTestEnv();

  testWidgets('the tab badges how many recordings look wrong', (tester) async {
    final env = testEnv;
    await _flagOne(env);

    await pumpApp(tester, env);
    await goToSection(tester, AppSection.downloads);

    expect(find.text('Queue'), findsOneWidget);
    expect(find.text('Wrong matches'), findsOneWidget);
    // The badge is the only thing in the app that says the library may be
    // holding the wrong music, so it has to be on screen without being asked.
    expect(find.text('1'), findsOneWidget);
  });

  testWidgets('a row shows what was wanted and what was downloaded',
      (tester) async {
    final env = testEnv;
    await _flagOne(env);

    await pumpApp(tester, env);
    await goToSection(tester, AppSection.downloads);
    await tester.tap(find.text('Wrong matches'));
    await tester.pump();

    // Both halves of the disagreement, which is the entire point of the row:
    // neither line settles anything on its own.
    expect(find.text('LXST CXNTURY — UTOPIA - slowed'), findsOneWidget);
    expect(find.textContaining('UTOPIA'), findsWidgets);
    expect(find.textContaining('WHY Z MUSIC'), findsOneWidget);
    expect(find.text('Wrong version'), findsWidgets);
  });

  testWidgets('keeping a row takes it off the list', (tester) async {
    final env = testEnv;
    await _flagOne(env);

    await pumpApp(tester, env);
    await goToSection(tester, AppSection.downloads);
    await tester.tap(find.text('Wrong matches'));
    await tester.pump();
    expect(find.text('LXST CXNTURY — UTOPIA - slowed'), findsOneWidget);

    await tester.tap(find.widgetWithIcon(IconButton, Icons.check));
    await tester.pump();

    expect(find.text('LXST CXNTURY — UTOPIA - slowed'), findsNothing);
    expect(find.text('Everything checks out'), findsOneWidget);
  });

  testWidgets('an unchecked library is invited to run the check',
      (tester) async {
    final env = testEnv;

    final track = env.addTrack(
      id: 'matched',
      downloaded: true,
      source: const SourceRef(provider: 'youtube', id: 'video'),
    );
    env.library.claimSource(
      track.id,
      const SourceRef(provider: 'spotify', id: 'spotify-1'),
    );

    await pumpApp(tester, env);
    await goToSection(tester, AppSection.downloads);
    await tester.tap(find.text('Wrong matches'));
    await tester.pump();

    expect(find.text('Check what was downloaded'), findsOneWidget);
    // Says how much it is about to do before it does it.
    expect(find.text('Check 1 track'), findsWidgets);
  });

  testWidgets('a library nobody matched anything for says so', (tester) async {
    final env = testEnv;
    // Added from a search: the user picked this upload, so it is not the
    // audit's to judge and the screen must not imply otherwise.
    env.addTrack(id: 'chosen', downloaded: true);

    await pumpApp(tester, env);
    await goToSection(tester, AppSection.downloads);
    await tester.tap(find.text('Wrong matches'));
    await tester.pump();

    expect(find.text('Nothing to check'), findsOneWidget);
  });

  testWidgets('the library menu jumps straight to the findings',
      (tester) async {
    final env = testEnv;
    await _flagOne(env);

    await pumpApp(tester, env);
    await tester.tap(find.byTooltip('Library options'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Wrong matches (1 track)'));
    await tester.pumpAndSettle();

    expect(find.text('LXST CXNTURY — UTOPIA - slowed'), findsOneWidget);
  });
}
