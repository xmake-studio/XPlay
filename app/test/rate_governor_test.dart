import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/downloads/rate_governor.dart';
import 'package:xplay_core/xplay_core.dart';

/// The control loop that decides how fast the bulk queue may ask.
///
/// It exists because the queue used to run three transfers flat out until
/// YouTube refused, then sit out a block it had just earned. The governor's
/// whole job is to find the rate that does not earn one, without being told
/// what that rate is.
void main() {
  const pressure = RateLimitFailure(service: 'YouTube');
  final unrelated = SourceFailure.regionBlocked(title: 'Song');

  /// A governor on a clock the test moves, that records what it slept for
  /// instead of actually sleeping.
  ({
    RateGovernor governor,
    List<Duration> waits,
    void Function(Duration) advance,
  }) build({
    Duration initial = const Duration(milliseconds: 1000),
    Duration min = const Duration(milliseconds: 200),
    Duration max = const Duration(seconds: 8),
    Duration relaxStep = const Duration(milliseconds: 100),
    int successesPerStep = 2,
    double jitter = 0,
  }) {
    var now = DateTime(2026);
    final waits = <Duration>[];
    final governor = RateGovernor(
      initialSpacing: initial,
      minSpacing: min,
      maxSpacing: max,
      relaxStep: relaxStep,
      successesPerStep: successesPerStep,
      jitter: jitter,
      clock: () => now,
      sleep: (duration) async {
        waits.add(duration);
        // A slept-through wait has to move the clock, or the next slot is
        // booked against a moment that never arrived and nothing is ever
        // spaced.
        now = now.add(duration);
      },
      random: math.Random(1),
    );
    return (governor: governor, waits: waits, advance: (by) => now = now.add(by));
  }

  group('lanes', () {
    test('an interactive request is never made to wait', () async {
      final env = build();
      for (var i = 0; i < 5; i++) {
        await env.governor.acquire('youtube', DownloadLane.interactive);
      }
      expect(env.waits, isEmpty);
    });

    test('the first bulk request goes straight out', () async {
      final env = build();
      await env.governor.acquire('youtube', DownloadLane.bulk);
      expect(env.waits, isEmpty);
    });

    test('later bulk requests are spaced', () async {
      final env = build();
      await env.governor.acquire('youtube', DownloadLane.bulk);
      await env.governor.acquire('youtube', DownloadLane.bulk);
      await env.governor.acquire('youtube', DownloadLane.bulk);

      expect(env.waits, [
        const Duration(milliseconds: 1000),
        const Duration(milliseconds: 1000),
      ]);
    });

    test('a bulk request that arrives after the gap does not wait', () async {
      final env = build();
      await env.governor.acquire('youtube', DownloadLane.bulk);
      env.advance(const Duration(seconds: 5));
      await env.governor.acquire('youtube', DownloadLane.bulk);

      expect(env.waits, isEmpty);
    });

    test('each provider is spaced on its own', () async {
      final env = build();
      await env.governor.acquire('youtube', DownloadLane.bulk);
      await env.governor.acquire('soundcloud', DownloadLane.bulk);

      // Being slowed down by YouTube is no reason to go slowly at SoundCloud,
      // which is the whole reason the queue steers between them.
      expect(env.waits, isEmpty);
    });
  });

  group('finding the rate', () {
    test('being refused halves the rate', () {
      final env = build();
      expect(env.governor.spacingFor('youtube'),
          const Duration(milliseconds: 1000));

      env.governor.noteRefusal('youtube', pressure);
      expect(env.governor.spacingFor('youtube'),
          const Duration(milliseconds: 2000));

      env.governor.noteRefusal('youtube', pressure);
      expect(env.governor.spacingFor('youtube'),
          const Duration(milliseconds: 4000));
    });

    test('the backoff has a ceiling', () {
      final env = build();
      for (var i = 0; i < 10; i++) {
        env.governor.noteRefusal('youtube', pressure);
      }
      expect(env.governor.spacingFor('youtube'), const Duration(seconds: 8));
    });

    test('a clean run relaxes the spacing, a step at a time', () {
      final env = build();
      env.governor.noteRefusal('youtube', pressure);
      expect(env.governor.spacingFor('youtube'),
          const Duration(milliseconds: 2000));

      // Two successes per step, so the first one alone changes nothing.
      env.governor.noteSuccess('youtube');
      expect(env.governor.spacingFor('youtube'),
          const Duration(milliseconds: 2000));

      env.governor.noteSuccess('youtube');
      expect(env.governor.spacingFor('youtube'),
          const Duration(milliseconds: 1900));
    });

    test('relaxing stops at the floor', () {
      final env = build(initial: const Duration(milliseconds: 250));
      for (var i = 0; i < 20; i++) {
        env.governor.noteSuccess('youtube');
      }
      expect(env.governor.spacingFor('youtube'),
          const Duration(milliseconds: 200));
    });

    test('a refusal resets the run of successes', () {
      final env = build();
      env.governor.noteRefusal('youtube', pressure);
      env.governor.noteSuccess('youtube');
      env.governor.noteRefusal('youtube', pressure);
      // The single success before the second refusal must not carry over and
      // relax the spacing on the next one.
      env.governor.noteSuccess('youtube');
      expect(env.governor.spacingFor('youtube'),
          const Duration(milliseconds: 4000));
    });

    test('a refused provider is not asked again until the new gap has passed',
        () async {
      final env = build();
      env.governor.noteRefusal('youtube', pressure);
      await env.governor.acquire('youtube', DownloadLane.bulk);

      // Not the old spacing: requests booked under it are exactly the ones
      // that would land on a provider that has just said stop.
      expect(env.waits, [const Duration(milliseconds: 2000)]);
    });

    test('a failure that is not about rate leaves the pace alone', () {
      final env = build();
      env.governor.noteRefusal('youtube', unrelated);
      expect(env.governor.spacingFor('youtube'),
          const Duration(milliseconds: 1000));
    });

    test('being told to prove it is not a bot is NOT pressure', () {
      // Measured against the live service: this refusal is produced by opening
      // parallel ranges against one stream URL, not by asking too often, and it
      // attaches to the visitor id rather than to the address — a burnt id
      // answered 0 of 5 player calls while ids minted seconds later from the
      // same address answered 3 of 5. YoutubeSource answers it by minting a new
      // id. Treating it as pressure here made the queue crawl for the rest of
      // the night over something a fresh id clears in 300 ms.
      expect(
        RateGovernor.isPressure(SourceFailure.signInRequired(title: 'abc')),
        isFalse,
      );
      expect(RateGovernor.isPressure(unrelated), isFalse);
    });

    test('a real rate limit is still pressure', () {
      expect(
        RateGovernor.isPressure(const RateLimitFailure(service: 'YouTube')),
        isTrue,
      );
    });

    test('being told to prove it is not a bot leaves the pace alone', () {
      final env = build();
      env.governor.noteRefusal(
        'youtube',
        SourceFailure.signInRequired(title: 'abc'),
      );
      expect(env.governor.spacingFor('youtube'),
          const Duration(milliseconds: 1000));
    });
  });

  group('jitter', () {
    test('waits land either side of the spacing but stay near it', () async {
      final env = build(jitter: 0.3);
      final seen = <Duration>[];
      for (var i = 0; i < 40; i++) {
        await env.governor.acquire('youtube', DownloadLane.bulk);
        if (env.waits.isNotEmpty) seen.add(env.waits.removeLast());
      }

      expect(seen, isNotEmpty);
      for (final wait in seen) {
        expect(wait.inMilliseconds, greaterThanOrEqualTo(700));
        expect(wait.inMilliseconds, lessThanOrEqualTo(1300));
      }
      // Randomised, not merely offset.
      expect(seen.toSet().length, greaterThan(1));
    });
  });

  group('being switched off', () {
    test('a disabled governor never waits and never learns', () async {
      final env = build();
      env.governor.enabled = false;

      await env.governor.acquire('youtube', DownloadLane.bulk);
      await env.governor.acquire('youtube', DownloadLane.bulk);
      env.governor.noteRefusal('youtube', pressure);

      expect(env.waits, isEmpty);
      expect(env.governor.spacingFor('youtube'),
          const Duration(milliseconds: 1000));
    });
  });

  group('remembering across launches', () {
    test('the learned spacing survives a round trip', () {
      final env = build();
      env.governor.noteRefusal('youtube', pressure);

      final restored = build();
      restored.governor.restore(env.governor.toJson());

      expect(restored.governor.spacingFor('youtube'),
          const Duration(milliseconds: 2000));
    });

    test('a stored value outside the current bounds is ignored', () {
      final env = build();
      // Written by a build with a different ceiling, or hand-edited.
      env.governor.restore({'youtube': 900000});
      expect(env.governor.spacingFor('youtube'),
          const Duration(milliseconds: 1000));
    });

    test('waking releases the booked slot but keeps the pace', () async {
      final env = build();
      env.governor.noteRefusal('youtube', pressure);
      env.governor.wake();

      await env.governor.acquire('youtube', DownloadLane.bulk);
      expect(env.waits, isEmpty, reason: 'the next request goes now');
      expect(env.governor.spacingFor('youtube'),
          const Duration(milliseconds: 2000),
          reason: 'but the refusal was real and is not forgotten');
    });
  });
}
