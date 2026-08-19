import 'dart:async';
import 'dart:math' as math;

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

  /// Everything the sources offered for [track], best first, with the score
  /// each one was given.
  ///
  /// [findAudioFor] answers "which of these is it, if any", and refuses when
  /// nothing is convincing enough — which is the right answer for a queue
  /// running unattended, and a dead end for the person watching it. Plenty of
  /// tracks that cannot be picked *automatically* are perfectly obvious to
  /// someone reading the list: an OST credited to a studio, a song whose only
  /// upload is on a fan channel, anything whose artist nobody writes the same
  /// way twice.
  ///
  /// So this returns the same candidates without the verdict, including the
  /// ones scored far below the threshold, and leaves the choosing to the user.
  /// Every source is asked whether or not it is resting: a person waiting on
  /// an answer is not the traffic a cooldown exists to hold back.
  Future<SourceSearchResults> rank(Track track, {int limit = 20}) async {
    final seen = <SourceRef>{};
    final ranked = <RankedCandidate>[];
    final approximate = track.source?.needsMatching ?? false;

    // Sources that refused a query, by key so one source that refuses three of
    // them is named once.
    //
    // A source that fails the *first* query fails the most specific one — the
    // artist's own name — and the queries after it are deliberately looser. So
    // the list quietly became "everything the fallback search found", with the
    // upload the user was looking for missing and nothing on screen admitting
    // it. Refusals are common enough here to be expected: a cold visitor id
    // gets about one search into the session before YouTube asks it to prove
    // it is not a bot.
    final refused = <String, String>{};

    // Every query, always. The early exit in [findAudioFor] is there to stop
    // paying for searches that cannot change its mind; here a later query
    // turning up three more options is the entire point.
    for (final query in _queriesFor(track)) {
      final answers = await Future.wait([
        for (final source in _sources) _ask(source, query),
      ]);

      for (final answer in answers) {
        if (answer.failure != null) {
          refused[answer.source.key] = answer.source.displayName;
          continue;
        }

        for (final candidate in answer.results) {
          if (!seen.add(candidate.ref)) continue;
          ranked.add(
            RankedCandidate(
              candidate: candidate,
              sourceName: answer.source.displayName,
              score: scoreCandidate(
                candidate,
                title: track.title,
                artist: track.artist,
                duration: track.duration,
                wantedVariant: track.variant,
                approximateDuration: approximate,
              ),
            ),
          );
        }
      }
    }

    // The version that was asked for first, then score, then the length we
    // asked for.
    //
    // Variant before score, which looks like a lot of weight to give one field
    // and is the answer to the complaint this list exists for: searching for
    // "билборды — Плачь" put a hardstyle remix at the top of it. Scoring
    // cannot fix that on its own, because the two are separated by 35 points
    // of variant and up to 90 of duration — so a remix that happens to be the
    // length of the copy in the library outranks the original that is not,
    // and once the wrong file has been downloaded the track's own length is
    // the remix's, which makes the wrong answer self-reinforcing.
    //
    // The guard is [_isWantedVersion], which only says yes when the names
    // agree as well: an unrelated song that is merely *also* an original does
    // not get lifted over a remix of the right one.
    ranked.sort((a, b) {
      final wantedA = _isWantedVersion(a.candidate, track);
      final wantedB = _isWantedVersion(b.candidate, track);
      if (wantedA != wantedB) return wantedA ? -1 : 1;

      final byScore = b.score.compareTo(a.score);
      if (byScore != 0) return byScore;

      final byLength = _durationGap(a.candidate, track).compareTo(
        _durationGap(b.candidate, track),
      );
      if (byLength != 0) return byLength;

      // Last: how many people watched it. Between two uploads the scoring
      // cannot separate — the same title, the same artist, the same length —
      // the one with a hundred million views is the record and the one with
      // four thousand is somebody's re-upload of it. Deliberately the weakest
      // of the three, because popularity is evidence about the recording and
      // not about whether it is the recording that was asked for.
      return (b.candidate.viewCount ?? 0).compareTo(a.candidate.viewCount ?? 0);
    });

    return SourceSearchResults(
      candidates: ranked.take(limit).toList(),
      // One refused query is enough to name the source. Not because the list
      // is empty — it usually is not — but because the queries are not
      // interchangeable: the one most likely to fail is the first, and the
      // first is the only one that carries the artist's name.
      incompleteSources: refused.values.toList(),
    );
  }

  /// Whether [candidate] is plainly this song, in the version asked for.
  ///
  /// Both halves are needed and neither is enough. The variant alone would
  /// float every unrelated original in the results above the remix of the
  /// right song; the names alone are what a remix shares with its original,
  /// which is the case being separated.
  ///
  /// "Plainly" is deliberately strict — an exact or containing title, and the
  /// artist's name appearing somewhere in the candidate's title, artist or
  /// channel. Anything looser and this stops being a statement about identity
  /// and starts being a second, worse scoring function.
  static bool _isWantedVersion(SourceTrack candidate, Track track) {
    final wantedTitle = Ids.matchKey(track.title);
    final candidateTitle = Ids.matchKey(candidate.title);
    if (wantedTitle.isEmpty || candidateTitle.isEmpty) return false;
    if (candidateTitle != wantedTitle &&
        !candidateTitle.contains(wantedTitle)) {
      return false;
    }

    // A title that says "remix" is asking for one, whatever the library's
    // variant column holds — see the same reasoning in [scoreCandidate].
    final saysVariant = !candidate.variant.isOriginal &&
        wantedTitle.contains(Ids.matchKey(candidate.variant.searchTerm));
    if (candidate.variant != track.variant && !saysVariant) return false;

    final wantedArtist = Ids.matchKey(track.artist);
    if (!_isCheckableArtist(wantedArtist)) return true;
    final haystack = '$candidateTitle ${Ids.matchKey(candidate.artist)} '
        '${Ids.matchKey(candidate.uploaderName ?? '')}';
    return haystack.contains(wantedArtist);
  }

  /// Seconds between a candidate's length and the one we are looking for, or
  /// zero when there is no length to compare against.
  static int _durationGap(SourceTrack candidate, Track track) {
    if (track.duration <= Duration.zero) return 0;
    if (candidate.duration <= Duration.zero) return 0;
    return (candidate.duration.inSeconds - track.duration.inSeconds).abs();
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
    // An empty key matches another empty key exactly, which is a full-marks
    // title agreement between two names that were never compared at all.
    if (wantedTitle.isEmpty || candidateTitle.isEmpty) {
      score += 0;
    } else if (candidateTitle == wantedTitle) {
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
    final int artistScore;
    if (wantedArtist.isEmpty || candidateArtist.isEmpty) {
      // Same trap as the title above: two names that reduced to nothing are
      // not the same name.
      artistScore = 0;
    } else if (candidateArtist == wantedArtist) {
      artistScore = 30;
    } else if (haystack.contains(wantedArtist)) {
      artistScore = 22;
    } else {
      artistScore = (_wordOverlap(wantedArtist, candidateArtist) * 18).round();
    }
    score += artistScore;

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
      int durationScore;
      if (approximateDuration) {
        // Wide enough to survive a timecode that was typed by hand and a gap
        // between tracks, but still narrow enough to reject the two-hour mix
        // the track list came out of, which is the mistake that matters here.
        if (delta <= 8) {
          durationScore = 30;
        } else if (delta <= 25) {
          durationScore = 18;
        } else if (delta <= 60) {
          durationScore = 4;
        } else if (delta > 150) {
          durationScore = -60;
        } else {
          durationScore = -10;
        }
      } else if (delta <= 2) {
        durationScore = 30;
      } else if (delta <= 5) {
        durationScore = 22;
      } else if (delta <= 12) {
        durationScore = 8;
      } else if (delta > 60) {
        // Almost certainly a different recording, a mix, or a full album.
        durationScore = -60;
      } else {
        durationScore = -15;
      }

      // Unless there is nothing left to doubt. When the title and the artist
      // both match *exactly* and the lengths are within three minutes of each
      // other, the candidate is this song — a single edit, a festival
      // performance, an upload with an intro on it — and the full penalty is
      // the scoring calling it a different recording on the strength of a
      // stopwatch.
      //
      // This is the "Boney M. - Rasputin" case, and it is worth spelling out
      // because it looked like two separate complaints. The library's copy is
      // the 4:31 album cut; the canonical upload is the 5:52 Sopot
      // performance, eighty-one seconds longer. Title 45 + artist 30 + variant
      // 10 − 60 = 25, so the real recording was refused, drawn without a star,
      // and ranked below any remix that happened to be the album cut's length.
      // Floored it comes to 65, which is both accepted and first.
      //
      // The three-minute bound is what keeps this narrow. A full album, an
      // hour-long loop and the two-hour mix a track list came out of are
      // different *kinds of thing* rather than different edits, and they are
      // exactly what the −60 is for — so they stay rejected however their
      // title reads.
      const unmistakable = -20;
      final sameNames = wantedTitle.isNotEmpty &&
          wantedArtist.isNotEmpty &&
          candidateTitle == wantedTitle &&
          candidateArtist == wantedArtist;
      if (sameNames && delta <= 180 && durationScore < unmistakable) {
        durationScore = unmistakable;
      }

      score += durationScore;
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

    // --- nothing vouches for this being the same artist ------------------
    // Not one word of the artist we asked for appears in the candidate's
    // title, its artist, its uploader or its publisher. Everything else that
    // got the candidate this far — the title, the length, the variant — is
    // shared by every cover, every re-upload and every unrelated song that
    // happens to be called the same thing.
    //
    // The case this exists for: "Gaijin Entertainment - Dancing on the Edge"
    // was matched to a Korean song of exactly the same name, by OpalROSE, of
    // very nearly the same length. Title 45 + duration 30 + variant 10 = 85
    // against a threshold of 60, with the artist contributing nothing at all —
    // comfortably enough to be accepted, and enough to stop the search early.
    //
    // So a candidate no artist evidence supports can no longer clear the bar
    // on its own. It is still scored and still ranked, because when it *is*
    // the only thing on offer the caller wants to report how close it came.
    //
    // This deliberately takes back some of what the "exact title is worth more
    // when it is the only thing there is" bonus above was added to rescue:
    // tracks whose Spotify artist is a rights holder no upload names will now
    // report "not found" rather than matching on the title alone. That is the
    // intended trade. A track the user is told was not found costs them a
    // manual search; a track quietly filled with the wrong song costs them the
    // rest of the library's credibility, and is only ever noticed by listening.
    if (artistScore == 0 && _isCheckableArtist(wantedArtist)) {
      return math.min(score, _acceptThreshold - 1);
    }

    return score;
  }

  /// Whether [matchKeyedArtist] is a name a candidate can be held against.
  ///
  /// A track with no artist, or one the parsers gave up on, has nothing to
  /// check — refusing every candidate for failing to match "unknown artist"
  /// would leave those tracks with no way to be downloaded at all.
  static bool _isCheckableArtist(String matchKeyedArtist) =>
      matchKeyedArtist.isNotEmpty && matchKeyedArtist != 'unknown artist';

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

/// Everything the sources offered, and which of them could not be asked.
///
/// The second half is not a detail: a candidate list is only as trustworthy as
/// the searches behind it, and a list drawn from one of two sources looks
/// exactly like a list drawn from both.
class SourceSearchResults {
  const SourceSearchResults({
    required this.candidates,
    this.incompleteSources = const [],
  });

  static const SourceSearchResults none = SourceSearchResults(candidates: []);

  final List<RankedCandidate> candidates;

  /// Display names of sources that refused at least one of the searches, so
  /// the caller can say the list may be missing what they would have offered.
  final List<String> incompleteSources;
}

/// One search result, with what the matcher made of it.
///
/// The score is carried so the picker can order the list and mark the ones the
/// matcher would have accepted on its own — which is the difference between a
/// list of twenty songs and a list with the likely answer at the top of it.
class RankedCandidate {
  const RankedCandidate({
    required this.candidate,
    required this.sourceName,
    required this.score,
  });

  final SourceTrack candidate;

  /// The provider's display name, e.g. `YouTube`. Shown because which service
  /// a recording comes from is part of choosing between two of them.
  final String sourceName;

  final int score;

  /// Whether the matcher would have taken this one unattended.
  bool get isConfident => score >= TrackMatcher._acceptThreshold;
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
