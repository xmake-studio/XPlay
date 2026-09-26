import 'package:flutter/foundation.dart';
import 'package:xplay_core/xplay_core.dart';

/// What one source had to say about one track, kept after the attempt ended.
///
/// The queue learns a great deal in a single run — that YouTube is refusing
/// this address, that SoundCloud has never heard of this song, that Bandcamp
/// has it but will not stream it — and until this existed every bit of it was
/// forgotten when the process ended, and most of it within the run: the maps
/// that held it are bounded, per-process and keyed by recording rather than by
/// track.
///
/// The cost of forgetting is paid twice.
///
/// First by the queue. "Retry all failed" on a library that has been through a
/// bad afternoon asks every source about every track again from nothing —
/// hundreds of searches whose answers were already known, against providers
/// that are refusing precisely because they have been asked too much. Adding
/// sources makes it worse rather than better: each new one multiplies the size
/// of the question.
///
/// Second by the user, who is shown "Nothing found" and has no way to learn
/// whether that means the song does not exist, or that the one catalogue with
/// it in was resting at the time. That distinction is the whole difference
/// between a dead end and a wait, and it is what the downloads screen now
/// reads out of these rows.
@immutable
class SourceAttempt {
  const SourceAttempt({
    required this.trackId,
    required this.provider,
    required this.label,
    required this.code,
    required this.message,
    required this.permanent,
    required this.at,
  });

  /// Builds the record of [failure] against [provider].
  factory SourceAttempt.from({
    required String trackId,
    required String provider,
    required String label,
    required XPlayFailure failure,
    DateTime? at,
  }) =>
      SourceAttempt(
        trackId: trackId,
        provider: provider,
        label: label,
        code: failure.code,
        message: failure.message,
        permanent: isPermanent(failure.code),
        at: at ?? DateTime.now().toUtc(),
      );

  final String trackId;

  /// The source's [TrackSource.key].
  final String provider;

  /// Its display name as it was when the attempt was made.
  ///
  /// Stored rather than looked up, so the downloads screen can name a source
  /// without holding the registry — and so a row about a provider that has
  /// since been removed still reads as something rather than as a key.
  final String label;

  /// The [XPlayFailure.code] behind it.
  final String code;

  /// The message that was shown, kept so the row can say what happened rather
  /// than only that something did.
  final String message;

  /// Whether this source will still be saying the same thing tomorrow.
  ///
  /// True means the answer is about the catalogue: it does not have this song,
  /// or has it in a form it will never hand over. Such a source is not asked
  /// about this track again until the user says to.
  ///
  /// False means the answer was about the moment — a bot check, a rate limit,
  /// a timeout. Those expire; see [SourceAttemptDao.providersToSkip].
  final bool permanent;

  final DateTime at;

  /// Failure codes that are a fact about the catalogue rather than the day.
  ///
  /// Deliberately a short list, and deliberately not "everything that is not
  /// retryable". [SourceFailure.verificationRequired] is not retryable either,
  /// and it is the opposite of permanent: it says this *address* is refused,
  /// which changes the moment the user sets a proxy. Writing that one off for
  /// good would bar a source over a problem that has nothing to do with the
  /// song.
  static bool isPermanent(String code) => const {
        'not_found',
        'source.unavailable',
        'source.no_audio_stream',
        'source.region_blocked',
        'source.age_restricted',
      }.contains(code);

  /// One line for the downloads screen: "SoundCloud — nothing matching".
  ///
  /// The code is turned into a phrase rather than the message being shown as
  /// written, because those messages name the track — "Nothing found for
  /// "X - Y"" — and repeating the title once per source in a list that is
  /// already under the title is noise.
  String get summary => '$label — $verdict';

  String get verdict => switch (code) {
        'not_found' => 'nothing matching',
        'source.unavailable' => 'gone or private',
        'source.no_audio_stream' => 'no audio to download',
        'source.region_blocked' => 'blocked in this region',
        'source.age_restricted' => 'age-restricted',
        'source.sign_in_required' => 'asked this device to prove it is human',
        'source.verification_required' => 'asked this network to verify itself',
        'source.extractor_broken' => 'XPlay could not read its answer',
        'network.rate_limited' => 'refusing requests for now',
        'network.offline' => 'no connection',
        _ when code.startsWith('network.') => 'did not answer',
        _ => message,
      };

  @override
  String toString() => 'SourceAttempt($trackId, $provider, $code)';
}
