import 'package:flutter/foundation.dart';
import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import '../core/ids.dart';
import '../data/repositories/library_repository.dart';
import '../domain/match_report.dart';
import 'source_models.dart';
import 'source_registry.dart';
import 'title_parser.dart';
import 'track_matcher.dart';
import 'track_source.dart';

/// Where a check has got to, for anything that wants to draw it.
@immutable
class AuditProgress {
  const AuditProgress({
    this.running = false,
    this.done = 0,
    this.total = 0,
    this.found = 0,
    this.unreachable = 0,
  });

  final bool running;

  /// Tracks checked in this run.
  final int done;

  /// Tracks this run set out to check.
  final int total;

  /// Findings so far. Shown live, because on a large library the first ones
  /// arrive long before the last, and a scan that says only "412 of 907" is a
  /// progress bar rather than an answer.
  final int found;

  /// Tracks whose upload could not be reached at all.
  ///
  /// Not a finding: nothing has been learned about them, and they are checked
  /// again next time rather than being written off.
  final int unreachable;

  double get fraction => total <= 0 ? 0 : (done / total).clamp(0.0, 1.0);
}

/// Checks whether the recordings in the library are the songs they claim.
///
/// ## What it is for
///
/// A track imported from Spotify is a name with no audio. The download queue
/// hands that name to [TrackMatcher], which picks an upload, and from then on
/// the library holds the right title over whatever was picked. When the pick
/// is wrong nothing anywhere records the disagreement — the row still says
/// "Kordhell — Murder In My Mind (Slowed + Reverb)" and the file is the plain
/// original. The only thing that ever notices is a person listening, months
/// later, one song at a time.
///
/// So this asks the question the queue never asks again: *given what that
/// upload turned out to be called, would today's matcher have picked it?*
///
/// ## What it costs
///
/// One cheap metadata lookup per track, through [UploadIndex] rather than
/// [TrackSource.details] — see that interface for why the difference is
/// between a one-minute job and a three-hour one.
///
/// ## What it actually catches
///
/// Measured against a real library of 907 matched tracks, by sampling 120 of
/// them by hand: about one in seven pointed at the wrong recording. The
/// failure was overwhelmingly the *version* — a title ending "- slowed",
/// "(Sped Up)", "- VIZE Remix" or "Instrumental Version" matched to the plain
/// original — followed by right-title-wrong-artist. Those two rules, plus the
/// three that need no network at all, found every wrong match in the sample
/// while flagging one track that was fine.
///
/// That last number is why nothing here fixes anything by itself. Some
/// proportion of the list will always be a transliterated title or a channel
/// that spells the artist differently, and the answer to those is a person
/// glancing at two lines of text — which is what the review screen is.
class MatchAudit {
  MatchAudit({
    required LibraryRepository library,
    required SourceRegistry sources,
  })  : _library = library,
        _sources = sources;

  static const String _tag = 'audit';

  /// How many tracks are looked up before the results are written.
  ///
  /// Sized for SoundCloud's batch endpoint, which takes fifty ids at a time,
  /// so one trip through the loop is one request there and a handful of small
  /// parallel ones on YouTube. Small enough that stopping a scan loses at most
  /// this many lookups, and that the list on screen fills in as it goes.
  static const int _batch = 50;

  /// Under this, an upload is not a song.
  ///
  /// The same threshold SoundCloud's adapter uses to refuse a preview, kept
  /// deliberately identical: they are the same judgement about the same thing,
  /// and two numbers would eventually disagree. It caught a twenty-three
  /// second news bulletin filed as a four-minute song.
  static const Duration _shortestSong = Duration(seconds: 45);

  /// Over this, an upload is an album, an OST rip or a set rather than a song.
  ///
  /// Generous on purpose. Real songs run long — Free Bird is nine minutes,
  /// and a library with prog rock in it has more — so this is set where
  /// nothing that is genuinely one recording lives. On the library it was
  /// calibrated against it fired exactly once, on a fifty-minute "Stranger
  /// Things", and never on anything that was fine.
  static const Duration _longestSong = Duration(minutes: 15);

  /// How far a length may drift from the upload's own before it is worth
  /// mentioning.
  ///
  /// The weakest rule here, because for an imported track the two agree by
  /// construction — the length in the library was copied off the match. It
  /// only says anything when they have come apart, which means the row and
  /// the recording are describing different things.
  static const Duration _lengthDrift = Duration(seconds: 20);

