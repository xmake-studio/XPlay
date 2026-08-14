import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/downloads/pacer.dart';

/// The throttle that keeps a bulk transfer near playback speed.
///
/// The request rate is only half of what gets an address flagged; the other
/// half is reading a two-hour file in nine seconds, which is not a shape
/// playback produces. This holds the transfer to a multiple of realtime
/// without buffering or dropping anything.
void main() {
  /// A pacer on a clock the test moves, recording its waits rather than
  /// sitting them out.
  ({BytePacer pacer, List<Duration> waits}) build({
    required int bytesPerSecond,
    Duration burst = const Duration(seconds: 2),
  }) {
    var now = DateTime(2026);
    final waits = <Duration>[];
    final pacer = BytePacer(
      bytesPerSecond: bytesPerSecond,
      burst: burst,
      clock: () => now,
      sleep: (duration) async {
        waits.add(duration);
        now = now.add(duration);
      },
    );
    return (pacer: pacer, waits: waits);
  }

  Stream<List<int>> chunks(int count, int size) =>
      Stream.fromIterable([for (var i = 0; i < count; i++) List.filled(size, 7)]);

  test('every byte comes through, in order and unchanged', () async {
    final env = build(bytesPerSecond: 1000);
    final source = Stream.fromIterable([
      [1, 2, 3],
      [4, 5],
      [6],
    ]);

    final out = await env.pacer.pace(source).expand((chunk) => chunk).toList();
    expect(out, [1, 2, 3, 4, 5, 6]);
  });

  test('a transfer inside the burst allowance is never held up', () async {
    // Two seconds of allowance at 1000 B/s is 2000 bytes.
    final env = build(bytesPerSecond: 1000);
    await env.pacer.pace(chunks(4, 400)).drain<void>();

    expect(env.waits, isEmpty);
  });

  test('the average rate is held once past the allowance', () async {
    final env = build(bytesPerSecond: 1000);
    // 10 000 bytes: 2000 free, 8000 to be paid for at 1000 B/s = 8 s.
    await env.pacer.pace(chunks(10, 1000)).drain<void>();

    final total = env.waits.fold(Duration.zero, (sum, wait) => sum + wait);
    expect(total, const Duration(seconds: 8));
  });

  test('the rate does not depend on how the bytes are packeted', () async {
    final coarse = build(bytesPerSecond: 1000);
    await coarse.pacer.pace(chunks(8, 1000)).drain<void>();

    final fine = build(bytesPerSecond: 1000);
    await fine.pacer.pace(chunks(800, 10)).drain<void>();

    Duration sum(List<Duration> waits) =>
        waits.fold(Duration.zero, (total, wait) => total + wait);

    // A pacer that slept a fixed time per chunk would be a hundred times
    // slower on the second one.
    expect(sum(fine.waits), sum(coarse.waits));
  });

  test('a slow source is never sped up, and is not made to wait', () async {
    final env = build(bytesPerSecond: 1000);
    // Bytes arriving well under the limit owe nothing, even past the burst.
    final controller = StreamController<List<int>>();
    final done = env.pacer.pace(controller.stream).drain<void>();

    for (var i = 0; i < 5; i++) {
      controller.add(List.filled(100, 1));
    }
    await controller.close();
    await done;

    expect(env.waits, isEmpty);
  });

  group('deriving the rate from a stream', () {
    test('a bitrate and a multiple give bytes per second', () {
      // 160 kbps is 20 000 B/s; six times that is 120 000.
      final pacer = BytePacer.forStream(bitrateKbps: 160, multiplier: 6);
      expect(pacer!.bytesPerSecond, 120000);
    });

    test('no bitrate means no pacing rather than a guessed one', () {
      expect(BytePacer.forStream(bitrateKbps: 0, multiplier: 6), isNull);
    });

    test('an unpaced setting means no pacer', () {
      expect(BytePacer.forStream(bitrateKbps: 160, multiplier: 0), isNull);
    });
  });
}
