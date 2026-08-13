import 'dart:async';

import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import '../core/ids.dart';
import 'source_health.dart';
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
  TrackMatcher(TrackSource source, {SourceHealth? health})
      : _sources = [source],
        _health = health;

  /// Searches [sources] at once, preferring the earlier one on a tie.
  ///
  /// Order is preference, not sequence: the first source is the one whose copy
  /// we would rather have, and it wins any tie — but it is not waited for
  /// before the others are asked. Asked in turn, a track paid the full cost of
  /// YouTube failing before SoundCloud was tried at all, and over an overnight
  /// queue that was where most of the wall-clock time went. Asked together, a
  /// dead source costs nothing but its own timeout, in parallel with the
  /// answer that was going to be used anyway.
  TrackMatcher.across(List<TrackSource> sources, {SourceHealth? health})
      : _sources = sources,
        _health = health;

  final List<TrackSource> _sources;

  /// Which sources are worth asking. Optional: a test that hands over two fake
  /// sources wants both of them asked, every time.
  final SourceHealth? _health;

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

    // A source resting off a refusal is not asked at all. That is the whole
    // point of remembering: the answer is already known and it costs a minute
    // to hear it again.
    final health = _health;
    final asking = [
      for (final source in _sources)
        if (health == null || health.isAvailable(source.key)) source,
    ];
    // Everything is resting. Ask the preferred one anyway rather than failing
    // a track over a wait — one probe is how a rest ends, and the alternative
    // is a queue that refuses everything until a timer says otherwise.
    final sources = asking.isEmpty ? _sources.take(1).toList() : asking;

    // The best candidate each source has offered so far, kept apart rather
    // than pooled. Pooling would quietly change what "preference" means: a
    // SoundCloud hit scoring two points higher would take a perfectly good
    // YouTube match's place, which is not what the order in the registry is
    // for. Separated, the rule stays the one it always was — the first source
    // that is good enough wins, and the pool is only consulted when none is.
    final bestBySource = <String, (SourceTrack, int)>{};

    // Kept so a track that no source could offer reports the reason the first
    // one gave, rather than a bare "not found" when the truth is "YouTube is
    // refusing us and SoundCloud has never heard of this song".
    XPlayFailure? refusal;

    for (final query in queries) {
      // Every source at once. What used to be the sum of their response times
      // is now the longest of them, and a source that is timing out no longer
      // delays the one that is about to answer.
      final answers = await Future.wait([
        for (final source in sources) _ask(source, query),
      ]);

      for (final answer in answers) {
        final failure = answer.failure;
        if (failure != null) {
          refusal ??= failure;
          continue;
        }
        for (final candidate in answer.results) {
          final score = scoreCandidate(
            candidate,
            title: track.title,
            artist: track.artist,
            duration: track.duration,
            wantedVariant: track.variant,
            approximateDuration: approximateDuration,
          );
          final held = bestBySource[answer.source.key];
          if (held == null || score > held.$2) {
            bestBySource[answer.source.key] = (candidate, score);
          }
        }
      }

      // A confident hit means nothing better is coming, from here or from the
      // remaining queries.
      if (_pick(bestBySource)?.$2 case final score? when score >= confident) {
        break;
      }
    }

    final chosen = _pick(bestBySource);
    final best = chosen?.$1;
    final bestScore = chosen?.$2 ?? 0;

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

  /// The match to take, given what each source has offered.
  ///
  /// The first source good enough, in registry order; failing that, whatever
  /// scored highest anywhere, so the caller can report how close it came.
  (SourceTrack, int)? _pick(Map<String, (SourceTrack, int)> bySource) {
    for (final source in _sources) {
      final held = bySource[source.key];
      if (held != null && held.$2 >= _acceptThreshold) return held;
    }

    (SourceTrack, int)? best;
    for (final held in bySource.values) {
      if (best == null || held.$2 > best.$2) best = held;
    }
    return best;
  }

  /// Runs one search, turning a refusal into a value rather than a throw.
  ///
  /// [Future.wait] abandons the whole batch on the first error, and abandoning
  /// SoundCloud's answer because YouTube timed out is the exact failure this
  /// class was rearranged to stop.
  Future<_Answer> _ask(TrackSource source, String query) async {
    try {
      final results = await source.search(query, limit: 8);
      _health?.noteSuccess(source.key);
      return _Answer(source: source, results: results);
    } on XPlayFailure catch (failure) {
      _health?.noteRefusal(source.key, failure);
      log.info(
        _tag,
        '${source.displayName} could not answer (${failure.code})',
      );
      return _Answer(source: source, failure: failure);
    }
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
      // An exact title is worth more when it is the only thing there is.
      //
      // The artist on a track imported from a Spotify export is whoever holds
      // the rights to that upload — "Gippeul", "Drippset", "JR Serpent" — and
      // no YouTube or SoundCloud upload of the same song carries that name.
      // Those entries have no length either, so a perfect title plus the right
      // variant came to 55 against a threshold of 60. Measured on a real queue
      // that five-point gap was most of what "nothing found" meant: 97 tracks
      // refused with an exact title sitting at the top of the results from
      // both sources.
      //
      // Deliberately conditional on there being no length to check. Where a
      // duration is known it is the stronger signal and does this job already,
      // and handing an exact title enough on its own to clear the bar is how a
      // cover gets in ahead of the recording nobody uploaded under that name.
      if (duration == Duration.zero) score += 10;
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
    //
    // Unless the name we are looking for says otherwise. "Krusty Krab
    // Spongebob Trap Remix Vine Theme" is stored as an *original* — the parser
    // reads a variant off a trailing bracket, not out of the middle of a
    // sentence — while every upload of it is read as a remix, so the one
    // correct result was penalised for being what it was asked to be.
    final wantedSaysVariant = !candidate.variant.isOriginal &&
        wantedTitle.contains(Ids.matchKey(candidate.variant.searchTerm));

    if (candidate.variant == wantedVariant || wantedSaysVariant) {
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
    // Whole words, and only words the request did not ask for.
    //
    // Matched as substrings these were catching the thing being searched for:
    // "mix" is inside "remix", so every upload of a track with "Remix" in its
    // name — which the user imported *because* it is a remix — lost 25 points
    // for it. "Loop" inside "Loopers", "live" inside "delivery". A request for
    // "Epic Sax Guy 10 Hour Loop" should not be punished for finding one.
    for (final unwanted in _noiseTerms) {
      if (_containsPhrase(wantedTitle, unwanted)) continue;
      if (_containsPhrase(haystack, unwanted)) score -= 25;
    }

    return score;
  }

  /// Words that mean the upload is not the song.
  static const List<String> _noiseTerms = [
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
  ];

  /// Whether [haystack] contains [phrase] as whole words.
  ///
  /// Both sides have been through [Ids.matchKey], so words are separated by
  /// single spaces and the bounds are the ends of the string.
  static bool _containsPhrase(String haystack, String phrase) {
    var from = 0;
    while (true) {
      final at = haystack.indexOf(phrase, from);
      if (at < 0) return false;
      final startsWord = at == 0 || haystack[at - 1] == ' ';
      final end = at + phrase.length;
      final endsWord = end == haystack.length || haystack[end] == ' ';
      if (startsWord && endsWord) return true;
      from = at + 1;
    }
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

/// What one source made of one query.
class _Answer {
  const _Answer({
    required this.source,
    this.results = const [],
    this.failure,
  });

  final TrackSource source;
  final List<SourceTrack> results;
  final XPlayFailure? failure;
}