  final LibraryRepository _library;
  final SourceRegistry _sources;

  final ValueNotifier<AuditProgress> progress =
      ValueNotifier<AuditProgress>(const AuditProgress());

  bool _stopping = false;

  /// Tracks this run could not look up, so it stops trying.
  ///
  /// Without it a batch of fifty containing twenty unreachable refs hands
  /// those same twenty back on every trip round the loop — they are never
  /// written, so they are never done — and a scan of nine hundred tracks pays
  /// for them eighteen times over. Held only for the length of a run: the next
  /// scan is entitled to assume the network came back.
  final Set<String> _unreachable = <String>{};

  /// Tracks whose recording has not been checked against the current rules.
  int get pendingCount => _library.pendingMatchCheckCount();

  /// How many tracks a full check would look at.
  int get checkableCount => _library.matchCheckableCount();

  /// Findings waiting to be looked at.
  int get openCount => _library.openMatchProblemCount();

  /// The review list, worst first.
  List<MatchProblem> problems() => _library.matchProblems();

  /// Checks everything that has not been checked.
  ///
  /// Returns when there is nothing left or when [stop] was called. Resumable
  /// by construction: each track's verdict is written as it is reached, so a
  /// scan that is interrupted keeps everything it learned and starts from
  /// where it stopped.
  Future<void> scanAll() async {
    if (progress.value.running) return;

    _stopping = false;
    _unreachable.clear();
    final total = _library.pendingMatchCheckCount();
    progress.value = AuditProgress(running: true, total: total);
    log.info(_tag, 'checking $total matched track(s)');

    var done = 0;
    var found = 0;
    var unreachable = 0;

    try {
      while (!_stopping) {
        // Asked for enough to still fill a batch once the ones already given
        // up on are dropped, since the query has no way to know about them.
        final batch = [
          for (final track
              in _library.tracksNeedingMatchCheck(
            limit: _batch + _unreachable.length,
          ))
            if (!_unreachable.contains(track.id)) track,
        ].take(_batch).toList();
        if (batch.isEmpty) break;

        // Answered once per batch rather than once per track: it is a fact
        // about the whole library, and asking it fifty times would be fifty
        // scans of the same table for the same answer.
        final shared = _library.tracksSharingAnUpload();

        final reports = await _check(batch, sharing: shared);
        if (reports.isEmpty) {
          // Nothing in this batch could be looked up. One unlucky fifty is
          // possible; a provider that is down looks exactly the same and would
          // have the loop spinning over the rest of the library for nothing.
          log.warn(_tag, 'nothing in the last batch could be looked up');
          unreachable += batch.length;
          break;
        }

        final answered = {for (final report in reports) report.trackId};
        for (final track in batch) {
          if (!answered.contains(track.id)) _unreachable.add(track.id);
        }

        _library.saveMatchReports(reports);
        done += reports.length;
        unreachable += batch.length - reports.length;
        found += reports.where((report) => report.needsAttention).length;
        progress.value = AuditProgress(
          running: true,
          done: done,
          total: total < done ? done : total,
          found: found,
          unreachable: unreachable,
        );
      }
    } finally {
      progress.value = AuditProgress(
        done: done,
        total: total,
        found: found,
        unreachable: unreachable,
      );
      log.info(
        _tag,
        'checked $done track(s), $found look wrong, '
        '$unreachable could not be reached',
      );
    }
  }

  /// Asks a running scan to stop after the batch it is on.
  void stop() => _stopping = true;

  /// Records that the user has looked at [trackId] and it is right after all.
  void accept(String trackId) => _library.acceptMatch(trackId);

  /// Drops the verdict on [trackId], because its recording is being replaced.
  ///
  /// Called by whatever re-matches or re-picks a track. The row would expire
  /// by itself — it names the ref it is about, and that ref is about to change
  /// — but a user who has just pressed "Re-match" expects the row gone from
  /// the list, not still there being filtered.
  void forget(String trackId) => _library.forgetMatchReport(trackId);

  /// Throws away every verdict, so the next scan re-checks everything.
  ///
  /// The escape hatch for a scan made under rules that have since changed, and
  /// for a user who has dismissed something they should not have.
  void forgetEverything() => _library.forgetAllMatchReports();

  // --------------------------------------------------------------- checking

