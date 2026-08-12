import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import '../core/ids.dart';
import 'source_models.dart';
import 'track_source.dart';

/// Finds downloadable audio for a track that came from a metadata-only source.
///
/// Spotify gives XPlay a track list but no audio, so each entry has to be
/// matched against a source that does provide it. Getting this wrong is very
/// visible — the user ends up with a cover, a live version, or an hour-long
/// mix — so the scoring is deliberately strict and refuses rather than
/// guessing.
class TrackMatcher {
  TrackMatcher(TrackSource source) : _sources = [source];

  /// Searches [sources] in order, stopping at the first confident match.
  ///
  /// Order is preference: the first source is the one whose copy we would
  /// rather have, and a later one is consulted when the earlier gave nothing
  /// good enough — or refused to answer at all, which is the ordinary state of
  /// affairs partway through a large import.
  TrackMatcher.across(List<TrackSource> sources) : _sources = sources;

  final List<TrackSource> _sources;

  static const String _tag = 'matcher';

  /// Minimum score to accept a match.
  static const int _acceptThreshold = 60;

  /// The score at which searching stops, because nothing better is coming.
  ///
  /// A track whose length is known can reach 115 — exact title, exact artist,
  /// a length that agrees and the right variant — so 90 means "as good as it
  /// needs to be" and the remaining queries are wasted round trips. A track
  /// from a Spotify export has no length at all, and 85 is the *most* any
  /// candidate can score; held to 90 it could never stop early, and every one
  /// of a thousand imported songs paid for three searches instead of one.
  static int _confidentScore(Track track) =>
      track.duration > Duration.zero ? 90 : 85;

  /// Finds audio for [track].
  ///
  /// [approximateDuration] loosens the length test. A Spotify entry reports
  /// the recording's real length to the millisecond, and holding a candidate
  /// to that is what keeps a live version or an extended mix out of the
  /// library. A song read out of a compilation's description has no such
  /// number: its "length" is the gap between two hand-typed timecodes, which
  /// includes whatever silence, applause or crossfade sat between the tracks.
  /// Judged by the strict rule those are all rejected, and the mode that reads
  /// a track list without the video would find nothing at all.
  ///
  /// Throws [NotFoundFailure] when nothing is close enough, with a hint that
  /// tells the user they can pick a source manually.
  Future<SourceTrack> findAudioFor(
    Track track, {
    bool approximateDuration = false,
  }) async {
    final queries = _queriesFor(track);
    final confident = _confidentScore(track);

    SourceTrack? best;
    var bestScore = 0;

    // Kept so a track that no source could offer reports the reason the first
    // one gave, rather than a bare "not found" when the truth is "YouTube is
    // refusing us and SoundCloud has never heard of this song".
    XPlayFailure? refusal;

    for (final source in _sources) {
      for (final query in queries) {
        final List<SourceTrack> results;
        try {
          results = await source.search(query, limit: 8);
        } on XPlayFailure catch (failure) {
          // A source that will not answer is a reason to ask the next one, not
          // a reason to give up on the track.
          refusal ??= failure;
          log.info(
            _tag,
            '${source.displayName} could not answer (${failure.code}), '
            'trying the next source',
          );
          break;
        }

        for (final candidate in results) {
          final score = scoreCandidate(
            candidate,
            title: track.title,
            artist: track.artist,
            duration: track.duration,
            wantedVariant: track.variant,
            approximateDuration: approximateDuration,
          );
          if (score > bestScore) {
            bestScore = score;
            best = candidate;
          }
        }
        // A confident hit on the first query means no need to try the others.
        if (bestScore >= confident) break;
      }
      // Only fall through to the next source when this one had nothing worth
      // taking. A good enough match here beats a better one somewhere else:
      // the order is the preference.
      if (bestScore >= _acceptThreshold) break;
    }

    if (best == null || bestScore < _acceptThreshold) {
      log.info(
        _tag,
        'no confident match for ${track.searchKey} (best score $bestScore)',
      );
      // Every source refused and none of them searched: that is a rate limit
      // or an outage, and reporting it as "this song does not exist" both
      // misleads the user and burns the track's retries on a problem that has
      // nothing to do with it.
      if (bestScore == 0 && refusal != null) throw refusal;
      throw NotFoundFailure(
        what: '"${track.artist} - ${track.title}"',
        hint: 'XPlay could not confidently find this track to download. '
            'Search for it manually and pick the right version.',
      );
    }

    log.info(_tag, 'matched ${track.searchKey} -> ${best.ref} ($bestScore)');
    return best;
  }

  /// Search strings to try, most specific first.
  static List<String> _queriesFor(Track track) {
    final variantTerm = track.variant.isOriginal ? '' : ' ${track.variant.searchTerm}';
    return [
      '${track.artist} ${track.title}$variantTerm',
      if (track.album != null) '${track.artist} ${track.title} ${track.album}',
      '${track.title}$variantTerm',
    ];
  }

