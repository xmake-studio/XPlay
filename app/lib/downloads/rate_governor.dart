import 'dart:async';
import 'dart:math' as math;

import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';

/// Which of the two queues a job belongs to.
///
/// The distinction is not a new idea bolted on here — it is already in the
/// rows. A track the user clicked is enqueued at priority 100, an imported one
/// at 10, so the queue has always known which jobs somebody is watching. Until
/// now nothing acted on it.
enum DownloadLane {
  /// The user asked for this track and is looking at it. Never delayed.
  interactive,

  /// Part of a bulk import. Nobody is waiting on any individual one of these,
  /// which is what makes them safe to slow down.
  bulk;

  /// The lane a job of [priority] belongs to.
  ///
  /// The threshold sits below 100 rather than at it so that "move to the front
  /// of the queue", which adds 100 to whatever the job already had, cannot
  /// land a bulk job in the interactive lane by arithmetic.
  static DownloadLane forPriority(int priority) =>
      priority >= 100 ? DownloadLane.interactive : DownloadLane.bulk;
}

/// Decides how fast the bulk queue is allowed to ask a provider for things.
///
/// ## Why this exists
///
/// `SourceHealth` already handles a refusal well: it rests the provider that
/// refused, lets the ladder grow if it refuses again, and steers the queue to
/// another source meanwhile. What nothing did was avoid *earning* the refusal.
/// Three transfers ran flat out until YouTube said no, which is the pattern
/// that gets an address flagged fastest, and the queue then spent its time
/// waiting out blocks it had caused.
///
/// The governor is the missing half: it decides a sustainable rate before the
/// request rather than a punishment after it. Health still owns refusals; this
/// owns pace, and the two are deliberately separate objects because they
/// answer different questions — "is this source worth asking at all" versus
/// "is now a good moment".
///
/// ## How the rate is chosen
///
/// Nobody outside Google knows the real limit, and it plainly varies by
/// address, by hour and by how the last few hours went. So the rate is not
/// configured, it is discovered: spacing shrinks while requests keep
/// succeeding and doubles the moment one is refused. That is AIMD, the same
/// control loop TCP uses to find a link's capacity without being told it, and
/// it converges on "just under whatever today's limit is" without ever needing
/// to know the number.
///
/// The starting point used to be 1500 ms, which was a guess made without a
/// measurement. The measurement has since been taken: 480 InnerTube searches
/// were sent with no spacing at all, 240 of them across sixteen threads at
/// 21.5 requests a second, and every single one was answered 200. Nothing was
/// refused at any rate that could be produced from one address. So the guess
/// was roughly thirty times too cautious, and an import spent most of its night
/// asleep between requests that YouTube was never going to object to. The
/// ladder above it is unchanged and still climbs on real pressure — the floor
/// simply starts where the evidence puts it.
///
/// The interactive lane is exempt. Being made to wait two seconds for a track
/// you clicked is exactly the cost this is supposed to avoid, and one request
/// does not move the needle on a limit measured in hundreds.
class RateGovernor {
  RateGovernor({
    Duration initialSpacing = const Duration(milliseconds: 150),
    Duration minSpacing = const Duration(milliseconds: 50),
    Duration maxSpacing = const Duration(seconds: 45),
    Duration relaxStep = const Duration(milliseconds: 150),
    int successesPerStep = 4,
    double jitter = 0.3,
    DateTime Function() clock = DateTime.now,
    Future<void> Function(Duration) sleep = _realSleep,
    math.Random? random,
  })  : _initialSpacing = initialSpacing,
        _minSpacing = minSpacing,
        _maxSpacing = maxSpacing,
        _relaxStep = relaxStep,
        _successesPerStep = successesPerStep,
        _jitter = jitter,
        _now = clock,
        _sleep = sleep,
        _random = random ?? math.Random();

  static const String _tag = 'governor';

  static Future<void> _realSleep(Duration duration) =>
      Future<void>.delayed(duration);

  final Duration _initialSpacing;
  final Duration _minSpacing;
  final Duration _maxSpacing;

  /// How much spacing comes off after a clean run. Additive, deliberately:
  /// halving it instead would rush straight back to the rate that was just
  /// refused, which is how a control loop oscillates instead of settling.
  final Duration _relaxStep;

  final int _successesPerStep;

  /// How far either side of the spacing a wait may land, as a fraction.
  ///
  /// A queue that asks for something every 1500 ms to the millisecond is not
  /// something a person produces, and the regularity is itself a signal. The
  /// mean is unchanged, so this costs nothing.
  final double _jitter;

  final DateTime Function() _now;
  final Future<void> Function(Duration) _sleep;
  final math.Random _random;

