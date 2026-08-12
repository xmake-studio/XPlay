@Tags(['manual'])
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/sources/soundcloud_source.dart';
import 'package:xplay_core/xplay_core.dart';

/// SoundCloud against the real service.
///
///   flutter test test/manual/soundcloud_live_test.dart --run-skipped
///
/// The offline suite pins the parsing against recorded responses, which cannot
/// catch the one thing most likely to break: the public `client_id` is read
/// out of the web player's JavaScript, and SoundCloud rotates it and reshapes
/// those bundles whenever it likes. This is the test that says whether the
/// fallback source actually works today.
void main() {
  test('finds a track, resolves a stream and reads its first bytes', timeout:
      const Timeout(Duration(minutes: 3)), () async {
    final source = SoundcloudSource();
    addTearDown(source.close);

    final results = await source.search('kavinsky nightcall', limit: 5);
    expect(results, isNotEmpty, reason: 'search returned nothing at all');

    for (final result in results) {
      // ignore: avoid_print
      print('${result.artist} - ${result.title} '
          '(${result.duration.inSeconds}s, ${result.ref.id})');
    }

    // The first result that will actually give up a progressive stream. Not
    // every upload has one: takedowns and subscription-only tracks are normal,
    // and the matcher moves past them the same way.
    for (final result in results) {
      var received = 0;
      try {
        final streams = await source.resolveStreams(result.ref);
        final chosen = StreamCandidate.pickBest(streams, AudioQuality.high);
        expect(chosen, isNotNull);
        // ignore: avoid_print
        print('chose $chosen for ${result.title}');

        var chunks = 0;
        await for (final chunk in source.download(result.ref, chosen!)) {
          received += chunk.length;
          if (++chunks % 20 == 0) {
            // ignore: avoid_print
            print('  ... $received bytes');
          }
          // Enough to prove the link resolved and serves real audio.
          if (received > 64 * 1024) break;
        }
      } on XPlayFailure catch (failure) {
        // Takedowns, encrypted-only uploads and transcodings the service
        // declines to serve are all normal. The queue moves past them the
        // same way this does.
        // ignore: avoid_print
        print('  skipped ${result.title}: ${failure.code}');
        continue;
      }

      expect(received, greaterThan(64 * 1024));
      return;
    }

    fail('no result offered a downloadable stream');
  });
}
