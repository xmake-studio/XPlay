import 'dart:async';
import 'dart:math' as math;

import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import '../core/ids.dart';
import 'source_health.dart';
import 'source_models.dart';
import 'title_parser.dart';
import 'track_source.dart';

/// Waits until [provider] may be asked again, for a caller that is pacing
/// itself. See [TrackMatcher.across].
typedef SearchPacer = Future<void> Function(String provider);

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
        _health = health,
        _pace = null;

  /// Searches [sources] at once, preferring the earlier one on a tie.
  ///
  /// Order is preference, not sequence: the first source is the one whose copy
  /// we would rather have, and it wins any tie — but it is not waited for
  /// before the others are asked. Asked in turn, a track paid the full cost of
  /// YouTube failing before SoundCloud was tried at all, and over an overnight
  /// queue that was where most of the wall-clock time went. Asked together, a
  /// dead source costs nothing but its own timeout, in parallel with the
  /// answer that was going to be used anyway.
  ///
  /// [pace] holds each search back until the provider may be asked again.
  /// Optional, and supplied only by the download queue: searching used to be
  /// the one part of an import that ran completely unpaced, so pressing "retry
  /// failed" on fifty-two tracks fired up to three queries against each of two
  /// providers as fast as the event loop allowed — a couple of hundred
  /// requests in half a minute, which is precisely the shape of traffic the
  /// governor exists to avoid and the only kind this library ever collected a
  /// real search rate limit for. A person clicking one track still searches
  /// immediately; that is the interactive lane's whole point.
  TrackMatcher.across(
    List<TrackSource> sources, {
    SourceHealth? health,
    SearchPacer? pace,
  })  : _sources = sources,
        _health = health,
        _pace = pace;

  final List<TrackSource> _sources;

  /// Which sources are worth asking. Optional: a test that hands over two fake
  /// sources wants both of them asked, every time.
  final SourceHealth? _health;

  /// What to wait on before each search, or null to search at once.
  final SearchPacer? _pace;

  static const String _tag = 'matcher';

  /// Minimum score to accept a match.
  ///
  /// Public because the library audit re-asks this same question of matches
  /// that were made long ago — "would today's rules have picked this?" — and
  /// the answer has to be the one number, not a second copy of it that can
  /// drift. See `MatchAudit`.
  static const int acceptThreshold = 60;

  /// The most a candidate can score when nothing in its title matches.
  ///
  /// Deliberately below what one word of title agreement is worth, so such a
  /// candidate is both unacceptable and last. See the end of [scoreCandidate].
  static const int _noTitleEvidenceCeiling = 20;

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
  /// [exclude] holds `provider:id` keys the answer may not be. It is how
  /// "this is the wrong recording" is actually acted on: without it, asking
  /// the matcher again is asking the same question of the same catalogue and
  /// getting the same answer, so the re-match button deleted a file and
  /// fetched the identical bytes back. The scoring cannot see what is wrong
  /// with a match a person rejected — if it could, it would not have chosen it
  /// — so the only usable instruction is "not that one".
  ///
  /// Throws [NotFoundFailure] when nothing is close enough, with a hint that
  /// tells the user they can pick a source manually.
  Future<SourceTrack> findAudioFor(
    Track track, {
    bool approximateDuration = false,
    Set<String> exclude = const {},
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

    // Sources that answered at least one query. Its complement — skipped
    // because resting, or asked and refused every time — is what the verdict
    // at the end of this method turns on, so it is collected rather than
    // merely logged.
    final heard = <String>{};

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
        heard.add(answer.source.key);
        for (final candidate in answer.results) {
          if (exclude.contains(
              '${candidate.ref.provider}:${candidate.ref.baseId}')) {
            continue;
          }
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

    if (best == null || bestScore < acceptThreshold) {
      log.info(
        _tag,
        'no confident match for ${track.searchKey} (best score $bestScore)',
      );
      // Every source refused and none of them searched: that is a rate limit
      // or an outage, and reporting it as "this song does not exist" both
      // misleads the user and burns the track's retries on a problem that has
      // nothing to do with it.
      if (bestScore == 0 && refusal != null) throw refusal;

      // The same mistake, one step subtler, and it is the one that actually
      // bites. The guard above only fires when *nothing* was found, so it
      // never fires in the case that matters: YouTube is resting off a
      // refusal, SoundCloud answers with a mediocre near-miss, and a non-zero
      // best score sends the track down the "not found" path with the one
      // catalogue that had the answer never having been opened.
      //
      // Measured on this library's own queue: 52 tracks were retried while
      // YouTube was resting a thirty-second strike, all 52 were written off as
      // "Nothing found", and 19 of them matched on the first ask once YouTube
      // was actually consulted — several at 100 and 115 against a threshold of
      // 60. Not one of those was a scoring problem.
      //
      // So a source that was not heard from is not evidence of absence, and
      // the verdict has to say which of the two happened. [NotFoundFailure] is
      // terminal by design — it means "stop asking, this does not exist" — and
      // is the wrong word for a catalogue nobody opened.
      //
      // Bounded, though, for every source but the first. A secondary source
      // that has refused on every rung of the rest ladder has stopped working
      // rather than paused, and "wait for it" would then mean for ever: every
      // track no other source can find would be deferred and retried and
      // deferred again, and the queue would never drain. The first source
      // keeps the full protection — it holds most of what anyone imports, and
      // a long block there is the very case this rule was written for.
      final unheard = [
        for (final (index, source) in _sources.indexed)
          if (!heard.contains(source.key) &&
              (index == 0 || !(health?.isDown(source.key) ?? false)))
            source,
      ];
      if (unheard.isNotEmpty) {
        final waiting = unheard.map((source) => source.displayName).join(', ');
        log.info(_tag, 'not asked: $waiting — reporting a wait, not a miss');
        // Retryable, and [DownloadManager._fail] already knows what to do with
        // it: rest that source, defer the job for exactly as long as the rest
        // lasts, and leave no error on the row. The track keeps its attempts
        // and its place in the queue instead of landing in the wrong-matches
        // list under a verdict nothing earned.
        throw RateLimitFailure(service: unheard.first.displayName);
      }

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
    // The guard is [isWantedVersion], which only says yes when the names
    // agree as well: an unrelated song that is merely *also* an original does
    // not get lifted over a remix of the right one.
    ranked.sort((a, b) {
      final wantedA = isWantedVersion(a.candidate, track);
      final wantedB = isWantedVersion(b.candidate, track);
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
  /// Public for the same reason as [acceptThreshold]: the audit holds a
  /// downloaded recording up against the track it was filed under, which is
  /// exactly this question asked after the fact.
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
  static bool isWantedVersion(SourceTrack candidate, Track track) {
    final wantedTitle = Ids.matchKey(track.title);
    final candidateTitle = Ids.matchKey(candidate.title);
    if (wantedTitle.isEmpty || candidateTitle.isEmpty) return false;
    if (candidateTitle != wantedTitle &&
        !candidateTitle.contains(wantedTitle)) {
      return false;
    }

    final wantedArtist = Ids.matchKey(track.artist);
    final haystack = '$candidateTitle ${Ids.matchKey(candidate.artist)} '
        '${Ids.matchKey(candidate.uploaderName ?? '')}';
    final namesTheArtist =
        _isCheckableArtist(wantedArtist) && haystack.contains(wantedArtist);

    // A title that says "remix" is asking for one, whatever the library's
    // variant column holds — see the same reasoning in [scoreCandidate].
    final saysVariant = !candidate.variant.isOriginal &&
        (candidate.variant == TitleParser.detectVariant(track.title) ||
            wantedTitle.contains(Ids.matchKey(candidate.variant.searchTerm)));
    // And a cover by the artist we asked for is their recording of this song,
    // which is the version an original was asking for.
    final coverByWantedArtist = track.variant.isOriginal &&
        candidate.variant == TrackVariant.cover &&
        namesTheArtist &&
        _uploadedBy(candidate, wantedArtist);
    if (candidate.variant != track.variant &&
        !saysVariant &&
        !coverByWantedArtist) {
      return false;
    }

    if (!_isCheckableArtist(wantedArtist)) return true;
    return namesTheArtist;
  }

  /// Words that mean "a stand-in for the recording" rather than the recording.
  ///
  /// [Ids.matchKey] strips bracketed qualifiers, which is right nearly
  /// everywhere — "(Official Video)", "[HD]", "(Remastered)" are noise — and
  /// wrong for this handful, where the bracket is the whole difference between
  /// the song and something that is not the song. A karaoke cut of "Если в
  /// сердце живёт любовь" has the same name, the same artist and the same
  /// length as the record, and would otherwise clear the exemption above on
  /// all three.
  ///
  /// Only consulted where that exemption is being considered, so the worst
  /// this can do is decline to relax a rule — never tighten one.
  static const List<String> _standInWords = [
    'karaoke',
    'караоке',
    'минус',
    'minus one',
    'backing track',
  ];

  /// Both sides folded but *not* keyed, which is the whole point: [Ids.matchKey]
  /// is what throws the bracket away, so asking it whether a bracket said
  /// "karaoke" can only ever be answered no.
  static bool _isStandIn(SourceTrack candidate, String wantedRawTitle) {
    final candidateText = Ids.fold(candidate.title);
    final wantedText = Ids.fold(wantedRawTitle);
    for (final word in _standInWords) {
      if (candidateText.contains(word) && !wantedText.contains(word)) {
        return true;
      }
    }
    return false;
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
      if (held != null && held.$2 >= acceptThreshold) return held;
    }

    (SourceTrack, int)? best;
    for (final held in bySource.values) {
      if (best == null || held.$2 > best.$2) best = held;
    }
    return best;
  }

  /// How many results of each search are scored.
  ///
  /// A full page, which is what the sources send back whatever is asked for.
  /// Read only eight deep, an artist's own "(Slowed)" release was missed
  /// behind a screenful of more popular re-uploads of it.
  static const int _searchDepth = 20;

  /// Runs one search, turning a refusal into a value rather than a throw.
  ///
  /// [Future.wait] abandons the whole batch on the first error, and abandoning
  /// SoundCloud's answer because YouTube timed out is the exact failure this
  /// class was rearranged to stop.
  Future<_Answer> _ask(TrackSource source, String query) async {
    try {
      // Inside the try: a pacer that throws is a refusal like any other, and
      // must not escape past the [Future.wait] this runs under.
      await _pace?.call(source.key);
      final results = await source.search(query, limit: _searchDepth);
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
    final exact = '${track.artist} ${track.title}$variantTerm';
    final plain = '${track.artist} ${_plainTitle(track.title)}$variantTerm';
    return [
      exact,
      // The same without the decoration Spotify adds. A search engine weighs
      // `(From "Honkai: Star Rail")` as heavily as the song's own name.
      if (plain != exact) plain,
      if (track.album != null) '${track.artist} ${track.title} ${track.album}',
      '${track.title}$variantTerm',
    ];
  }

  /// [title] as somebody would type it: no "from"/"feat."/"originally
  /// performed by" brackets and no punctuation, but every version word kept.
  static String _plainTitle(String title) {
    final plain = title
        .replaceAll(_creditBracket, ' ')
        .replaceAll(RegExp(r'[()\[\]"“”]|\s[-–—]\s'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return plain.isEmpty ? title : plain;
  }

  static final RegExp _creditBracket = RegExp(
    r'[(\[]\s*(?:from|feat\.?|ft\.?|originally performed)\s[^)\]]*[)\]]',
    caseSensitive: false,
  );

  /// Versions that are the same recording played differently, where the
  /// speed is the whole identity of the result.
  static const Set<TrackVariant> _speedVariants = {
    TrackVariant.slowed,
    TrackVariant.spedUp,
    TrackVariant.nightcore,
  };

  static final RegExp _heavyEdit =
      RegExp(r'\b(?:super|ultra|extra|hyper)\b', caseSensitive: false);

  /// Versions whose label says everything about which one it is.
  ///
  /// Not remixes, covers or live cuts: those have a remixer, a singer or a
  /// venue in the label, and dropping it would make every remix of a song the
  /// same remix.
  static const Set<TrackVariant> _selfDescribing = {
    ..._speedVariants,
    TrackVariant.instrumental,
    TrackVariant.acoustic,
    TrackVariant.extended,
  };

  /// [title]'s key without a trailing version label: Spotify writes
  /// `Diamond Veil - Slowed` where uploads write `Diamond Veil (Slowed)`, and
  /// [Ids.matchKey] only drops the bracketed form.
  static String _coreKey(String title) =>
      Ids.plainKey(title.replaceFirst(_versionSuffix, ''));

  static final RegExp _versionSuffix = RegExp(
    r'\s[-–—]\s[^-–—]*\b(?:slowed|reverb|sped|speed|nightcore|instrumental'
    r'|acoustic|extended)\b[^-–—]*$',
    caseSensitive: false,
  );

  /// Whether two names are one name written differently: spaced differently
  /// ("TommyMuzzic"), accented, or in the other alphabet.
  static bool _sameName(String a, String b) {
    final plainA = Ids.plainKey(a).replaceAll(' ', '');
    final plainB = Ids.plainKey(b).replaceAll(' ', '');
    if (plainA.isEmpty || plainB.isEmpty) return false;
    if (plainA == plainB) return true;
    return Ids.hasCyrillic(a) != Ids.hasCyrillic(b) &&
        Ids.romanKey(a) == Ids.romanKey(b);
  }

  /// Whether [wanted], written in one alphabet, is named in [text] in the
  /// other.
  static bool _namedInOtherScript(String wanted, String text) {
    if (Ids.hasCyrillic(wanted) == Ids.hasCyrillic(text)) return false;
    final key = Ids.romanKey(wanted);
    return key.length >= 5 && _containsPhrase(Ids.romanKey(text), key);
  }

  /// Whether the parser read `Song | Artist` as `Artist | Song`.
  ///
  /// The half it filed as the artist has to be the song, and the artist has
  /// to be named in what is left — the other half or the channel.
  static bool _isSwapped(SourceTrack candidate, String title, String artist) {
    final song = Ids.plainKey(candidate.artist);
    final wanted = Ids.plainKey(title);
    final by = Ids.plainKey(artist);
    if (song.length < 4 || wanted.length < 4 || by.length < 3) return false;
    if (!_containsPhrase(song, wanted) && !wanted.startsWith('$song ')) {
      return false;
    }
    return _containsPhrase(
      '${_allWords(candidate.title)} '
      '${Ids.plainKey(candidate.uploaderName ?? '')}',
      by,
    );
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

    // The version the title itself asks for. An import leaves the variant
    // column at "original" and carries `- Slowed` in the name.
    final titleVariant = wantedVariant.isOriginal
        ? TitleParser.detectVariant(title)
        : wantedVariant;
    final lengthGap = duration > Duration.zero &&
            candidate.duration > Duration.zero
        ? (candidate.duration.inSeconds - duration.inSeconds).abs()
        : null;
    final sameVersion = candidate.variant == titleVariant;

    var score = 0;

    // --- title ---------------------------------------------------------
    // Kept rather than added straight in, because zero of it is a verdict:
    // see the "nothing says this is the same song" case at the end.
    var titleScore = 0;

    // An empty key matches another empty key exactly, which is a full-marks
    // title agreement between two names that were never compared at all.
    if (wantedTitle.isEmpty || candidateTitle.isEmpty) {
      titleScore = 0;
    } else if (candidateTitle == wantedTitle) {
      titleScore = 45;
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
      if (duration == Duration.zero) titleScore += 10;
    } else if (candidateTitle.contains(wantedTitle) ||
        wantedTitle.contains(candidateTitle)) {
      titleScore = 30;
    } else {
      titleScore = (_wordOverlap(wantedTitle, candidateTitle) * 30).round();
    }
    // Both names with the version label taken off, once the versions agree.
    if (sameVersion && _selfDescribing.contains(titleVariant)) {
      final core = _coreKey(title);
      final offered = _coreKey(candidate.title);
      if (core.isNotEmpty && core == offered) {
        titleScore = math.max(titleScore, 45);
      } else if (core.isNotEmpty && _containsPhrase(offered, core)) {
        titleScore = math.max(titleScore, 30);
      }
    }
    final plainWanted = Ids.plainKey(title);
    if (plainWanted.isNotEmpty &&
        plainWanted == Ids.plainKey(candidate.title)) {
      titleScore = math.max(titleScore, 45);
    }
    final swapped = titleScore < 30 && _isSwapped(candidate, title, artist);
    if (swapped) titleScore = 30;
    score += titleScore;

    // --- artist --------------------------------------------------------
    final int artistScore;
    if (wantedArtist.isEmpty || candidateArtist.isEmpty) {
      // Same trap as the title above: two names that reduced to nothing are
      // not the same name.
      artistScore = 0;
    } else if (candidateArtist == wantedArtist ||
        _sameName(candidate.artist, artist)) {
      artistScore = 30;
    } else if (swapped ||
        haystack.contains(wantedArtist) ||
        _namedInOtherScript(artist, haystack)) {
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

    // A length to check against, and a candidate that states none — which is
    // every Bandcamp search result. Nothing is wrong with it, but nothing
    // vouches for it either, and the strongest signal this scorer has is
    // silent. Enough to put a candidate whose length *does* agree ahead of
    // it, and to tip a bootleg that only has its name going for it below the
    // bar; not enough to refuse a candidate whose names are right.
    if (duration > Duration.zero && candidate.duration == Duration.zero) {
      score -= 10;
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
        (sameVersion ||
            wantedTitle.contains(Ids.matchKey(candidate.variant.searchTerm)));

    // "Extended" is a statement about length, so an upload that says it and is
    // the length asked for is the recording asked for.
    final extendedToSize = wantedVariant.isOriginal &&
        titleVariant.isOriginal &&
        candidate.variant == TrackVariant.extended &&
        !approximateDuration &&
        lengthGap != null &&
        lengthGap <= 5;

    // The title asks for a slowed, sped-up or instrumental cut and this is
    // the plain song — the same downgrade as when the variant column asks.
    final plainForVersion = wantedVariant.isOriginal &&
        candidate.variant.isOriginal &&
        (_speedVariants.contains(titleVariant) ||
            titleVariant == TrackVariant.instrumental);

    // A cover credited to the artist that was asked for is that artist's
    // recording, not a downgrade of somebody else's.
    //
    // The case: "RADIO TAPOK - Black Betty". Their upload is titled "Black
    // Betty (Cover by Radio Tapok | на русском)", so the parser reads a cover,
    // the library's variant column says original, and the one correct result
    // lost 25 points for being exactly what was asked for — while an unrelated
    // song of theirs, "Чёрный октябрь", collected the +10 for being an
    // original and finished above it. Nearly everything that artist records is
    // a cover, and the same is true of most of a covers channel's catalogue.
    //
    // Narrow on purpose. It needs the artist we asked for to actually appear
    // on the candidate, which is what separates "their cover of this song"
    // from "somebody's cover of this song" — the latter is still a downgrade
    // and still costs 25.
    //
    // And where the uploader is known, it is the uploader who has to be the
    // artist. A name in the title only says whose song it is, which is true
    // of everybody's cover: "Morgan Wallen - Been By Now (Rendition)",
    // uploaded by Ty Greene, names Morgan Wallen and is Ty Greene singing.
    final coverByWantedArtist = wantedVariant.isOriginal &&
        candidate.variant == TrackVariant.cover &&
        _isCheckableArtist(wantedArtist) &&
        haystack.contains(wantedArtist) &&
        _uploadedBy(candidate, wantedArtist);

    // Whether the candidate is some other version of the original asked for.
    // Kept, because it caps the score once everything else has been added.
    var otherVersion = false;

    if (plainForVersion) {
      score -= 70;
    } else if (candidate.variant == wantedVariant ||
        wantedSaysVariant ||
        extendedToSize ||
        coverByWantedArtist) {
      score += 10;
    } else if (wantedVariant.isOriginal) {
      score -= 25;
      otherVersion = true;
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
    final wantedWords = _allWords(title);
    final candidateWords = _allWords(candidate.title);
    for (final unwanted in _djToolTerms) {
      if (_containsPhrase(wantedWords, unwanted)) continue;
      if (_containsPhrase(candidateWords, unwanted)) {
        score -= 25;
        break;
      }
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
    //
    // ## Except when the title and the length settle it between them
    //
    // The trade above was priced on the assumption that the artist is the only
    // corroboration there is. On this library it is not, and the bill came to
    // 236 of 590 refusals landing on exactly this clamp — every one of them
    // one point below the bar, which is the shape of a rule doing something
    // other than what it was written for.
    //
    // What is actually in that pile, measured against the 48 tracks the queue
    // had given up on:
    //
    //  * an artist written in a different script from the one the upload uses
    //    — "Splean" against СПЛИН, "Smyslovye Gallyutsinatsii" against
    //    Смысловые Галлюцинации, "BaishaJAWS" against 白鯊JAWS;
    //  * a rights holder or a studio credited as the artist, which no upload
    //    of the music ever names — "Gaijin Entertainment", "WoT Music Team",
    //    "Starbreeze Entertainment", "物語シリーズ".
    //
    // Neither is a doubt about identity. "Arzagir 4.04 (Intro)" at 88 seconds
    // against an upload called "Arzagir 4.04 (Intro)" of 88 seconds is that
    // recording, whatever the channel is called, and refusing it teaches the
    // user that the wrong-matches screen is where tracks go to be lost.
    //
    // So the clamp stands unless the title and the length *both* say this is
    // the same recording: the title carries the whole of the name asked for,
    // and the length agrees as closely as this scorer knows how to say. That
    // second half is what keeps it honest — every wrong candidate in the
    // measured set fails it, and fails it by a mile rather than by a second
    // ("Stranger Things 2 [Full Album]" at 4298s against 3025s, "RHCP vs Yolka
    // at Can't Stop vs Прованс" at 53s against 23s). A title alone is exactly
    // what the clamp was added to stop being enough, and it still is not.
    if (artistScore == 0 && _isCheckableArtist(wantedArtist)) {
      // Exact, a containment either way, or every word longer than two
      // characters accounted for — the three branches above that are about the
      // names rather than about how many words happen to coincide. Partial
      // overlap is deliberately not enough: that is the branch that scores a
      // fraction of 30, and a fraction of a title is exactly the evidence this
      // clamp exists to distrust.
      final namedInFull = titleScore >= 30;
      // To the second, and not "within a second or two", which is the line
      // this was argued down to rather than the line it started at.
      //
      // A tolerance costs more than it looks. The case directly above — a
      // Korean song called "Dancing on the Edge", by OpalROSE, 199 seconds
      // against the 200 that was asked for — is one second away from the
      // wanted length, and so is the correct SoundCloud upload of "Если в
      // сердце живёт любовь", at 189 against 190. Nothing numeric separates
      // them: one is a different song of nearly the same length and the other
      // is the right recording reported by a source that truncates where the
      // library rounded. Any band wide enough to admit the second admits the
      // first.
      //
      // So the tie is broken on which mistake is worth making. Refusing costs
      // a track that lands in the review list, where its own upload can be
      // chosen by hand in one click; admitting costs a file that is quietly
      // the wrong song and is only ever found by listening to it. Measured
      // over the 48 tracks this library had given up on, exact seconds
      // recovers 20 of them and a two-second band recovers 24 — four tracks,
      // against a guarantee.
      final lengthAgrees = duration > Duration.zero &&
          candidate.duration > Duration.zero &&
          candidate.duration.inSeconds == duration.inSeconds;
      // One second is allowed where the version vouches as well: the same
      // song *and* the same kind of speed edit, whose resulting length is
      // arbitrary. A different edit landing within a second is a coincidence;
      // two sources rounding one length differently is routine.
      final sameSpeedEdit = sameVersion &&
          _speedVariants.contains(titleVariant) &&
          titleScore >= 45 &&
          lengthGap != null &&
          lengthGap <= 1;

      if (!namedInFull || !(lengthAgrees || sameSpeedEdit)) {
        return math.min(score, acceptThreshold - 1);
      }
    }

    // A karaoke cut has the song's name, artist and length, so nothing above
    // can refuse it. The artist counts as asking too: "Hit The Button Karaoke"
    // is a request for one.
    if (_isStandIn(candidate, '$title $artist')) {
      return math.min(score, acceptThreshold - 1);
    }

    // --- nothing says this is the same song ------------------------------
    // The mirror of the rule above, and the one it turned out to be missing.
    // Not a word of the title we asked for appears in the candidate's — not
    // exactly, not as a substring, not one word of overlap — so every point it
    // has is for the artist being right, the length being ordinary and the
    // variant being original, all three of which the artist's *other* songs
    // also have.
    //
    // The case: searching for "RADIO TAPOK - Black Betty" put "Чёрный
    // октябрь" first, on 30 for the exact artist + 10 for the variant + 30 for
    // a length that happened to agree, over the actual Black Betty upload.
    //
    // Capped low rather than at the threshold, because this is about order as
    // much as acceptance: refusing to *auto-download* the wrong song is not
    // much use if it is still drawn at the top of the list the user is reading
    // instead. Below anything with even one word of title agreement, which is
    // worth 30 / word-count at the very least.
    if (titleScore == 0 && wantedTitle.isNotEmpty) {
      return math.min(score, _noTitleEvidenceCeiling);
    }

    // --- a different version is never taken unattended -------------------
    // The penalty above only orders a remix below the original. On its own it
    // lets one through whenever everything else is perfect: "Mexico Honey (DJ
    // Drug War and PRPL NRG Remix)" is the right title, the right artist and
    // the right length, so 45 + 30 + 30 − 25 = 80 took it straight past the
    // bar — measured on a real chart matched without YouTube, where the
    // fallbacks are full of exactly this. A remix is still offered, and still
    // ranked, for someone choosing by hand; it is just not a guess the queue
    // makes on its own.
    if (otherVersion) return math.min(score, acceptThreshold - 1);

    // Nor a speed edit of another degree. "Slowed" and "Super Slowed" share a
    // title, an artist and a label; the length and that one word differ.
    if (wantedVariant.isOriginal &&
        _speedVariants.contains(titleVariant) &&
        ((lengthGap != null && lengthGap > 12) ||
            _heavyEdit.hasMatch(title) !=
                _heavyEdit.hasMatch(candidate.title))) {
      return math.min(score, acceptThreshold - 1);
    }

    return score;
  }

  /// Whether [candidate] was uploaded by [matchKeyedArtist], as far as can be
  /// told: true when the uploader is not known, since then there is nothing
  /// to contradict the names on the upload.
  static bool _uploadedBy(SourceTrack candidate, String matchKeyedArtist) {
    final uploader = Ids.matchKey(candidate.uploaderName ?? '');
    if (uploader.isEmpty) return true;
    return uploader.contains(matchKeyedArtist) ||
        matchKeyedArtist.contains(uploader);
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

  /// Words that mark a DJ tool: the song with a beat-only intro and outro to
  /// mix in and out of, usually with its tempo in the title. Bandcamp is full
  /// of them, filed under the artist's own name.
  ///
  /// Kept apart from [_noiseTerms] because these live *inside* the brackets
  /// that [Ids.matchKey] throws away — "Been By Now (Intro & Outro)" — so
  /// they have to be looked for in a form that keeps them. The older terms
  /// are not moved across: "(Original Mix)" is the original, and reading its
  /// bracket would start charging it for the word "mix".
  static const List<String> _djToolTerms = ['intro', 'outro', 'bpm'];

  /// [text] folded into space-separated words, brackets and all.
  static String _allWords(String text) => Ids.fold(text)
      .replaceAll(RegExp("['’ʼ`]"), '')
      .replaceAll(RegExp(r'[^\p{L}\p{N}\s]', unicode: true), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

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
  bool get isConfident => score >= TrackMatcher.acceptThreshold;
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