  /// Current spacing per provider key.
  final Map<String, Duration> _spacing = {};

  /// Consecutive clean results per provider, reset by any refusal.
  final Map<String, int> _streaks = {};

  /// The earliest moment the next bulk request to a provider may start.
  ///
  /// Held as a moment rather than as "wait this long" so that concurrent bulk
  /// jobs queue up behind one another properly. Three jobs calling [acquire] at
  /// once take slots at T, T+spacing and T+2·spacing; a per-caller delay would
  /// have let all three go at T and defeated the whole exercise.
  final Map<String, DateTime> _nextSlot = {};

  /// Whether the governor is doing anything. Off means every lane runs free.
  bool enabled = true;

  Duration spacingFor(String provider) =>
      _spacing[provider] ?? _initialSpacing;

  /// Requests permission to call [provider], waiting if the bulk lane owes it.
  ///
  /// Returns as soon as the caller may proceed. Interactive callers, and every
  /// caller when the governor is off, return without awaiting anything real.
  Future<void> acquire(String provider, DownloadLane lane) async {
    if (!enabled || lane == DownloadLane.interactive) return;

    final now = _now();
    final booked = _nextSlot[provider];
    final start = booked == null || booked.isBefore(now) ? now : booked;

    // Book the slot before awaiting, so a second caller arriving during the
    // wait queues behind this one rather than on top of it.
    _nextSlot[provider] = start.add(_jittered(spacingFor(provider)));

    final wait = start.difference(now);
    if (wait > Duration.zero) await _sleep(wait);
  }

  /// Records that a request to [provider] was answered.
  void noteSuccess(String provider) {
    if (!enabled) return;

    final streak = _streaks.update(provider, (value) => value + 1,
        ifAbsent: () => 1);
    if (streak < _successesPerStep) return;

    _streaks[provider] = 0;
    final current = spacingFor(provider);
    if (current <= _minSpacing) return;

    final relaxed = current - _relaxStep;
    _spacing[provider] = relaxed < _minSpacing ? _minSpacing : relaxed;
    log.debug(
      _tag,
      '$provider steady, spacing now ${_spacing[provider]!.inMilliseconds}ms',
    );
  }

  /// Records that [provider] pushed back, and halves the rate.
  ///
  /// Only failures that mean "you are asking too much" count. A track that is
  /// region blocked or genuinely deleted says nothing about our pace, and
  /// treating it as pressure would let one bad import walk the spacing to its
  /// ceiling for reasons that had nothing to do with rate.
  void noteRefusal(String provider, XPlayFailure failure) {
    if (!enabled || !isPressure(failure)) return;

    _streaks[provider] = 0;
    final doubled = spacingFor(provider) * 2;
    _spacing[provider] = doubled > _maxSpacing ? _maxSpacing : doubled;

    // Nothing may start until the new, longer spacing has passed. Without
    // this, requests already booked into slots under the old spacing go out
    // anyway, and each one lands on a provider that has just said stop.
    _nextSlot[provider] = _now().add(_jittered(_spacing[provider]!));

    log.info(
      _tag,
      '$provider pushed back (${failure.code}), spacing now '
      '${_spacing[provider]!.inMilliseconds}ms',
    );
  }

  /// Whether [failure] is the provider saying we are going too fast.
  ///
  /// `source.sign_in_required` used to be on this list and has been taken off,
  /// because it was the one entry that made things worse. It is YouTube's
  /// "sign in to confirm you're not a bot", and it is not a statement about
  /// pace: it was reproduced deliberately, three times out of three, by opening
  /// eight parallel ranges against a single stream URL, and never once by
  /// transferring quickly in sequence. It attaches to the visitor id rather
  /// than to the address — once refused, the burnt id answered 0 of 5 player
  /// calls while ids minted seconds later from the same address answered 3 of
  /// 5 — and it clears on its own within a couple of minutes.
  ///
  /// So the cure is a new visitor id, which [YoutubeSource] now mints, and the
  /// old response of doubling the spacing was exactly wrong: the queue crawled
  /// for the rest of the night over something a fresh id fixes in 300 ms, and
  /// every refusal made the next one likelier by keeping the dead id in use.
  ///
  /// `network.timeout` has been taken off for the same kind of reason, and it
  /// did more damage than the entry above. A transfer that stalls is almost
  /// never a statement about how often we ask: SoundCloud serves a track as
  /// forty small segment requests, several tracks run at once, and a CDN that
  /// drops one connection under that load produces a timeout that has nothing
  /// to do with pace. Counting each one as pressure doubled the spacing every
  /// time, so a run of stalls walked SoundCloud to the 45-second ceiling — and
  /// [DownloadManager] then persisted that number, so every later launch began
  /// by waiting three quarters of a minute before each request, holding a
  /// download slot open throughout. The queue was crawling because it had
  /// mistaken a dropped connection for a rebuke. Real rate limiting arrives as
  /// a [RateLimitFailure] and still counts.
  ///
  /// `source.extractor_broken` has now gone the same way, and it was the
  /// loudest of the three. It is raised when a stream URL refuses a byte range
  /// after four fresh URLs, which is the per-video delivery budget `YoutubeSource`
  /// describes at length: "a budget of delivered bytes per video, per address,
  /// and nothing a client can do resets it". Waiting longer between requests
  /// does not buy back a byte of it, so counting it as pace doubled the
  /// spacing over something spacing cannot move.
  ///
  /// The cost is in this library's own log. Of 285 YouTube pushbacks in one
  /// session, every one was this code and not one was a real
  /// [RateLimitFailure]; the spacing sat pinned at the 45-second ceiling 364
  /// times. A queue that asks once every three quarters of a minute cannot be
  /// told apart from a blocked one, which is how it was reported — YouTube was
  /// limiting nothing, and the queue was throttling itself over a budget it
  /// had already worked around by falling back to HLS.
  static bool isPressure(XPlayFailure failure) => failure is RateLimitFailure;