  /// Looks up [tracks] and judges each one.
  ///
  /// Only tracks that could actually be looked up come back. A ref the
  /// provider could not answer for is left out entirely rather than recorded
  /// as clean or as broken: nothing was learned about it, and both of those
  /// would be an invention.
  Future<List<MatchReport>> _check(
    List<Track> tracks, {
    required Set<String> sharing,
  }) async {
    // Grouped by provider, because that is the unit a lookup batches on: fifty
    // SoundCloud ids are one request, and mixing YouTube's in would make it
    // fifty-one.
    final byProvider = <String, List<Track>>{};
    for (final track in tracks) {
      final source = track.source;
      if (source == null) continue;
      byProvider.putIfAbsent(source.provider, () => []).add(track);
    }

    final reports = <MatchReport>[];
    final now = DateTime.now().toUtc();

    for (final entry in byProvider.entries) {
      final source = _sources.audioSourceFor(entry.key);
      if (source == null) continue;

      final refs = [for (final track in entry.value) track.source!];
      final Map<SourceRef, SourceTrack?> uploads;
      try {
        uploads = await _describe(source, refs);
      } on XPlayFailure catch (failure) {
        log.info(_tag, '${source.displayName} could not be asked '
            '(${failure.code})');
        continue;
      }

      for (final track in entry.value) {
        // Absent means "could not be asked". Present-and-null means the
        // provider answered that it is gone, which is a finding.
        if (!uploads.containsKey(track.source)) continue;
        reports.add(
          judge(
            track: track,
            upload: uploads[track.source],
            sharesUpload: sharing.contains(track.id),
            at: now,
          ),
        );
      }
    }

    return reports;
  }

  /// Looks up what [refs] are called, the cheap way where there is one.
  ///
  /// A source that implements [UploadIndex] answers in bulk. Anything else —
  /// which in practice means a test's fake — is asked one at a time through
  /// the ordinary details call, so the audit works against every source rather
  /// than only against the two that have been taught the shortcut.
  Future<Map<SourceRef, SourceTrack?>> _describe(
    TrackSource source,
    List<SourceRef> refs,
  ) async {
    if (source is UploadIndex) {
      return (source as UploadIndex).describeUploads(refs);
    }

    final answers = <SourceRef, SourceTrack?>{};
    for (final ref in refs) {
      try {
        answers[ref] = await source.details(ref);
      } on SourceFailure catch (failure) {
        // The provider's considered answer that this recording is not there.
        // Anything else — a timeout, a refusal, a rate limit — teaches us
        // nothing about the track and leaves it out of the map.
        if (failure.code == 'source.unavailable') answers[ref] = null;
      } on XPlayFailure {
        // Left out: not an answer about this recording.
      }
    }
    return answers;
  }

