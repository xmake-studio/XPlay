import 'dart:async';
import 'dart:math' as math;

/// Holds a transfer near a chosen byte rate.
///
/// ## Why a download is deliberately slowed down
///
/// The request rate is only half of what gets an address flagged. The other
/// half is the shape of the transfer itself: a player pulls a stream at
/// roughly the rate it plays, in the pauses between filling its buffer, while
/// a downloader pulls the whole file as fast as the link allows. Reading two
/// hours of audio in nine seconds is not something playback ever looks like,
/// and it is visible without any need to know who is asking.
///
/// So the bulk lane spends some of its enormous slack — nobody is waiting on
/// any single track in a thousand-track import — on looking ordinary. A few
/// times realtime still finishes a track in well under a minute and finishes
/// the queue overnight, which is the only deadline that exists here.
///
/// The interactive lane is never paced. Somebody is watching that one.
///
/// ## How the rate is held
///
/// A schedule, not a sleep per chunk. Each chunk is measured against where the
/// transfer *should* be by now, and the wait is whatever it is running ahead
/// by. Chunks arrive in whatever sizes the socket feels like, so anything that
/// paused for a fixed time per chunk would hold a completely different rate
/// depending on packet size.
///
/// Awaiting inside the stream is what does the work: it pauses the underlying
/// subscription, the socket buffer fills, and the sender slows down on its
/// own. Nothing is buffered here and nothing is dropped.
class BytePacer {
  BytePacer({
    required this.bytesPerSecond,
    DateTime Function() clock = DateTime.now,
    Future<void> Function(Duration) sleep = _realSleep,
    Duration burst = const Duration(seconds: 2),
  })  : _now = clock,
        _sleep = sleep,
        _burst = burst;

  /// A pacer for a stream of [bitrateKbps], running at [multiplier] × the
  /// speed it would be played back at.
  ///
  /// Returns null when there is nothing to hold to: a provider that does not
  /// report a bitrate gives no realtime to be a multiple of, and guessing one
  /// would throttle a transfer by an arbitrary amount.
  static BytePacer? forStream({
    required int bitrateKbps,
    required double multiplier,
    DateTime Function() clock = DateTime.now,
    Future<void> Function(Duration) sleep = _realSleep,
  }) {
    if (bitrateKbps <= 0 || multiplier <= 0) return null;
    // Kilobits decimal, the unit bitrates are quoted in, over eight for bytes.
    final realtime = bitrateKbps * 1000 / 8;
    return BytePacer(
      bytesPerSecond: math.max(1, (realtime * multiplier).round()),
      clock: clock,
      sleep: sleep,
    );
  }

  static Future<void> _realSleep(Duration duration) =>
      Future<void>.delayed(duration);

  final int bytesPerSecond;

  final DateTime Function() _now;
  final Future<void> Function(Duration) _sleep;

  /// How far ahead of schedule the transfer may run before it is held back.
  ///
  /// Without a little slack every transfer starts with a stall: the first
  /// chunk is by definition the whole budget for its own arrival, and pausing
  /// on it makes a small file take the full paced time for no benefit. Two
  /// seconds of audio is small enough not to matter and large enough that
  /// short files and range boundaries pass through untouched.
  final Duration _burst;

  /// Wraps [source], releasing its bytes no faster than [bytesPerSecond].
  Stream<List<int>> pace(Stream<List<int>> source) async* {
    final allowance = bytesPerSecond * _burst.inMilliseconds ~/ 1000;
    DateTime? started;
    var sent = 0;

    await for (final chunk in source) {
      // Started on the first byte rather than on subscription: resolving a
      // manifest can take a second or two, and counting that against the
      // schedule would hand the transfer a head start it then spends.
      started ??= _now();
      sent += chunk.length;
      yield chunk;

      final owed = sent - allowance;
      if (owed <= 0) continue;

      final due = started.add(
        Duration(microseconds: owed * 1000000 ~/ bytesPerSecond),
      );
      final wait = due.difference(_now());
      if (wait > Duration.zero) await _sleep(wait);
    }
  }
}