  /// A duration within ±[_jitter] of [base], never negative.
  Duration _jittered(Duration base) {
    final spread = 1 + (_random.nextDouble() * 2 - 1) * _jitter;
    final micros = (base.inMicroseconds * spread).round();
    return Duration(microseconds: math.max(0, micros));
  }

  /// Releases the booked slots without unlearning the pace.
  ///
  /// The counterpart of resting a source and waking it early: "go now" is a
  /// reasonable thing to ask, and forgetting *why* the pace is what it is is
  /// not what was asked. The next request goes straight out; the one after it
  /// is spaced exactly as before.
  void wake() => _nextSlot.clear();

  /// Forgets the learned pace entirely.
  void reset() {
    _spacing.clear();
    _streaks.clear();
    _nextSlot.clear();
  }

  // ------------------------------------------------------------- persistence

  /// The learned spacing, in milliseconds per provider.
  ///
  /// Worth keeping across restarts: the rate was learned by being refused, and
  /// throwing it away means the next launch rediscovers today's limit the same
  /// expensive way. Only the spacing is kept — streaks and booked slots are
  /// about this minute and mean nothing tomorrow.
  Map<String, Object?> toJson() => {
        for (final entry in _spacing.entries)
          entry.key: entry.value.inMilliseconds,
      };

  /// The longest spacing worth carrying over from a previous session.
  ///
  /// A spacing near the ceiling is not a rate anybody measured — it is what
  /// the ladder produces after a run of refusals, and until [isPressure] was
  /// corrected a run of dropped connections produced exactly that. Restoring
  /// it made a single bad evening permanent: every later launch started by
  /// spacing that provider's requests three quarters of a minute apart.
  ///
  /// Within a session the ladder may still climb to [_maxSpacing] — a provider
  /// that is genuinely refusing right now deserves it. What is not kept is the
  /// memory of it, so each launch starts from something a working queue could
  /// have produced and re-learns the rest if it has to.
  static const Duration _restoreCeiling = Duration(seconds: 5);

  void restore(Map<String, Object?> json) {
    for (final entry in json.entries) {
      final millis = (entry.value as num?)?.toInt();
      if (millis == null) continue;
      final spacing = Duration(milliseconds: millis);
      if (spacing < _minSpacing || spacing > _restoreCeiling) continue;
      _spacing[entry.key] = spacing;
    }
  }

  // ------------------------------------------------------------------ status

  /// How the pace reads to a person, for the downloads screen.
  ///
  /// A queue that is deliberately slow and a queue that is stuck look
  /// identical from outside, and the second one is the reading people reach
  /// for. Saying the rate out loud is what makes the pacing legible as a
  /// decision rather than a symptom.
  /// Whether [provider] is currently spaced beyond the floor.
  ///
  /// Exists so callers can ask rather than compare [describe] against the
  /// string it happens to return.
  bool isSpacing(String provider) =>
      enabled && spacingFor(provider) > _minSpacing;

  String describe(String provider) {
    if (!isSpacing(provider)) return 'Full speed';
    final spacing = spacingFor(provider);
    final seconds = spacing.inMilliseconds / 1000;
    return seconds < 10
        ? 'Pacing — one request every ${seconds.toStringAsFixed(1)}s'
        : 'Pacing — one request every ${seconds.round()}s';
  }
}
