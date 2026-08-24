@Tags(['manual'])
library;

// What it prints is the result; run it by hand when playlists stop importing.
// ignore_for_file: avoid_print

import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/sources/youtube_source.dart';

/// Checks that public playlists actually list.
///
/// Worth its own test because of how this failure presents. The extractor's
/// playlist reader walks the ordinary web pages, which YouTube answers with a
/// wall; it does not fail loudly when it hits that, it simply yields no
/// videos — and "no videos" is indistinguishable from a playlist that really is
/// private. Every public playlist in the world was therefore reported as
/// "That YouTube playlist is private", which sends the user looking at their
/// account rather than at the network.
///
/// ```
/// flutter test test/manual/playlist_probe_test.dart --tags manual --run-skipped
/// ```
void main() {
  test('public playlists list rather than reporting themselves private',
      () async {
    final source = YoutubeSource();
    addTearDown(source.close);

    // Channel upload playlists, which are public, enormous and not going away.
    const candidates = {
      'Google Developers': 'UU_x5XG1OV2P6uZZ5FSM9Ttw',
      'Blender': 'UUSMOQeBJ2RAnuFungnQOxLg',
      'NASA': 'UULA_DiR1FfKNvjuUpBHmylQ',
    };

    var listed = 0;
    for (final entry in candidates.entries) {
      try {
        final collection = await source.collection(
          'https://www.youtube.com/playlist?list=${entry.value}',
        );
        print('OK   ${entry.key}: "${collection.title}" '
            '${collection.tracks.length} tracks');
        expect(collection.tracks, isNotEmpty);
        listed++;
      } on Object catch (error) {
        print('FAIL ${entry.key}: $error');
      }
    }

    expect(listed, candidates.length,
        reason: 'a public playlist failed to list');
  }, timeout: const Timeout(Duration(minutes: 5)));
}
