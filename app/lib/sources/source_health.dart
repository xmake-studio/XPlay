import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';

/// Remembers which sources are answering and which are not.
///
/// One shared object between the matcher and the download queue, because both
/// of them learn the same fact and neither used to tell the other. An overnight
/// run makes the cost obvious: 706 of about 800 match attempts began by asking
/// YouTube, waiting out a socket timeout or collecting a 429, and only then
/// asking SoundCloud — which answered. Every one of those tracks paid up to a
/// minute to relearn something the previous track had just been told.
///
/// A source that refuses is rested for a while, and the rest gets longer each
/// time it refuses again. The queue does not stop for it: another source
/// covers most of the catalogue, and "slower" is worth a great deal more than
/// "stopped".
class SourceHealth {
  SourceHealth({
    List<Duration>? ladder,
    DateTime Function() clock = DateTime.now,
  })  : _ladder = ladder ?? defaultLadder,
        _now = clock;

  /// How long a source rests after its first, second, third refusal.
  ///
  /// The first step is short deliberately: a single timeout is as likely to be
  /// one bad connection as a block, and thirty seconds is long enough to stop
  /// a queue running into it three times a second while being far too short to
  /// matter if the source was fine all along.
  static const List<Duration> defaultLadder = [
    Duration(seconds: 30),
    Duration(minutes: 2),
    Duration(minutes: 5),
    Duration(minutes: 15),
  ];

  /// Clean answers needed before a source's rest gets shorter again.
  static const int _recoverySuccesses = 5;

  static const String _tag = 'sources';

  final List<Duration> _ladder;
  final DateTime Function() _now;

  final Map<String, DateTime> _restingUntil = {};
  final Map<String, int> _strikes = {};
  final Map<String, int> _successes = {};

  /// Whether [key] is worth asking right now.
  bool isAvailable(String key) => remainingFor(key) == null;

  /// How long until [key] is worth asking again, or null when it is now.
  Duration? remainingFor(String key) {
    final until = _restingUntil[key];
    if (until == null) return null;
    final left = until.difference(_now());
    if (!left.isNegative && left != Duration.zero) return left;
    _restingUntil.remove(key);
    return null;
  }

  /// Whether [key] has refused on every rung of the ladder without recovering.
  ///
  /// A source in this state is not having a bad few minutes: it has been
  /// asked after a thirty-second rest, a two-minute one, a five-minute one and
  /// a quarter of an hour, and said no every time. That is what an endpoint
  /// that moved, or a page that was redesigned, looks like from here. It stays
  /// true until the source answers cleanly often enough to climb back down.
  bool isDown(String key) => (_strikes[key] ?? 0) >= _ladder.length;

  /// Sources currently sitting out, for the downloads screen to name.
  List<String> get resting => [
        for (final key in _restingUntil.keys.toList())
          if (!isAvailable(key)) key,
      ];

  /// Whether every one of [keys] is resting, which is the only state that is
  /// worth stopping the queue for.
  bool allResting(Iterable<String> keys) =>
      keys.isNotEmpty && keys.every((key) => !isAvailable(key));

  /// Records that [key] would not answer.
  ///
  /// A refusal that arrives while the source is already resting does not make
  /// the rest longer. Otherwise a queue with a few hundred tracks already
  /// matched to one provider walks the ladder to its last rung in seconds, and
  /// a thirty-second pause becomes a quarter of an hour for no new reason.
  void noteRefusal(String key, XPlayFailure failure) {
    if (!isAvailable(key)) return;

    _successes[key] = 0;
    final strikes = _strikes.update(key, (value) => value + 1, ifAbsent: () => 1);
    final wait = _ladder[(strikes - 1).clamp(0, _ladder.length - 1)];
    _restingUntil[key] = _now().add(wait);

    log.info(
      _tag,
      '$key refused (${failure.code}), resting it for ${wait.inSeconds}s '
      '(strike $strikes)',
    );
  }

  /// Records that [key] answered.
  void noteSuccess(String key) {
    final strikes = _strikes[key] ?? 0;
    if (strikes == 0) return;

    final streak = _successes.update(key, (value) => value + 1, ifAbsent: () => 1);
    if (streak < _recoverySuccesses) return;

    _successes[key] = 0;
    _strikes[key] = strikes - 1;
    log.info(
      _tag,
      strikes - 1 == 0
          ? '$key is healthy again'
          : '$key recovering (strike ${strikes - 1})',
    );
  }

  /// Forgets everything, because the user asked to try again now.
  void clear() {
    _restingUntil.clear();
    _strikes.clear();
    _successes.clear();
  }

  /// Ends the rest for every source without forgetting the strikes.
  ///
  /// "Try sooner than you were going to" — the refusals were real, so the next
  /// one picks up the ladder where it left off.
  void wakeAll() => _restingUntil.clear();
}