  /// The verdict on one track, given what its recording turned out to be.
  ///
  /// [upload] is null when the provider says the recording is gone. Separated
  /// out and left visible so the rules can be tested directly, without a
  /// library, a network or a scan around them — they are the part of this
  /// worth arguing about.
  @visibleForTesting
  static MatchReport judge({
    required Track track,
    required SourceTrack? upload,
    required bool sharesUpload,
    DateTime? at,
  }) {
    final source = track.source ?? SourceRef.local;
    final issues = <MatchIssue>[];

    if (sharesUpload) issues.add(MatchIssue.sharedUpload);

    // The upload's own length where it gave one, the row's otherwise. They are
    // usually the same number — the row copied it off the match — and where
    // they are not, the upload is the one describing the file.
    final length = (upload?.duration ?? Duration.zero) > Duration.zero
        ? upload!.duration
        : track.duration;
    if (length > Duration.zero) {
      if (length < _shortestSong) issues.add(MatchIssue.tooShort);
      if (length > _longestSong) issues.add(MatchIssue.tooLong);
    }

    if (upload == null) {
      issues.add(MatchIssue.gone);
      return MatchReport(
        trackId: track.id,
        source: source,
        issues: issues,
        checkedAt: at ?? DateTime.now().toUtc(),
      );
    }

    final wantedVariant = wantedVariantOf(track);

    // Scored with no length at all, deliberately.
    //
    // The length on an imported row was copied off this very upload when it
    // was matched, so holding one against the other is asking a recording to
    // corroborate itself: a wrong match scores a perfect thirty for duration
    // precisely *because* it is the recording that supplied the number. What
    // is left — the title, the artist, the version — is the evidence that was
    // never circular.
    final score = TrackMatcher.scoreCandidate(
      upload,
      title: track.title,
      artist: track.artist,
      duration: Duration.zero,
      wantedVariant: wantedVariant,
    );

    // The rule the scorer cannot reach on its own.
    //
    // [TrackMatcher] reads the version out of `track.variant`, and on an
    // imported library that column is almost always `original`: 1496 rows of
    // 1510 on the one this was built against, while 120 titles named a version
    // in their text. So "UTOPIA - slowed" was a request for the original as
    // far as the scoring was concerned, the original scored perfectly, and the
    // slowed edit nobody wanted less. Reading the version out of the title —
    // which is where it actually lives — is the single highest-yield check
    // here: eleven of the sample's wrong matches, against one false alarm.
    if (!wantedVariant.isOriginal &&
        !TrackMatcher.isWantedVersion(upload, track) &&
        upload.variant != wantedVariant) {
      issues.add(MatchIssue.wrongVersion);
    }

    // Everything else defers to the matcher's own bar. Naming which part of it
    // failed is this function's job; deciding *that* it failed is not, because
    // a second opinion here is a second set of rules to keep in step with the
    // ones that do the matching.
    if (score < TrackMatcher.acceptThreshold) {
      if (!_namesTheArtist(upload, track)) {
        issues.add(MatchIssue.wrongArtist);
      }
      if (!_agreesOnTitle(upload, track)) {
        issues.add(MatchIssue.wrongSong);
      }
      // Below the bar for a reason none of the above named — usually a pile of
      // small disagreements. Reported as the song being wrong, which is what
      // it amounts to, rather than passed over in silence.
      if (issues.isEmpty) issues.add(MatchIssue.wrongSong);
    }

    if (track.duration > Duration.zero &&
        upload.duration > Duration.zero &&
        (upload.duration - track.duration).abs() > _lengthDrift) {
      issues.add(MatchIssue.wrongLength);
    }

    return MatchReport(
      trackId: track.id,
      source: source,
      uploadTitle: upload.title,
      uploadArtist: upload.artist,
      uploadUploader: upload.uploaderName,
      uploadDuration:
          upload.duration > Duration.zero ? upload.duration : null,
      score: score,
      issues: issues,
      checkedAt: at ?? DateTime.now().toUtc(),
    );
  }

  /// The version [track] is actually asking for.
  ///
  /// The column first, because when somebody has set it they meant it — that
  /// is how a variant added through the versions browser is stored. Falling
  /// back to the title, which is where an imported track carries it and the
  /// column does not.
  @visibleForTesting
  static TrackVariant wantedVariantOf(Track track) => track.variant.isOriginal
      ? TitleParser.detectVariant(track.title)
      : track.variant;

  /// Whether the artist appears anywhere on the upload.
  ///
  /// Anywhere is the point: on YouTube the musician's name turns up in the
  /// video title, in the parsed artist or in the channel, and which of the
  /// three it is says nothing about whether the match is right.
  static bool _namesTheArtist(SourceTrack upload, Track track) {
    final wanted = Ids.matchKey(track.artist);
    // Nothing to check against. Not evidence of a problem — plenty of imports
    // credit a rights holder no upload names — so it passes.
    if (wanted.isEmpty || wanted.length < 3) return true;
    final haystack = '${Ids.matchKey(upload.title)} '
        '${Ids.matchKey(upload.artist)} '
        '${Ids.matchKey(upload.uploaderName ?? '')}';
    return haystack.contains(wanted);
  }

  /// Whether the two titles are recognisably the same song.
  ///
  /// Containment either way, or half the words. Loose on purpose: this only
  /// ever runs on a candidate the scoring has already rejected, and its job is
  /// to say *why* rather than to reject anything itself. A tighter rule here
  /// would put "different song" on a row whose real problem is the artist.
  static bool _agreesOnTitle(SourceTrack upload, Track track) {
    final wanted = Ids.matchKey(track.title);
    final got = Ids.matchKey(upload.title);
    if (wanted.isEmpty || got.isEmpty) return false;
    if (got.contains(wanted) || wanted.contains(got)) return true;

    final wantedWords = wanted.split(' ').toSet();
    final gotWords = got.split(' ').toSet();
    if (wantedWords.isEmpty) return false;
    final shared = wantedWords.intersection(gotWords).length;
    return shared / wantedWords.length >= 0.5;
  }

  void dispose() => progress.dispose();
}