  /// Scores how well [candidate] matches what we are looking for.
  ///
  /// Duration is the strongest signal: two recordings of the same song are
  /// almost always within a few seconds of each other, and a wildly different
  /// length reliably means a remix, a mix compilation, or the wrong song.
  static int scoreCandidate(
    SourceTrack candidate, {
    required String title,
    required String artist,
    required Duration duration,
    TrackVariant wantedVariant = TrackVariant.original,
    bool approximateDuration = false,
  }) {
    final wantedTitle = Ids.matchKey(title);
    final wantedArtist = Ids.matchKey(artist);
    final candidateTitle = Ids.matchKey(candidate.title);
    final candidateArtist = Ids.matchKey(candidate.artist);
    final haystack = '$candidateTitle $candidateArtist '
        '${Ids.matchKey(candidate.uploaderName ?? '')}';

    var score = 0;

    // --- title ---------------------------------------------------------
    if (candidateTitle == wantedTitle) {
      score += 45;
    } else if (candidateTitle.contains(wantedTitle) ||
        wantedTitle.contains(candidateTitle)) {
      score += 30;
    } else {
      score += (_wordOverlap(wantedTitle, candidateTitle) * 30).round();
    }

    // --- artist --------------------------------------------------------
    if (candidateArtist == wantedArtist) {
      score += 30;
    } else if (haystack.contains(wantedArtist)) {
      score += 22;
    } else {
      score += (_wordOverlap(wantedArtist, candidateArtist) * 18).round();
    }

    // --- duration ------------------------------------------------------
    // Nothing to compare against, which is every track imported from a
    // Spotify export. Length still says one useful thing on its own: a
    // quarter-hour upload of a three-minute song is an extended edit, a loop
    // or a whole set, and a library full of those is what "no duration to
    // check" quietly produces. Measured on a real import, this is the one
    // wrong match that got through.
    if (duration == Duration.zero &&
        candidate.duration > const Duration(minutes: 12)) {
      score -= 60;
    }

    if (duration > Duration.zero && candidate.duration > Duration.zero) {
      final delta =
          (candidate.duration.inSeconds - duration.inSeconds).abs();
      if (approximateDuration) {
        // Wide enough to survive a timecode that was typed by hand and a gap
        // between tracks, but still narrow enough to reject the two-hour mix
        // the track list came out of, which is the mistake that matters here.
        if (delta <= 8) {
          score += 30;
        } else if (delta <= 25) {
          score += 18;
        } else if (delta <= 60) {
          score += 4;
        } else if (delta > 150) {
          score -= 60;
        } else {
          score -= 10;
        }
      } else if (delta <= 2) {
        score += 30;
      } else if (delta <= 5) {
        score += 22;
      } else if (delta <= 12) {
        score += 8;
      } else if (delta > 60) {
        // Almost certainly a different recording, a mix, or a full album.
        score -= 60;
      } else {
        score -= 15;
      }
    }

    // --- variant -------------------------------------------------------
    // Asking for the original and being offered a remix is a downgrade, and
    // the reverse is worse still: a "slowed" request must not return the
    // original.
    if (candidate.variant == wantedVariant) {
      score += 10;
    } else if (wantedVariant.isOriginal) {
      score -= 25;
    } else {
      // Asking for an instrumental and being handed the original is the
      // single most annoying way for this to go wrong, so the penalty has to
      // be large enough to drop an otherwise perfect match below the accept
      // threshold: 45 title + 30 artist + 30 duration = 105.
      score -= 70;
    }

    // --- noise ---------------------------------------------------------
    for (final unwanted in const [
      'full album',
      'mix',
      'compilation',
      'megamix',
      'reaction',
      'tutorial',
      'karaoke',
      'lesson',
      '1 hour',
      'one hour',
      'loop',
    ]) {
      if (haystack.contains(unwanted)) score -= 25;
    }

    return score;
  }

  /// Whether [candidate] really is the requested variant *of this song*.
  ///
  /// Used by the "other versions" browser, which cannot use [scoreCandidate]:
  /// that treats a large duration difference as proof of the wrong recording,
  /// and a slowed edit is meant to be longer than its original while a sped-up
  /// one is meant to be shorter. So length is ignored here and identity is
  /// carried entirely by the name — which has to be checked strictly, because
  /// the alternative on offer was showing whatever the search returned. That
  /// is how the "Sped up" tab came to list a slowed edit of a different song
  /// by a different artist.
  static bool isPlausibleVariant(
    SourceTrack candidate, {
    required String title,
    required String artist,
    required TrackVariant wanted,
  }) {
    if (candidate.variant != wanted) return false;

    final wantedTitle = Ids.matchKey(title);
    final candidateTitle = Ids.matchKey(candidate.title);
    if (wantedTitle.isEmpty) return false;

    final titleMatches = candidateTitle == wantedTitle ||
        candidateTitle.contains(wantedTitle) ||
        _wordOverlap(wantedTitle, candidateTitle) >= 0.75;
    if (!titleMatches) return false;

    final wantedArtist = Ids.matchKey(artist);
    // An unknown artist cannot vouch for anything, so the title has to carry
    // the whole decision — which it can, having just matched exactly or nearly.
    if (wantedArtist.isEmpty || wantedArtist == 'unknown artist') return true;

    final haystack = '${Ids.matchKey(candidate.artist)} '
        '${Ids.matchKey(candidate.uploaderName ?? '')} $candidateTitle';
    return haystack.contains(wantedArtist) ||
        _wordOverlap(wantedArtist, haystack) > 0;
  }

  /// Fraction of [wanted]'s words that appear in [candidate].
  static double _wordOverlap(String wanted, String candidate) {
    final wantedWords = wanted.split(' ').where((w) => w.length > 2).toSet();
    if (wantedWords.isEmpty) return 0;
    final candidateWords = candidate.split(' ').toSet();
    final hits = wantedWords.where(candidateWords.contains).length;
    return hits / wantedWords.length;
  }
}
