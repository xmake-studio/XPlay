import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/sources/source_health.dart';
import 'package:xplay_core/xplay_core.dart';

/// The per-source circuit breaker.
///
/// It exists because of a measurement: over one overnight queue, 706 of about
/// 800 attempts to match a track began by asking YouTube, waited out a socket
/// timeout or collected a 429, and only then asked SoundCloud — which
/// answered. Nothing remembered the refusal, so every track paid for it again.
void main() {
  const refusal = RateLimitFailure(service: 'YouTube');

  /// A clock a test can move.
  ({SourceHealth health, void Function(Duration) advance}) build() {
    var now = DateTime(2026);
    final health = SourceHealth(
      ladder: const [
        Duration(seconds: 30),
        Duration(minutes: 2),
        Duration(minutes: 5),
      ],
      clock: () => now,
    );
    return (health: health, advance: (by) => now = now.add(by));
  }

  test('a source is available until it refuses', () {
    final (:health, :advance) = build();

    expect(health.isAvailable('youtube'), isTrue);
    health.noteRefusal('youtube', refusal);
    expect(health.isAvailable('youtube'), isFalse);
    expect(health.remainingFor('youtube'), const Duration(seconds: 30));
  });

  test('one source refusing says nothing about the others', () {
    final (:health, :advance) = build();

    health.noteRefusal('youtube', refusal);

    expect(health.isAvailable('soundcloud'), isTrue);
    expect(
      health.allResting(const ['youtube', 'soundcloud']),
      isFalse,
      reason: 'the queue only stops when there is nowhere left to fetch from',
    );
  });

  test('the rest ends on its own', () {
    final (:health, :advance) = build();

    health.noteRefusal('youtube', refusal);
    advance(const Duration(seconds: 31));

    expect(health.isAvailable('youtube'), isTrue);
    expect(health.remainingFor('youtube'), isNull);
  });

  test('each fresh refusal rests it longer', () {
    final (:health, :advance) = build();

    health.noteRefusal('youtube', refusal);
    advance(const Duration(seconds: 31));
    health.noteRefusal('youtube', refusal);
    expect(health.remainingFor('youtube'), const Duration(minutes: 2));

    advance(const Duration(minutes: 3));
    health.noteRefusal('youtube', refusal);
    expect(health.remainingFor('youtube'), const Duration(minutes: 5));

    // The ladder does not grow past its last rung.
    advance(const Duration(minutes: 6));
    health.noteRefusal('youtube', refusal);
    expect(health.remainingFor('youtube'), const Duration(minutes: 5));
  });

  test('refusals arriving during a rest do not extend it', () {
    final (:health, :advance) = build();

    health.noteRefusal('youtube', refusal);
    // Two other jobs were already in flight and land the same refusal. Counted,
    // they would walk a thirty-second pause up to five minutes for what is one
    // event.
    health.noteRefusal('youtube', refusal);
    health.noteRefusal('youtube', refusal);

    expect(health.remainingFor('youtube'), const Duration(seconds: 30));

    advance(const Duration(seconds: 31));
    health.noteRefusal('youtube', refusal);
    expect(health.remainingFor('youtube'), const Duration(minutes: 2));
  });

  test('a run of clean answers walks the ladder back down', () {
    final (:health, :advance) = build();

    health.noteRefusal('youtube', refusal);
    advance(const Duration(seconds: 31));
    health.noteRefusal('youtube', refusal);
    advance(const Duration(minutes: 3));

    // Two strikes stand, so the next refusal would be the third rung: five
    // minutes.
    for (var index = 0; index < 5; index++) {
      health.noteSuccess('youtube');
    }
    health.noteRefusal('youtube', refusal);
    expect(
      health.remainingFor('youtube'),
      const Duration(minutes: 2),
      reason: 'one strike was earned back, so the ladder resumes a rung lower',
    );
  });

  test('waking keeps the strikes, clearing does not', () {
    final (:health, :advance) = build();

    health.noteRefusal('youtube', refusal);
    health.wakeAll();
    expect(health.isAvailable('youtube'), isTrue);
    health.noteRefusal('youtube', refusal);
    expect(
      health.remainingFor('youtube'),
      const Duration(minutes: 2),
      reason: '"try now" does not undo the refusal that happened',
    );

    health.clear();
    health.noteRefusal('youtube', refusal);
    expect(health.remainingFor('youtube'), const Duration(seconds: 30));
  });
}
