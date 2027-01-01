import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import '../core/ids.dart';
import '../data/db/attempt_dao.dart';
import '../data/db/download_dao.dart';
import '../data/repositories/library_repository.dart';
import '../data/settings/app_settings.dart';
import '../data/settings/settings_controller.dart';
import '../domain/download_job.dart';
import '../domain/source_attempt.dart';
import '../sources/http_json.dart';
import '../sources/source_health.dart';
import '../sources/source_models.dart';
import '../sources/source_registry.dart';
import '../sources/track_matcher.dart';
import '../sources/track_source.dart';
import '../sources/ytdlp_source.dart';
import 'file_downloader.dart';
import 'pacer.dart';
import 'rate_governor.dart';

/// Runs the download queue.
///
/// Owns the whole path from "user asked for this track" to "there is a
/// playable file and a complete library entry": resolving a stream, choosing
/// the quality, transferring bytes, moving the file into place, and then
/// filling in lyrics and cover art.
///
/// Nothing is transcoded. The source already serves Opus, so the bytes that
/// arrive are the bytes that get stored.
/// Something that can fetch a YouTube video's audio through the user's own
/// browser: the browser extension, reached over the loopback bridge.
///
/// The queue's way past an address YouTube refuses. The browser the user
/// watches YouTube in is on the same connection and is not refused, because
/// its player holds a session YouTube attested itself; the extension collects
/// the audio that player downloads and hands it over. See
/// `imports/browser_bridge.dart`.
abstract interface class BrowserFetcher {
  /// Whether an extension is connected and taking work right now.
  bool get available;

  /// Has the browser fetch [videoId] and write it to [partialPath].
  ///
  /// Returns what arrived. Throws a [SourceFailure] when the browser could
  /// not, and a [CancelledFailure] when [token] trips first.
  Future<StreamCandidate> fetch({
    required String videoId,
    required String title,
    required String partialPath,
    required CancellationToken token,
    required void Function(int done, int total) onProgress,
  });
}

class DownloadManager extends ChangeNotifier {
  DownloadManager({
    required DownloadDao dao,
    required LibraryRepository library,
    required SourceRegistry sources,
    required SettingsController settings,
    SourceAttemptDao? attempts,
    FileDownloader? downloader,
    Duration Function(int attempts)? retryDelay,
    Duration requeueDelay = const Duration(seconds: 2),
    List<Duration>? cooldownSteps,
    SourceHealth? health,
    RateGovernor? governor,
    Duration recoverySweep = const Duration(minutes: 5),
    http.Client? artworkClient,
  })  : _dao = dao,
        _attempts = attempts,
        _health = health ?? SourceHealth(ladder: cooldownSteps),
        _governor = governor ?? RateGovernor(),
        _recoverySweep = recoverySweep,
        _library = library,
        _sources = sources,
        _settings = settings,
        _downloader = downloader ?? FileDownloader(),
        _retryDelay = retryDelay ?? _defaultRetryDelay,
        _requeueDelay = requeueDelay,
        _artworkClient = artworkClient ?? http.Client() {
    _governor.restore(_settings.value.learnedSpacing);
    _startRecoverySweep();
  }

  final DownloadDao _dao;

  /// The user's browser, when the extension is installed. Set once the bridge
  /// exists, which is built after this.
  BrowserFetcher? browserFetcher;

  /// Until when YouTube downloads go to the browser first.
  ///
  /// Set whenever the browser rescues a download YouTube refused directly.
  /// That refusal is about the address, so the next track would be refused
  /// the same way: asking YouTube first would cost every track the time it
  /// takes to be turned away. Lapses on its own, so a connection that recovers
  /// — the VPN switched off — is used directly again.
  DateTime? _browserFirstUntil;

  static const Duration _browserFirstFor = Duration(minutes: 30);

  /// What each source has already said about each track, kept across runs.
  ///
  /// Optional so a test that is not about this can leave it out and get the
  /// old behaviour — every source asked afresh, nothing written down. See
  /// [SourceAttempt] for what it buys when it is there.
  final SourceAttemptDao? _attempts;

  final LibraryRepository _library;
  final SourceRegistry _sources;
  final SettingsController _settings;
  final FileDownloader _downloader;

  /// Fetches cover images. A plain client rather than [JsonHttp]: the reply is
  /// a JPEG, and injectable so a test can prove the bytes reach the disk
  /// without reaching the network.
  final http.Client _artworkClient;

  /// How long to wait before retrying after attempt number N.
  ///
  /// Injectable so tests can exercise the retry path without sitting out the
  /// real backoff.
  final Duration Function(int attempts) _retryDelay;

  /// How long a job waits after losing a race for a shared recording.
  final Duration _requeueDelay;

  static Duration _defaultRetryDelay(int attempts) =>
      Duration(seconds: 3 * attempts);

  /// How much longer to wait after being rate limited than after a plain
  /// failure. With the default backoff that is 30 s, then a minute, then 90 s.
  static const int _rateLimitBackoff = 10;

  static const String _tag = 'downloads';

  final Map<String, CancellationToken> _running = {};
  final Map<String, DownloadProgress> _progress = {};

  /// Recordings being fetched right now, keyed `provider:baseId`.
  ///
  /// Stops thirty chapter jobs from each downloading the same long video. The
  /// completer is what the other twenty-nine wait on, so they sit idle instead
  /// of bouncing through the queue while the first one transfers.
  final Map<String, Completer<void>> _activeSources = {};

  /// Jobs that must not be started again before the given time.
  ///
  /// A job the runner hands back to the queue is picked straight back up: the
  /// runner pumps the queue the moment a job returns. Without a deferral, a
  /// job that returns itself to `queued` is restarted immediately and the two
  /// spin against each other as fast as the event loop allows, which is what
  /// froze the app whenever a download was in progress.
  final Map<String, DateTime> _deferred = {};

  /// The provider each running job is fetching from *now*.
  ///
  /// Distinct from [_jobProviders], which is what the queue read off the row
  /// when it started the job and is what the per-provider concurrency cap is
  /// counted against. This one follows the job when the matcher moves it to a
  /// different source mid-flight, and exists so a failure is recorded against
  /// the catalogue that actually produced it.
  final Map<String, String> _jobCurrentProvider = {};

  /// Recordings that just failed, keyed the same way.
  ///
  /// When one long video cannot be fetched, every track cut from it is going
  /// to fail for the identical reason. Without this each one separately
  /// re-resolves the manifest — work heavy enough to lock the UI for minutes
  /// on a thirty-track compilation — only to report the same error thirty
  /// times. Cleared whenever the user retries.
  final Map<String, XPlayFailure> _failedSources = {};

  /// Which recording each running job is fetching, so a failure can be
  /// attributed back to its source.
  final Map<String, String> _jobSourceKeys = {};

  /// Jobs the user cancelled by hand, as opposed to ones whose token tripped
  /// for some other reason.
  ///
  /// The two are the same exception and they need opposite treatment: a token
  /// tripped by a pause or from inside the transfer must leave the row
  /// startable, while "cancel" means the user is done with it.
  ///
  /// [cancel] does write `cancelled` to the row, but that write is not proof of
  /// anything by the time the failure arrives: the runner overwrites the row
  /// with `downloading` the moment its stream resolves, and a cancel that
  /// lands in between was being read back as "the token tripped internally"
  /// and quietly requeued — so the job the user cancelled downloaded itself
  /// anyway. Who asked is a fact about the request, not about the row, so it
  /// is recorded as one.
  final Set<String> _userCancelled = {};

  /// Which lane each running job belongs to.
  ///
  /// Decided once, when the job is started, rather than re-read from the row:
  /// "move to the front of the queue" rewrites the priority, and a transfer
  /// that changed lane halfway through would start being paced — or stop —
  /// mid-file.
  final Map<String, DownloadLane> _lanes = {};

  /// How many bulk transfers are running right now.
  int get _bulkRunning =>
      _lanes.values.where((lane) => lane == DownloadLane.bulk).length;

  /// Which provider each running job took its slot as.
  ///
  /// Read from the queue when the job is started rather than from the track as
  /// it stands, so that a job which re-matches to another source halfway
  /// through keeps the slot it was given. Slots are about who is being asked
  /// for how much at once; re-shuffling them mid-transfer would let a provider
  /// quietly exceed its share.
  final Map<String, String> _jobProviders = {};

  int _runningFor(String provider) =>
      _jobProviders.values.where((key) => key == provider).length;

  bool _pumping = false;
  bool _paused = false;

  /// Asked to let go of a track's file before it is replaced, and told again
  /// once the replacement has landed.
  ///
  /// Set by [AppServices], which builds the player after this object — the
  /// queue has to exist first so that pressing play on something undownloaded
  /// can fetch it. Both are optional so the manager stays constructible in a
  /// test with no player behind it.
  Future<void> Function(String trackId)? onAudioReplacing;
  void Function(String trackId)? onAudioReplaced;

  /// Counts tracks that have gained a playable file.
  ///
  /// The runner writes the finished file straight into the database, which the
  /// library views read once and cache. This is what tells them something they
  /// are showing has changed underneath them, without making them re-query on
  /// every progress tick.
  int get completions => _completions;
  int _completions = 0;

  /// Live progress for a job, if it is transferring right now.
  DownloadProgress? progressFor(String jobId) => _progress[jobId];

  bool get isPaused => _paused;

  int get activeCount => _running.length;

  /// How many queue rows the downloads screen is handed at once.
  ///
  /// A queue built from an imported Spotify export runs to four figures, and
  /// the list is re-read on every notification — several a second while
  /// transfers report progress. Building a window's worth costs nothing;
  /// building all of it, repeatedly, is what made a large import feel like a
  /// stall. What the cap drops is the tail of a queue ordered active-first, so
  /// nothing the user is watching is ever outside it, and [summary] still
  /// counts every row.
  static const int queueViewLimit = 150;

  /// The head of the queue, at most [queueViewLimit] rows.
  List<DownloadJob> get jobs => _dao.all(limit: queueViewLimit);

  /// Every row, however many there are. For bulk operations, not for drawing.
  List<DownloadJob> get allJobs => _dao.all();

  DownloadQueueSummary get summary => _dao.summary();

  // ------------------------------------------------------------------ queue

  /// Queues [track] for download at [quality], or the default from settings.
  ///
  /// Already-downloaded tracks are skipped rather than re-fetched.
  DownloadJob? enqueue(Track track, {AudioQuality? quality, int priority = 0}) {
    if (track.isDownloaded) return null;

    final existing = _dao.byTrack(track.id);
    if (existing != null && !existing.state.isTerminal) return existing;
    if (existing != null) _dao.remove(existing.id);

    final now = DateTime.now().toUtc();
    final job = DownloadJob(
      id: Ids.uuid(),
      trackId: track.id,
      quality: quality ?? _settings.value.downloadQuality,
      state: DownloadState.queued,
      priority: priority,
      createdAt: now,
      updatedAt: now,
    );
    _dao.enqueue(job);
    notifyListeners();
    unawaited(pump());
    return job;
  }

  /// Queues many tracks at once, as a playlist import does.
  ///
  /// Deliberately not a loop over [enqueue]. An imported Spotify export is
  /// four figures of tracks in one go, and per-track that was one SELECT, one
  /// INSERT in its own transaction, one listener notification and one pump
  /// each — thousands of disk flushes and thousands of full rebuilds of a
  /// screen showing the very list being written. Here it is two queries, one
  /// transaction, one notification and one pump however many tracks arrive.
  void enqueueAll(Iterable<Track> tracks, {AudioQuality? quality}) {
    final wanted = [
      for (final track in tracks)
        if (!track.isDownloaded) track,
    ];
    if (wanted.isEmpty) return;

    final existing = _dao.byTracks(wanted.map((track) => track.id));

    // A finished or cancelled job for the same track is stale and makes way
    // for the new one; an unfinished one is already doing this work.
    final stale = <String>[];
    final fresh = <DownloadJob>[];
    final now = DateTime.now().toUtc();
    final chosenQuality = quality ?? _settings.value.downloadQuality;

    for (final track in wanted) {
      final job = existing[track.id];
      if (job != null && !job.state.isTerminal) continue;
      if (job != null) stale.add(job.id);
      fresh.add(
        DownloadJob(
          id: Ids.uuid(),
          trackId: track.id,
          quality: chosenQuality,
          state: DownloadState.queued,
          createdAt: now,
          updatedAt: now,
        ),
      );
    }

    if (stale.isNotEmpty) _dao.removeAll(stale);
    if (fresh.isNotEmpty) _dao.enqueueAll(fresh);

    log.info(_tag, 'queued ${fresh.length} track(s)');
    notifyListeners();
    unawaited(pump());
  }

  /// Queues whichever of [trackIds] has no audio on this device yet.
  ///
  /// What "the library just gained songs whose files it does not have" turns
  /// into. An archive import and a sync pull both carry metadata only — by
  /// design, since audio is large and re-fetchable — so every row they bring in
  /// arrives named but silent, and until this existed the thing that started
  /// those downloads was the user, selecting them by hand. An import that ends
  /// with a library full of unplayable rows is not an import anybody wanted.
  ///
  /// Unlike [enqueueAll] this leaves a track that already has a queue row
  /// alone, whatever state that row is in — failed and cancelled included. A
  /// sync runs again whenever the user syncs, and a row it touched again is a
  /// row this would see again: re-queuing a download the user cancelled would
  /// overrule them, and re-queuing one that failed because no source has the
  /// song would retry it forever. Both already have their own buttons.
  ///
  /// Tracks with no source, or whose source is a file on the *other* device,
  /// are skipped. There is nowhere to fetch those from, so a job for one can
  /// only fail — see [_execute], which refuses them.
  ///
  /// Returns how many were queued.
  int queueMissing(Iterable<String> trackIds, {AudioQuality? quality}) {
    final wanted = <Track>[];

    // Chunked because both lookups bind one SQL variable per id, and an
    // archive written by a large library arrives with thousands of them.
    for (final chunk in _chunked(trackIds.toSet())) {
      final queued = _dao.byTracks(chunk);
      for (final track in _library.tracksByIds(chunk)) {
        if (track.deleted || track.isDownloaded) continue;
        if (queued.containsKey(track.id)) continue;
        final source = track.source;
        if (source == null || source.isLocal) continue;
        wanted.add(track);
      }
    }

    if (wanted.isEmpty) return 0;
    enqueueAll(wanted, quality: quality);
    return wanted.length;
  }

  /// Splits [values] into batches SQLite will accept as bound parameters.
  static List<List<String>> _chunked(Iterable<String> values, [int size = 400]) {
    final all = values.toList(growable: false);
    return [
      for (var start = 0; start < all.length; start += size)
        all.sublist(start, (start + size).clamp(0, all.length)),
    ];
  }

  /// Undoes the matcher's choice of recording for [track].
  ///
  /// "Re-download" used to mean only "fetch that file again". But the ref the
  /// matcher wrote at download time survives the file, and [_downloadAndCommit]
  /// runs the matcher only for a track whose ref is *not* already an audio
  /// source — so a track matched to the wrong recording was re-fetched from
  /// that same wrong recording, every time, for good. The one thing the user
  /// wanted to change was the one thing the button could not change.
  ///
  /// So the audio ref is put back to the origin the track was imported under —
  /// its Spotify entry, or whatever else named it without offering audio — and
  /// the next download starts by asking the matcher again.
  ///
  /// Returns the track as it now stands, saved. A track with no such origin is
  /// returned untouched: a song added straight from a SoundCloud or YouTube
  /// search *is* that upload, the user picked it, and re-downloading it must
  /// not quietly go looking for a different one.
  Track forgetMatch(Track track) {
    final current = track.source;
    if (current == null || current.isLocal) return track;
    // Not a ref the matcher chose, so there is nothing to undo.
    if (_sources.audioSourceFor(current.provider) == null) return track;

    final origin = _originRefFor(track);
    if (origin == null) return track;

    final reset = track.copyWith(source: origin);
    _library.save(reset);
    // Struck off, so the matcher cannot simply choose it again. Putting the
    // ref back to the origin makes the matcher run; it does not make it reach
    // a different conclusion, and on its own that is a button that deletes a
    // file and downloads the identical bytes back into it. See
    // [TrackMatcher.findAudioFor]'s `exclude`.
    _rejectMatch(track.id, current);
    // Any verdict the audit reached was about the recording being abandoned
    // here. It would expire on its own — it names the ref it judged — but the
    // review list should lose the row the moment the user acts on it, not on
    // the next scan.
    _library.forgetMatchReport(track.id);
    // Matching again means asking again, and every source that wrote this
    // track off would otherwise be skipped — leaving the matcher to re-run
    // with the one provider the user has just rejected struck off as well, and
    // nothing at all left to ask.
    _attempts?.clear(track.id);
    log.info(_tag, '${track.title}: forgetting $current, will match again');
    return reset;
  }

  /// Recordings a track has been told, by a person, not to use again.
  ///
  /// Keyed by track id and holding `provider:id`, and deliberately per-process
  /// rather than stored: this is a fact about the run of the queue the user is
  /// watching, and a permanent blacklist would be a much larger promise than
  /// the review screen is asking for — a track whose only good upload was
  /// temporarily broken should not be barred from it for ever.
  ///
  /// Bounded the crude way. Even "re-match everything" on a large library adds
  /// one entry per track, so the ceiling exists to stop a pathological session
  /// growing without limit rather than because the ordinary case comes close.
  final Map<String, Set<String>> _rejectedMatches = {};

  static const int _rejectedMatchLimit = 5000;

  void _rejectMatch(String trackId, SourceRef ref) {
    if (_rejectedMatches.length > _rejectedMatchLimit) {
      _rejectedMatches.clear();
    }
    (_rejectedMatches[trackId] ??= <String>{})
        .add('${ref.provider}:${ref.baseId}');
  }

  /// What the matcher may not answer with for [trackId].
  Set<String> rejectedMatchesFor(String trackId) =>
      _rejectedMatches[trackId] ?? const {};

  /// The ref [track] was known by before an audio source was matched to it.
  ///
  /// Anything that is not an audio provider qualifies: a Spotify entry, or the
  /// `lookup` placeholder a compilation's track list is imported under. Both
  /// mean "named, but with no audio yet", which is precisely the state the
  /// matcher exists to resolve.
  SourceRef? _originRefFor(Track track) {
    for (final ref in _library.sourcesFor(track.id)) {
      if (ref.isLocal) continue;
      if (_sources.audioSourceFor(ref.provider) != null) continue;
      return ref;
    }
    return null;
  }

  /// Downloads [track] from [chosen], because the user said so.
  ///
  /// The end of the road the matcher cannot always finish. Whatever it decided
  /// — a wrong recording, or nothing at all — is replaced outright: this ref
  /// was not guessed, so nothing here second-guesses it. The job jumps the
  /// queue, since somebody is watching it.
  Future<DownloadJob?> useSource(
    Track track,
    SourceTrack chosen, {
    AudioQuality? quality,
  }) async {
    // Whatever is on disk was fetched from a recording the user has just
    // rejected by picking a different one. If that is what is playing, the
    // engine has to let the file go before it can be deleted — and be told to
    // pick the new one up when it arrives.
    if (track.isDownloaded) {
      await onAudioReplacing?.call(track.id);
      await _library.removeDownload(track.id);
    }

    final current = _library.track(track.id) ?? track;
    final picked = current.copyWith(
      source: chosen.ref,
      artworkUrl: current.artworkUrl ?? chosen.artworkUrl,
      // A Spotify export carries no length. The upload the user pointed at
      // does, and it is now the best number anyone has.
      duration: current.duration > Duration.zero
          ? current.duration
          : chosen.duration,
    );
    _library.save(picked);
    // Same as in [forgetMatch]: the recording that was judged is not the one
    // being fetched now.
    _library.forgetMatchReport(picked.id);

    // The failed row describes an attempt at a recording nobody is going to
    // fetch now, and leaving it there would show the old error against a
    // download that has started again.
    final existing = _dao.byTrack(picked.id);
    if (existing != null) remove(existing.id);

    // This recording may itself be one that failed earlier — the user is
    // entitled to insist, and to not sit out a backoff they did not cause.
    _failedSources.remove('${chosen.ref.provider}:${chosen.ref.baseId}');
    // Whatever the search concluded about this source and this song, the user
    // is looking at a recording from it. Only that one verdict goes: the other
    // sources have said nothing that this contradicts.
    _attempts?.clearProvider(picked.id, chosen.ref.provider);
    _health.wakeAll();

    log.info(_tag, '${picked.title}: user chose ${chosen.ref}');
    return enqueue(picked, quality: quality, priority: 100);
  }

  /// Moves a job to the front, for when the user presses play on something
  /// that is still waiting behind a large import.
  void prioritise(String trackId) {
    final job = _dao.byTrack(trackId);
    if (job == null || job.state.isTerminal) return;
    _dao.update(job.copyWith(priority: job.priority + 100));
    notifyListeners();
    unawaited(pump());
  }

  void cancel(String jobId) {
    _userCancelled.add(jobId);
    _running[jobId]?.cancel();
    final job = _dao.byId(jobId);
    if (job != null) {
      _dao.update(job.copyWith(state: DownloadState.cancelled));
    }
    notifyListeners();
  }

  /// Removes a job from the queue entirely.
  ///
  /// Must go through here rather than straight to the DAO: the downloads
  /// screen watches this object, so a direct DAO write leaves the list showing
  /// a row that no longer exists until something else happens to rebuild it.
  void remove(String jobId) {
    // Cancel, but leave `_running` alone: the job is still unwinding, and
    // forgetting it here frees a concurrency slot that is not free yet, which
    // lets the runner start more transfers than the user allowed.
    _running[jobId]?.cancel();
    _progress.remove(jobId);
    _deferred.remove(jobId);
    _userCancelled.remove(jobId);
    _dao.remove(jobId);
    notifyListeners();
  }

  /// Clears finished and cancelled jobs.
  void clearFinished() {
    _dao.removeCompleted();
    notifyListeners();
  }

  void retry(String jobId) {
    final job = _dao.byId(jobId);
    if (job == null) return;
    // The user is explicitly asking to try again, so forget what we learned
    // about this recording being unavailable, and do not make them sit out a
    // backoff they did not ask for.
    _failedSources.clear();
    _deferred.remove(jobId);
    // And what the sources said, which is the same instruction one layer down:
    // without this the matcher would skip every provider that has already
    // written this track off, which is usually all of them — so the button
    // would re-run a search whose answer was decided before it was pressed.
    _attempts?.clear(job.trackId);
    // Asking for it again withdraws the cancellation, if that is what stopped
    // it. Left behind, the flag would stop the retry the moment it started.
    _userCancelled.remove(jobId);
    _dao.update(
      job.copyWith(
        state: DownloadState.queued,
        attempts: 0,
        failure: null,
        bytesDone: 0,
      ),
    );
    notifyListeners();
    unawaited(pump());
  }

  void retryAllFailed() {
    _failedSources.clear();
    _deferred.clear();
    // Read before the requeue: a moment later these rows no longer say
    // `failed` and there is nothing left to ask.
    _attempts?.clearAll(_dao.trackIdsIn(const [DownloadState.failed]));
    // "Try again" also means "and stop sitting out whatever wait you were in",
    // and it gives the automatic sweep its budget back.
    _health.clear();
    _sweeps.clear();
    final count = _dao.requeue(
      const [DownloadState.failed],
      clearFailure: true,
    );
    if (count == 0) return;
    log.info(_tag, 'retrying $count failed download(s)');
    notifyListeners();
    unawaited(pump());
  }

  void pause() {
    _paused = true;
    for (final jobId in _running.keys.toList()) {
      _running[jobId]?.cancel();
      // Record the pause in the row as well as in memory. Cancelling the token
      // only stops the transfer; without this the row keeps whatever active
      // state it had, and `nextPending` never looks at those again — which is
      // how a paused download became one that could never be resumed.
      final job = _dao.byId(jobId);
      if (job != null && job.state.isActive) {
        _dao.update(job.copyWith(state: DownloadState.paused));
      }
    }
    notifyListeners();
  }

  void resume() {
    _paused = false;
    _failedSources.clear();
    _deferred.clear();
    // Resuming requeues cancelled rows on purpose, so the flags that would
    // stop them again go too.
    _userCancelled.clear();
    // Pressing play on a paused queue is also "try now" for a wait it is
    // sitting out. The strikes survive, so it starts again gently.
    _health.wakeAll();
    _governor.wake();
    // Anything the pause stopped goes back in the queue, in one statement
    // rather than one per row: a paused import can be thousands of them.
    _dao.requeue(const [DownloadState.paused, DownloadState.cancelled]);
    notifyListeners();
    unawaited(pump());
  }

  // ------------------------------------------------------------ rate limits

  // YouTube does not answer a thousand requests in an afternoon without
  // noticing. When it starts refusing, the worst thing a queue can do is keep
  // three transfers going and retry each one on its own schedule: every
  // refused request extends the block, and per-job backoff means the other two
  // slots go on knocking throughout.
  //
  // So a refused source is rested — but only that source. Resting all of them
  // together is what this used to do, and it meant a YouTube block stopped the
  // SoundCloud downloads that were working perfectly, then let them resume one
  // at a time. Since about three quarters of an imported library can be
  // fetched from either, a queue that steers around a blocked provider is
  // faster than one that waits for it, by a very large margin.
  //
  // The queue only stops outright when there is nowhere left to steer to.

  /// Which sources are answering. Shared with the matcher, so a refusal
  /// collected while searching also stops the queue reaching for that source,
  /// and the other way round.
  final SourceHealth _health;

  SourceHealth get health => _health;

  /// Names of the audio providers the queue can turn to, for [_health] to key
  /// on.
  ///
  /// The searched ones only. A source switched off in settings is never asked,
  /// so it never rests either, and counting it would mean the queue could
  /// never tell that every source it actually uses is refusing.
  Iterable<String> get _audioKeys =>
      _sources.searchSources.map((source) => source.key);

  /// True while every audio source is sitting out a refusal.
  bool get _inCooldown => _health.allResting(_audioKeys);

  /// True while the queue has nowhere to fetch from.
  bool get isRateLimited => _inCooldown;

  /// How long until the queue starts again, or null when it is not waiting.
  ///
  /// The shortest of the waits: that is the one that decides when work can
  /// start again.
  Duration? get cooldownRemaining {
    Duration? soonest;
    for (final key in _audioKeys) {
      final left = _health.remainingFor(key);
      if (left == null) return null;
      if (soonest == null || left < soonest) soonest = left;
    }
    return soonest;
  }

  /// Whether some — but not all — of the sources are resting.
  ///
  /// The downloads screen says so, because it explains why a queue that is
  /// visibly running is running slower than it was.
  bool get isThrottled => !_inCooldown && _health.resting.isNotEmpty;

  /// The sources currently sitting out, by display name.
  List<String> get restingSources => [
        for (final source in _sources.audioSources)
          if (!_health.isAvailable(source.key)) source.displayName,
      ];

  // ---------------------------------------------------------------- pacing

  /// Decides how fast the bulk lane may ask, and learns the answer.
  ///
  /// Health, above, deals with a source that has already refused. This deals
  /// with not being refused in the first place, which is a different job: the
  /// blocks the queue used to sit out were mostly ones it had earned by
  /// running three transfers flat out until something gave.
  final RateGovernor _governor;

  RateGovernor get governor => _governor;

  /// Whether pacing is switched on at all.
  bool get _pacingOn => _settings.value.bulkPace != BulkPace.unlimited;

  /// Whether the queue is deliberately holding itself back right now.
  bool get isPacing => _pacingOn && _bulkRunning > 0;

  /// How the current pace reads to a person, for the downloads screen.
  ///
  /// Both halves, because they are separately surprising: the gap between
  /// requests is what the governor learned, and the transfer speed is what the
  /// user chose. A queue that is visibly slow for two different reasons should
  /// not have to be guessed at.
  String get paceDescription {
    if (!_pacingOn) return 'Full speed';
    final times = _settings.value.bulkPace.multiplier.toInt();
    final provider = _sources.audio.key;
    return _governor.isSpacing(provider)
        ? '${_governor.describe(provider)}, $times× playback speed'
        : 'Imports held at $times× playback speed';
  }

  /// Waits until [lane] may call [provider].
  ///
  /// Interactive jobs are never held: being made to wait on a track you just
  /// clicked is the exact cost this whole mechanism exists to avoid, and one
  /// request does not move a limit measured in hundreds.
  Future<void> _awaitTurn(String provider, DownloadLane lane) async {
    if (!_pacingOn) return;
    await _governor.acquire(provider, lane);
  }

  /// Holds [TrackMatcher]'s searches to the same pace as its transfers.
  ///
  /// Matching is a search, and until now it was the one request an import made
  /// that the governor never saw: transfers were spaced and the hundreds of
  /// queries that chose what to transfer were not. "Retry failed" on a long
  /// list is the worst case and the one that was measured — two providers,
  /// up to three queries each, per track, with nothing between them.
  SearchPacer _searchPacer(DownloadJob job) => (provider) => _awaitTurn(
        provider,
        _lanes[job.id] ?? DownloadLane.forPriority(job.priority),
      );

  /// Wraps [bytes] so a bulk transfer reads at something like playback speed.
  ///
  /// Returns the stream untouched for the interactive lane, for an unpaced
  /// setting, or for a stream whose bitrate the provider did not report —
  /// there being no realtime to take a multiple of.
  Stream<List<int>> _paced(
    Stream<List<int>> bytes,
    StreamCandidate stream,
    DownloadLane lane,
  ) {
    if (lane == DownloadLane.interactive) return bytes;
    final pacer = BytePacer.forStream(
      bitrateKbps: stream.bitrateKbps,
      multiplier: _settings.value.bulkPace.multiplier,
    );
    return pacer == null ? bytes : pacer.pace(bytes);
  }

  /// Writes the learned spacing back to settings.
  ///
  /// Only after a refusal: that is the event that carries information worth
  /// keeping, and the relaxation steps in between are a hundred writes an hour
  /// saying the same thing more slowly.
  void _persistSpacing() {
    final learned = <String, int>{
      for (final entry in _governor.toJson().entries)
        if (entry.value is int) entry.key: entry.value! as int,
    };
    _settings.update((current) => current.copyWith(learnedSpacing: learned));
  }

  int get _concurrencyLimit => _settings.value.maxConcurrentDownloads;

  /// How many of the slots a single provider may hold.
  ///
  /// One is kept back for somebody else whenever somebody else has work. The
  /// queue used to be provider-blind, and on a real run that meant this: a
  /// stretch of SoundCloud-matched tracks took all three slots, each one sat
  /// out four fifteen-second segment timeouts, and for sixteen minutes not a
  /// single YouTube track — every one of which would have downloaded in
  /// seconds — was started at all. A provider having a bad afternoon should
  /// cost its own tracks, not the whole queue.
  ///
  /// [pending] is which providers have work waiting. With only one of them
  /// there is nobody to hold a slot for, so the reservation is dropped rather
  /// than leaving a slot idle in front of a queue that could use it.
  ///
  /// Measured against the bulk lane's share rather than the whole pool, since
  /// that is the pool these jobs are actually drawn from. It matters at the
  /// small end, which is where most people are: with three slots and pacing on
  /// the bulk lane has two, and a cap counted off three would have let one
  /// provider hold both of them — the starvation this is here to end, arrived
  /// at by arithmetic.
  int _providerLimit(Set<String> pending) {
    final limit = _bulkConcurrencyLimit;
    if (limit <= 1) return limit;
    final distinct = {...pending, ..._jobProviders.values};
    return distinct.length <= 1 ? limit : limit - 1;
  }

  /// How many slots the bulk lane may occupy.
  ///
  /// One is held back whenever there is more than one, so a track the user
  /// clicks during a large import starts now rather than behind three paced
  /// transfers. Paced transfers hold their slot for far longer than they used
  /// to, which is what turns "wait for a slot" from a moment into a minute.
  int get _bulkConcurrencyLimit =>
      _concurrencyLimit > 1 && _pacingOn ? _concurrencyLimit - 1 : _concurrencyLimit;

  /// Ends the wait now, because the user asked.
  ///
  /// The strikes stay: the refusals were real, and going straight back to three
  /// parallel transfers is how they are earned again. This only says "try
  /// sooner than you were going to".
  void resumeNow() {
    _health.wakeAll();
    // Same bargain as the strikes above: the booked slots are released so the
    // next request goes now, but the pace those slots were spaced by was
    // learned from real refusals and is not thrown away on a button press.
    _governor.wake();
    // The jobs that ran into the refusal are being held back until it lifts,
    // and lifting it without releasing them is a button that appears to do
    // nothing for half a minute.
    _deferred.clear();
    notifyListeners();
    unawaited(pump());
  }

  /// Rests the source that refused, and cancels only its transfers.
  void _enterCooldown(XPlayFailure failure) {
    final service = failure is RateLimitFailure
        ? _sources.providerKeyFor(failure.service)
        : _sources.audio.key;

    // Whether this call is what starts the rest, rather than one more job
    // running into a rest that is already under way. [SourceHealth] draws the
    // same line for the ladder — a refusal collected during a rest does not
    // make it longer — and the sweep below needs it for the same reason.
    final entering = _health.isAvailable(service);
    _health.noteRefusal(service, failure);

    // Stop what is in flight *against that source*. Those requests are going
    // to be refused too, and each one refused makes the block longer. A
    // transfer from a different provider is none of this one's business.
    //
    // Once, at the start of the rest. Every job that goes on to want this
    // source arrives here too — a matcher that could not ask it reports the
    // wait as a refusal, and a long queue produces one per track — and
    // sweeping on each of those would cancel whatever the previous sweep's
    // [pump] had just started. Fifty-two held tracks would spend the rest
    // starting transfers and killing them.
    if (entering) {
      for (final entry in _jobSourceKeys.entries.toList()) {
        if (entry.value.startsWith('$service:')) _running[entry.key]?.cancel();
      }
    }
    notifyListeners();
    unawaited(pump());
  }

  /// Notes that a transfer from [provider] finished cleanly.
  void _noteSuccess(String provider) {
    _health.noteSuccess(provider);
    if (_pacingOn) _governor.noteSuccess(provider);
  }

  /// Tells the governor a provider pushed back, when that is what happened.
  ///
  /// Wider than [_enterCooldown], deliberately. A cooldown is only entered for
  /// an outright rate limit, but "sign in to confirm you're not a bot" and a
  /// run of timeouts are the same message delivered more politely, and the
  /// pace should come down for those too — before they escalate into the
  /// refusal that does stop the queue.
  void _noteBackPressure(DownloadJob job, XPlayFailure failure) {
    if (!_pacingOn || !RateGovernor.isPressure(failure)) return;

    final provider = failure is RateLimitFailure
        ? _sources.providerKeyFor(failure.service)
        : _jobSourceKeys[job.id]?.split(':').first;
    if (provider == null) return;

    // A provider that is already resting has had its refusal counted once, by
    // whichever request actually collected it. Everything arriving afterwards
    // is that same refusal reaching the other jobs — most of them never sent a
    // request at all, having been told by [SourceHealth] not to bother — and
    // doubling the spacing once per job turns one refusal into as many as the
    // queue is long. Fifty-two deferred tracks would walk a healthy 150 ms to
    // the 45-second ceiling in a single pass, over one refusal.
    if (!_health.isAvailable(provider)) return;

    _governor.noteRefusal(provider, failure);
    _persistSpacing();
  }

  // -------------------------------------------------------------- recovery

  /// How often failed-but-retryable jobs are given another go.
  ///
  /// A queue left running overnight used to end with hundreds of rows marked
  /// failed for a timeout that lasted a few seconds, and the only way to move
  /// them was to be awake and press "Retry failed". Three attempts is the
  /// right budget for a job that is being watched; it is far too small a
  /// budget for one that has twelve hours to get itself done.
  final Duration _recoverySweep;
  Timer? _sweepTimer;

  /// How many times the sweep may pick one job back up.
  ///
  /// Unbounded, a track that fails the same way every time is asked for three
  /// more times every five minutes for as long as the app is open — which over
  /// a night is a few hundred pointless requests per track, aimed at the
  /// provider whose refusals started the trouble. Five rounds is a couple of
  /// hours of second chances, which covers every outage worth waiting out.
  static const int _maxSweeps = 5;

  final Map<String, int> _sweeps = {};

  void _startRecoverySweep() {
    _sweepTimer = Timer.periodic(_recoverySweep, (_) => _recoverFailed());
  }

  /// Requeues failures that were nobody's fault, quietly.
  ///
  /// Only the transient ones: a track no source has heard of is not going to
  /// be found by asking a fourth time, and requeuing those forever is how a
  /// queue never reaches the end.
  void _recoverFailed() {
    if (_paused || _disposed) return;

    final stale = [
      for (final job in _dao.all())
        if (job.state == DownloadState.failed &&
            (job.failure?.isRetryable ?? false) &&
            (_sweeps[job.id] ?? 0) < _maxSweeps)
          job.id,
    ];
    if (stale.isEmpty) return;

    // The knowledge that a recording is dead is also worth re-examining: a good
    // deal of it was collected during whatever outage caused these failures.
    _failedSources.clear();

    log.info(_tag, 'recovery sweep: retrying ${stale.length} failed track(s)');
    for (final id in stale) {
      final job = _dao.byId(id);
      if (job == null) continue;
      _sweeps.update(id, (value) => value + 1, ifAbsent: () => 1);
      _dao.update(
        job.copyWith(
          state: DownloadState.queued,
          attempts: 0,
          failure: null,
          bytesDone: 0,
        ),
      );
    }
    notifyListeners();
    unawaited(pump());
  }

  // ----------------------------------------------------------------- runner

  /// Starts as many jobs as the concurrency limit allows.
  ///
  /// Re-entrant safe: a second call while pumping is a no-op, and the pump
  /// loops until there is nothing left to start.
  Future<void> pump() async {
    if (_pumping || _paused) return;
    if (_inCooldown) return;
    _pumping = true;
    try {
      while (!_paused && !_inCooldown) {
        final free = _concurrencyLimit - _running.length;
        if (free <= 0) break;

        // Deferrals that have come due are no longer skipped, so they must not
        // go on inflating the read below. Left to be dropped as they were met,
        // a queue that had failed its way through a few hundred tracks asked
        // for hundreds of rows on every pump.
        _pruneDeferrals();

        // How many transfers one provider may have running at once.
        final pendingProviders = _dao.pendingProviders();
        final perProvider = _providerLimit(pendingProviders);

        // The head of the queue, in the order the user's priorities put it.
        var started = _startEach(_readPending(free), perProvider);

        // Nothing at the head could start, and there are still slots. That is
        // usually the provider cap doing its job — a run of five hundred
        // SoundCloud rows in front of the first YouTube one — so the read is
        // repeated without the providers that are full. Deliberately a second
        // read rather than a filter on the first: what has to be reached is the
        // work *behind* the part of the queue that cannot start, and a filter
        // only ever thins out what was already read.
        //
        // It is also deliberately second, not first. Priority order is what
        // starts a track the user just clicked ahead of an import, and skipping
        // that track's provider on the way in would be exactly the wrong answer
        // to somebody waiting on it.
        if (started < free) {
          final saturated = {
            for (final provider in pendingProviders)
              if (_runningFor(provider) >= perProvider) provider,
          };
          if (saturated.isNotEmpty) {
            started += _startEach(
              _readPending(free - started, saturated: saturated),
              perProvider,
            );
          }
        }

        // Nothing startable: the free slots are all reserved for a lane that
        // has no work. Without this the loop spins on the same rows forever.
        if (started == 0) break;

        // Give the started jobs a chance to register before recounting.
        await Future<void>.delayed(Duration.zero);
      }
    } finally {
      _pumping = false;
    }
  }

  /// Up to [want] startable rows, skipping the ones waiting out a deferral.
  ///
  /// Asks for extra: the rows at the front may be sitting out a retry backoff,
  /// and skipping those must not hide the ones behind them.
  List<PendingDownload> _readPending(
    int want, {
    Set<String> saturated = const {},
  }) {
    if (want <= 0) return const [];
    return [
      for (final pending in _dao.nextPending(
        want + _deferred.length,
        skipProviders: saturated,
      ))
        if (!_isDeferred(pending.job)) pending,
    ].take(want).toList();
  }

  /// Starts whichever of [pending] there is room for. Returns how many.
  int _startEach(List<PendingDownload> pending, int perProvider) {
    var started = 0;
    for (final entry in pending) {
      final job = entry.job;
      final lane = DownloadLane.forPriority(job.priority);

      // The held-back slot. A bulk transfer now runs at something like
      // playback speed, so it occupies its slot for a minute rather than for a
      // second, and without this a track the user clicked mid-import would
      // queue behind all of them.
      if (lane == DownloadLane.bulk && _bulkRunning >= _bulkConcurrencyLimit) {
        continue;
      }

      // The provider cap binds the bulk lane only. Somebody is watching an
      // interactive job, and making them wait because an import happens to be
      // busy with the same source is the cost this whole arrangement exists to
      // avoid. Re-checked per job rather than taken from the read: two rows for
      // one provider in the same batch would otherwise both pass a test only
      // one of them can.
      final provider = entry.provider;
      if (lane == DownloadLane.bulk &&
          provider != null &&
          _runningFor(provider) >= perProvider) {
        continue;
      }

      // Marked taken before anything is awaited, so the next pass does not pick
      // up the same job.
      _lanes[job.id] = lane;
      if (provider != null) _jobProviders[job.id] = provider;
      _dao.update(job.copyWith(state: DownloadState.resolving));
      unawaited(_run(job));
      started++;
    }
    return started;
  }

  Future<void> _run(DownloadJob job) async {
    final token = CancellationToken();
    _running[job.id] = token;
    notifyListeners();

    try {
      await _execute(job, token);
    } on XPlayFailure catch (failure) {
      _fail(job, failure);
    } catch (error, stackTrace) {
      _fail(
        job,
        UnexpectedFailure(
          context: 'download this track',
          cause: error,
          stackTrace: stackTrace,
        ),
      );
    } finally {
      _running.remove(job.id);
      _progress.remove(job.id);
      _jobSourceKeys.remove(job.id);
      _jobProviders.remove(job.id);
      _jobCurrentProvider.remove(job.id);
      _lanes.remove(job.id);
      notifyListeners();
      // Keep the queue moving.
      unawaited(pump());
    }
  }

  /// Runs one job to completion.
  ///
  /// Two passes at most: the first may find a sibling already fetching this
  /// recording and wait for it, and the second then attaches to the file that
  /// sibling produced. Bounding it matters — an unbounded "put it back and try
  /// again" is what let the runner spin.
  Future<void> _execute(DownloadJob job, CancellationToken token) async {
    for (var pass = 0; pass < 2; pass++) {
      final track = _library.track(job.trackId);
      if (track == null) {
        // The track was deleted while queued; drop the job silently.
        _dao.remove(job.id);
        return;
      }

      final source = _servable(track.source);
      if (source == null || source.isLocal) {
        throw SourceFailure.noAudioStream(title: track.title);
      }

      // ---- share an existing file -----------------------------------------
      // Tracks cut from one long recording all point at the same download.
      final sibling = _library.downloadedSharingSource(source);
      if (sibling != null && sibling.id != track.id && sibling.audio != null) {
        _attachToSharedFile(job, track, sibling.audio!);
        return;
      }

      final sourceKey = '${source.provider}:${source.baseId}';
      _jobSourceKeys[job.id] = sourceKey;

      // A sibling already proved this recording cannot be fetched.
      final knownFailure = _failedSources[sourceKey];
      if (knownFailure != null) {
        _fail(job, knownFailure);
        return;
      }

      final inFlight = _activeSources[sourceKey];
      if (inFlight != null) {
        if (pass > 0) {
          // Another waiter won the race to own this recording. Go back in the
          // queue, but only after a pause: an immediate re-queue is handed
          // straight back to this method and locks up the app.
          _requeue(job, _requeueDelay);
          return;
        }
        // A sibling chapter is fetching this recording right now. Wait for it
        // to finish rather than pulling the same two hours of audio a second
        // time. The job keeps its slot while it waits, so the runner is not
        // asked to start it again.
        log.debug(_tag, '${track.title}: waiting on $sourceKey');
        await inFlight.future;
        token.throwIfCancelled();
        continue;
      }

      final owner = Completer<void>();
      _activeSources[sourceKey] = owner;
      try {
        await _downloadAndCommit(job, track, source, token);
      } on XPlayFailure catch (failure) {
        // Record the verdict *before* releasing the waiters. `_fail` also does
        // this, but it runs one turn of the event loop later — by which time
        // every sibling has already woken up, found no owner and no known
        // failure, and started its own attempt at the same dead recording.
        _noteSourceFailure(job, sourceKey, failure);
        rethrow;
      } finally {
        _activeSources.remove(sourceKey);
        // Releases every sibling waiting on this recording, whether the
        // transfer succeeded or not.
        owner.complete();
      }
      return;
    }
  }

  /// [source], re-addressed if the implementation that recorded it is gone.
  ///
  /// A yt-dlp ref holds an ordinary YouTube video id. With yt-dlp uninstalled
  /// nothing answers to that key, and the track would be searched for from
  /// scratch although its exact video is already known.
  SourceRef? _servable(SourceRef? source) {
    if (source == null ||
        source.provider != YtDlpSite.youtube.key ||
        _sources.audioSourceFor(source.provider) != null ||
        _sources.audioSourceFor('youtube') == null) {
      return source;
    }
    return SourceRef(provider: 'youtube', id: source.id, url: source.url);
  }

  /// Remembers that [sourceKey] cannot be fetched, so its siblings fail fast.
  ///
  /// Only for failures that are not going to be retried: a timeout on the
  /// first of thirty chapters says nothing about the other twenty-nine.
  void _noteSourceFailure(
    DownloadJob job,
    String sourceKey,
    XPlayFailure failure,
  ) {
    if (failure is CancelledFailure) return;
    final attempts = job.attempts + 1;
    if (failure.isRetryable && attempts < DownloadJob.maxAttempts) return;
    _rememberFailedSource(sourceKey, failure);
  }

  /// How many dead recordings to remember.
  ///
  /// The point of the map is siblings cut from one video, which come in
  /// dozens. An imported export is the other extreme: every entry is its own
  /// recording, so every failure adds a key nothing will ever look up. Bounded
  /// so a long unlucky import cannot grow it without end; the oldest entries
  /// go first, and they are the least likely to still have siblings queued.
  static const int _failedSourceMemory = 512;

  void _rememberFailedSource(String sourceKey, XPlayFailure failure) {
    _failedSources[sourceKey] = failure;
    while (_failedSources.length > _failedSourceMemory) {
      _failedSources.remove(_failedSources.keys.first);
    }
  }

  /// Puts [job] back in the queue, startable only once [delay] has passed.
  void _requeue(DownloadJob job, Duration delay) {
    _dao.update(job.copyWith(state: DownloadState.queued));
    _defer(job.id, delay);
    notifyListeners();
  }

  /// Holds [jobId] out of the runner's reach for [delay], then pumps again.
  void _defer(String jobId, Duration delay) {
    _deferred[jobId] = DateTime.now().add(delay);
    Timer(delay, () => unawaited(pump()));
  }

  /// Forgets deferrals whose time has come.
  void _pruneDeferrals() {
    if (_deferred.isEmpty) return;
    final now = DateTime.now();
    _deferred.removeWhere((_, until) => !now.isBefore(until));
  }

  /// Whether [job] is still waiting out a deferral. Expired entries are
  /// dropped as they are found, so the map does not grow.
  bool _isDeferred(DownloadJob job) {
    final until = _deferred[job.id];
    if (until == null) return false;
    if (DateTime.now().isBefore(until)) return true;
    _deferred.remove(job.id);
    return false;
  }

  /// Points [track] at a file a sibling already downloaded.
  void _attachToSharedFile(DownloadJob job, Track track, LocalAudio shared) {
    final clip = _clipFor(track);
    _library.save(
      track.copyWith(
        audio: LocalAudio(
          relativePath: shared.relativePath,
          codec: shared.codec,
          bitrateKbps: shared.bitrateKbps,
          sizeBytes: shared.sizeBytes,
          quality: shared.quality,
          sampleRate: shared.sampleRate,
          channels: shared.channels,
          downloadedAt: DateTime.now().toUtc(),
          clipStart: clip?.$1,
          clipEnd: clip?.$2,
        ),
      ),
    );
    _dao.update(
      job.copyWith(
        state: DownloadState.completed,
        bytesDone: shared.sizeBytes,
        bytesTotal: shared.sizeBytes,
        failure: null,
      ),
    );
    log.info(_tag, '${track.title}: attached to existing ${shared.relativePath}');
    _completions++;
    onAudioReplaced?.call(track.id);
    notifyListeners();
    unawaited(enrich(_library.track(track.id) ?? track));
  }

  /// Start and end offsets for a track cut out of a longer recording.
  ///
  /// The start is encoded in the source id; the end follows from the track's
  /// own duration, which the chapter parser already worked out.
  static (Duration, Duration)? _clipFor(Track track) {
    final source = track.source;
    if (source == null || !source.isClip) return null;
    final seconds = int.tryParse(source.id.split('#').last);
    if (seconds == null) return null;
    final start = Duration(seconds: seconds);
    return (start, start + track.duration);
  }

  /// Whether [failure] means "this source cannot give you this track" rather
  /// than "something went wrong just now".
  ///
  /// A timeout or a rate limit says nothing about whether the source has the
  /// song, and re-matching on one would quietly move a track off the provider
  /// it belongs on the first time the network hiccuped.
  static bool _worthAnotherSource(XPlayFailure failure) => const {
        'source.no_audio_stream',
        'source.region_blocked',
        'source.age_restricted',
        'source.unavailable',
        'source.sign_in_required',
      }.contains(failure.code);

  /// Finds the same song on a source that is not in [rejected].
  ///
  /// Returns null when there is nowhere else to look or nothing good enough
  /// there, in which case the caller reports the original failure — which is
  /// the more informative one.
  ///
  /// [durationIsBorrowed] says the length on [track] was copied off the
  /// candidate that is now being rejected, rather than stated by the metadata
  /// source. Length is the matcher's strongest signal, so handing it a guess
  /// and letting it treat that as fact is how one bad match becomes the
  /// evidence for the next one.
  Future<(Track, SourceRef)?> _rematchAway(
    Track track,
    SourceRef from,
    Set<String> rejected,
    CancellationToken token, {
    bool durationIsBorrowed = false,
    SearchPacer? pace,
  }) async {
    final others = _sourcesWorthAsking(track.id, excluding: rejected);
    if (others.isEmpty) return null;

    token.throwIfCancelled();
    final SourceTrack match;
    try {
      match = await TrackMatcher.across(
        others,
        health: _health,
        pace: pace,
      ).findAudioFor(
        // A borrowed length is put back to "unknown" for the search. The
        // matcher then judges the candidate the way it judges any track whose
        // length nobody stated, which is exactly what the situation is.
        durationIsBorrowed ? track.copyWith(duration: Duration.zero) : track,
        approximateDuration: from.needsMatching,
        // A whole provider is being struck off here, so this rarely changes
        // the answer — but it costs nothing and the one case it covers is real:
        // the same upload mirrored on the source being moved to.
        exclude: rejectedMatchesFor(track.id),
      );
    } on RateLimitFailure catch (failure) {
      // Nobody has said no: the source likeliest to have it is resting. The
      // caller would otherwise report the refusal it already holds, which is
      // final, and bury the track over a thirty-second wait. Bounded for the
      // secondary sources as in the matcher, so a dead one cannot hold the
      // track for ever.
      final resting = _sources.providerKeyFor(failure.service);
      if (resting == _sources.audio.key || !_health.isDown(resting)) rethrow;
      log.info(_tag, '${track.title}: $resting is down, giving up');
      return null;
    } on XPlayFailure catch (failure) {
      // A timeout is not a verdict either, and its retries are counted.
      if (failure.isRetryable) rethrow;
      log.info(_tag, '${track.title}: no luck elsewhere either (${failure.code})');
      return null;
    }

    final moved = track.copyWith(
      source: match.ref,
      artworkUrl: track.artworkUrl ?? match.artworkUrl,
      // The length stored against a rejected candidate belongs to that
      // candidate, so the new one's replaces it. A length the metadata source
      // stated is the better number and is kept.
      duration: track.duration > Duration.zero && !durationIsBorrowed
          ? track.duration
          : match.duration,
    );
    _library.save(moved);
    log.info(_tag, '${track.title}: moved to ${match.ref}');
    return (moved, match.ref);
  }

  /// The sources still worth asking about [trackId], in preference order.
  ///
  /// Two filters, and they mean different things. [excluding] is this attempt's
  /// own list — the providers that have just refused to serve the bytes, held
  /// only for as long as the job runs. The other comes off disk: a source that
  /// has already searched its catalogue for this song and found nothing is not
  /// asked to search it again, however many times the track is retried.
  ///
  /// That second filter is the whole point of the memo. Without it, "retry all
  /// failed" over a few hundred tracks re-runs every search that has ever been
  /// run, against providers that started refusing because of the volume — and
  /// the answers have not changed since the first time.
  ///
  /// Never returns empty while any source exists: everything being written off
  /// means the track has genuinely been asked everywhere, and the matcher's own
  /// verdict on that reads better than a silent nothing from here.
  List<TrackSource> _sourcesWorthAsking(
    String trackId, {
    Set<String> excluding = const {},
  }) {
    final all = _sources.searchSources;
    final writtenOff = _attempts?.providersToSkip(trackId) ?? const <String>{};

    final asking = [
      for (final source in all)
        if (!excluding.contains(source.key) &&
            !writtenOff.contains(source.key))
          source,
    ];
    if (asking.isNotEmpty) return asking;

    // Everything is written off. Fall back to whatever this attempt has not
    // itself rejected, so the caller still gets a real refusal rather than a
    // list of nothing it cannot explain.
    return [
      for (final source in all)
        if (!excluding.contains(source.key)) source,
    ];
  }

  /// Writes down what a source said about a track, so nothing asks it twice.
  ///
  /// Only for an answer that ended the job's road. A timeout on the first of
  /// three attempts says nothing worth keeping, and recording it would write
  /// off a source over one bad socket.
  void _recordAttempt(
    DownloadJob job,
    XPlayFailure failure, {
    String? provider,
  }) {
    final attempts = _attempts;
    if (attempts == null || failure is CancelledFailure) return;

    final now = DateTime.now().toUtc();

    // The matcher's own verdict is about every source it asked, not about one
    // of them. It is safe to read it that way precisely because the matcher
    // refuses to give it otherwise: a source that was resting, or that refused
    // every query, makes it throw a rate limit instead. So [NotFoundFailure]
    // means every registered source was heard from and none had the song.
    if (failure is NotFoundFailure) {
      attempts.recordAll([
        for (final source in _sources.audioSources)
          SourceAttempt.from(
            trackId: job.trackId,
            provider: source.key,
            label: source.displayName,
            failure: failure,
            at: now,
          ),
      ]);
      return;
    }

    // Anything else happened at one provider. Which one is not always the one
    // the job started against: a track can be moved to a second source
    // mid-transfer and fail there, and attributing that to the first would
    // write off a catalogue that never got the chance to refuse.
    final key = provider ??
        _jobCurrentProvider[job.id] ??
        _jobSourceKeys[job.id]?.split(':').first;
    final source = key == null ? null : _sources.audioSourceFor(key);
    if (source == null) return;

    attempts.record(
      SourceAttempt.from(
        trackId: job.trackId,
        provider: source.key,
        label: source.displayName,
        failure: failure,
        at: now,
      ),
    );
  }

  /// What every source has said about [trackId] so far.
  ///
  /// Read by the downloads screen, which is the reason any of it is written
  /// down in a form a person can read.
  List<SourceAttempt> attemptsFor(String trackId) =>
      _attempts?.forTrack(trackId) ?? const [];

  /// The same for a screenful of jobs, in one query.
  Map<String, List<SourceAttempt>> attemptsForTracks(Iterable<String> ids) =>
      _attempts?.forTracks(ids) ?? const {};

  Future<void> _downloadAndCommit(
    DownloadJob job,
    Track initialTrack,
    SourceRef initialSource,
    CancellationToken token,
  ) async {
    var track = initialTrack;
    var source = initialSource;

    // Whether the length now on [track] is one a candidate supplied rather
    // than one the metadata source stated. See [_rematchAway].
    var durationIsBorrowed = false;

    // ---- match -----------------------------------------------------------
    // Spotify and similar provide a track list but never audio. Those entries
    // are matched to a downloadable source here, at download time rather than
    // at import time, so pasting a 200-track playlist stays instant.
    if (_sources.audioSourceFor(source.provider) == null) {
      token.throwIfCancelled();
      final match = await TrackMatcher.across(
        _sourcesWorthAsking(track.id),
        health: _health,
        pace: _searchPacer(job),
      ).findAudioFor(
        track,
        // A track read out of a compilation's description knows its length
        // only as the gap between two hand-typed timecodes.
        approximateDuration: source.needsMatching,
        exclude: rejectedMatchesFor(track.id),
      );
      source = match.ref;
      track = track.copyWith(
        source: match.ref,
        artworkUrl: track.artworkUrl ?? match.artworkUrl,
        // A Spotify export carries no length, so until now the whole of an
        // imported library sat at 0:00 — in the rows, in the playlist totals
        // and in the download estimate. The matched recording is where that
        // number finally comes from. Only ever filled in, never overwritten:
        // a length that was already known is the better one, and it is what
        // the matcher just checked the candidate against.
        duration: track.duration > Duration.zero
            ? track.duration
            : match.duration,
      );
      durationIsBorrowed = initialTrack.duration <= Duration.zero;
      _library.save(track);
    }

    // ---- resolve and transfer ---------------------------------------------
    // Being matched to a source is not a promise that the source can deliver.
    // SoundCloud lists everything a label distributes and then hands over an
    // encrypted stream or an empty object instead of a URL, and that is
    // precisely the catalogue YouTube has reliably. Eleven tracks died there on
    // a real queue — Nightcall, sans., DICE AND ROLL — every one of them a song
    // the other source would have served without complaint. So a refusal that
    // means "not from me" sends the track back to the matcher with this
    // provider struck off, rather than ending it.
    //
    // The loop covers the transfer as well as the resolve, because that is
    // where SoundCloud actually says no: the transcoding is listed, and the
    // media endpoint answers `{}` when the bytes are asked for.
    final partialPath = _library.storage.partialPathFor(job.id);
    final rejected = <String>{};
    late final StreamCandidate stream;
    late DownloadJob current;

    while (true) {
      token.throwIfCancelled();
      // Through the provider the ref names, not through the preferred one: a
      // track matched to SoundCloud because YouTube was refusing has to be
      // resolved and fetched by SoundCloud, and asking YouTube for a
      // SoundCloud id gets an unhelpful nothing.
      final provider = _sources.audioSourceFor(source.provider) ??
          (throw SourceFailure.noAudioStream(title: track.title));
      _jobCurrentProvider[job.id] = source.provider;

      final browser = _browserFor(source);
      if (browser != null &&
          (_browserFirstUntil?.isAfter(DateTime.now()) ?? false)) {
        log.info(_tag, '${track.title}: fetching through the browser');
        stream = await _fetchThroughBrowser(
          browser, job, track, source, partialPath, token);
        current = _dao.byId(job.id) ?? job;
        break;
      }

      try {
        // The pace is taken here rather than around the whole job: this is the
        // first request that actually reaches the provider, and waiting before
        // the database and file-system work above would spend the delay on
        // nothing.
        await _awaitTurn(
          source.provider,
          _lanes[job.id] ?? DownloadLane.forPriority(job.priority),
        );
        token.throwIfCancelled();

        final candidates = await provider.resolveStreams(source);
        final chosen = StreamCandidate.pickBest(candidates, job.quality);
        if (chosen == null) {
          throw SourceFailure.noAudioStream(title: track.title);
        }

        log.info(_tag, '${track.title}: chose $chosen');

        // Every later write starts from this snapshot rather than from `job`,
        // which still says "zero bytes of zero": rewriting the whole row from
        // the stale copy blanks the progress the transfer just reported.
        current = job.copyWith(
          state: DownloadState.downloading,
          bytesTotal: chosen.sizeBytes,
        );
        _dao.update(current);
        notifyListeners();

        await _downloader.save(
          // The source streams its own bytes: it knows how to chunk a
          // throttled stream and how to recover when the resolved URL has
          // expired, which a plain GET of chosen.url does not.
          //
          // Held to something like playback speed on the way past for a bulk
          // job. Reading a three-minute song in half a second is not a shape
          // playback ever produces, and it is visible without anyone needing
          // to know who is asking.
          bytes: _paced(
            provider.download(source, chosen),
            chosen,
            _lanes[job.id] ?? DownloadLane.forPriority(job.priority),
          ),
          partialPath: partialPath,
          // Only when the provider really counted the bytes. The transfer
          // treats a shortfall against this as a truncated download and throws
          // it away — right for YouTube, which reports an exact length, and
          // ruinous for a SoundCloud stream whose "size" is the bitrate times
          // the duration and is routinely a few percent out either way.
          expectedBytes: chosen.isSizeExact ? chosen.sizeBytes : 0,
          cancellation: token,
          onProgress: (progress) {
            _progress[job.id] = progress;
            // Never with the transfer's own total when it has none. It reports
            // whatever it was told to verify against, which is deliberately
            // zero for a source that only estimates its sizes — and writing
            // that zero over the estimate already in the row, while the byte
            // count climbs, is what had the downloads header counting down to
            // a negative number of bytes remaining.
            _dao.updateProgress(
              job.id,
              progress.bytesDone,
              progress.bytesTotal > 0
                  ? progress.bytesTotal
                  // An estimate can also be short of what actually arrives,
                  // and a row holding fewer total bytes than done bytes is the
                  // same arithmetic going wrong one step further along.
                  : math.max(chosen.sizeBytes, progress.bytesDone),
            );
            _notifyProgress();
          },
        );

        stream = chosen;
        break;
      } on XPlayFailure catch (refusal) {
        var failure = refusal;
        // YouTube would not serve it here; the user's browser usually will.
        final browser = failure is CancelledFailure ? null : _browserFor(source);
        if (browser != null) {
          log.info(
            _tag,
            '${track.title}: YouTube refused (${failure.code}), '
            'asking the browser',
          );
          try {
            stream = await _fetchThroughBrowser(
              browser, job, track, source, partialPath, token);
            current = _dao.byId(job.id) ?? job;
            _browserFirstUntil = DateTime.now().add(_browserFirstFor);
            break;
          } on CancelledFailure {
            rethrow;
          } on XPlayFailure catch (browserFailure) {
            // The browser's reason is the one worth showing: it is the last
            // thing tried, and the one the user can do something about.
            failure = browserFailure;
          }
        }
        if (!_worthAnotherSource(failure)) throw failure;

        rejected.add(source.provider);
        // Written down before moving on, not only when the whole job dies.
        // This *is* the terminal answer as far as this provider is concerned —
        // it has the track listed and will not hand it over — and it is the
        // single most useful thing to remember: it is what stops the matcher
        // sending the track straight back to the same refusal on the next run.
        _recordAttempt(job, failure, provider: source.provider);
        log.info(
          _tag,
          '${track.title}: ${source.provider} will not serve it '
          '(${failure.code}), looking elsewhere',
        );

        final moved = await _rematchAway(
          track,
          source,
          rejected,
          token,
          durationIsBorrowed: durationIsBorrowed,
          pace: _searchPacer(job),
        );
        if (moved == null) throw failure;
        (track, source) = moved;
        // The replacement's length is a guess in exactly the same way, so a
        // second rejection must not treat it as fact either.
        durationIsBorrowed = initialTrack.duration <= Duration.zero;
      }
    }

    token.throwIfCancelled();

    // ---- commit ----------------------------------------------------------
    current = current.copyWith(
      state: DownloadState.finishing,
      bytesDone: stream.sizeBytes,
    );
    _dao.update(current);
    notifyListeners();

    final extension = _extensionFor(stream);
    final relativePath = _library.storage.audioPathFor(track, extension);
    await _library.storage.commitPartial(partialPath, relativePath);

    // Re-read rather than starting from the snapshot this job began with: an
    // enrichment lookup started at import time may have landed a cover in the
    // meantime, and the stale copy would take it straight back off again.
    track = _library.track(track.id) ?? track;

    final clip = _clipFor(track);
    final updated = track.copyWith(
      audio: LocalAudio(
        relativePath: relativePath,
        codec: stream.codec,
        bitrateKbps: stream.bitrateKbps,
        sizeBytes: stream.sizeBytes,
        quality: job.quality,
        sampleRate: stream.sampleRate,
        channels: stream.channels,
        downloadedAt: DateTime.now().toUtc(),
        clipStart: clip?.$1,
        clipEnd: clip?.$2,
      ),
    );
    _library.save(updated);

    _dao.update(
      current.copyWith(
        state: DownloadState.completed,
        bytesDone: stream.sizeBytes,
        bytesTotal: stream.sizeBytes,
        // An earlier attempt's error is history once a later one succeeds.
        // Kept, it drew a finished row with a red message and "Try again"
        // under it, indistinguishable at a glance from a real failure.
        failure: null,
      ),
    );
    log.info(_tag, 'completed ${track.artist} - ${track.title}');
    _completions++;
    _noteSuccess(source.provider);
    onAudioReplaced?.call(track.id);
    notifyListeners();

    // ---- enrich ----------------------------------------------------------
    // Deliberately after the job is marked complete: the track is playable
    // now, and lyrics or artwork failing must not mark the download failed.
    unawaited(enrich(updated));
  }

  /// The browser to fall back on for [source], if there is one to ask.
  BrowserFetcher? _browserFor(SourceRef source) {
    final browser = browserFetcher;
    if (browser == null || source.provider != 'youtube') return null;
    return browser.available ? browser : null;
  }

  /// Has the user's browser fetch [source] into [partialPath].
  Future<StreamCandidate> _fetchThroughBrowser(
    BrowserFetcher browser,
    DownloadJob job,
    Track track,
    SourceRef source,
    String partialPath,
    CancellationToken token,
  ) async {
    _jobCurrentProvider[job.id] = 'browser';
    _dao.update(job.copyWith(state: DownloadState.downloading, bytesDone: 0));
    notifyListeners();

    final started = DateTime.now();
    final stream = await browser.fetch(
      videoId: source.baseId,
      title: track.title,
      partialPath: partialPath,
      token: token,
      onProgress: (done, total) {
        final seconds = DateTime.now().difference(started).inMilliseconds / 1000;
        _progress[job.id] = DownloadProgress(
          bytesDone: done,
          bytesTotal: total,
          bytesPerSecond: seconds > 0 ? (done / seconds).round() : 0,
        );
        _dao.updateProgress(job.id, done, math.max(total, done));
        _notifyProgress();
      },
    );
    log.info(_tag, '${track.title}: the browser delivered $stream');
    return stream;
  }

  /// Counts tracks that have gained artwork, a genre or lyrics.
  ///
  /// Separate from [completions] because it means something different to the
  /// views: a completion means a track became playable, an enrichment means
  /// what is already on screen is now drawn differently. Without this the
  /// library kept showing the placeholder note until something unrelated
  /// happened to force a re-query.
  int get enrichments => _enrichments;
  int _enrichments = 0;

  /// Fills in cover art, genre and lyrics for a track.
  ///
  /// Safe to call repeatedly; each part is skipped when already present.
  ///
  /// [force] runs both lookups whether or not the automatic ones are switched
  /// on. Someone who reaches for "find artwork and lyrics" has asked for this
  /// one track by hand, and refusing on the grounds that the *automatic*
  /// lookups are off answers a question they did not ask.
  ///
  /// [artworkOnly] skips the lyrics half. "Find missing artwork" over a
  /// playlist is a request about covers, and running a lyrics search for every
  /// track that has never had one turns a targeted pass into the whole-library
  /// one it exists to avoid.
  Future<void> enrich(
    Track track, {
    bool force = false,
    bool artworkOnly = false,
  }) async {
    final settings = _settings.value;
    var current = track;
    var changed = false;

    if ((settings.autoFetchArtwork || force) &&
        (current.artworkPath == null || current.genres.isEmpty)) {
      // Kept before the lookup overwrites it. The catalogue's cover is the
      // better picture and rightly wins the field, but if its *image* cannot be
      // fetched, the thumbnail the download already came with is a real cover
      // and the only one left — and it used to be thrown away unused.
      final sourceArtworkUrl = current.artworkUrl;

      try {
        final metadata = await _sources.metadata.lookup(
          title: current.title,
          artist: current.artist,
          duration: current.duration,
        );
        if (metadata != null && !metadata.isEmpty) {
          current = current.copyWith(
            album: current.album ?? metadata.album,
            year: current.year ?? metadata.year,
            genres: current.genres.isEmpty ? metadata.genres : current.genres,
            // The catalogue's cover wins over the source's thumbnail: it is
            // square album art rather than a video still with a face on it.
            artworkUrl: metadata.artworkUrl ?? current.artworkUrl,
          );
          changed = true;
        }
      } on Object catch (error) {
        log.debug(_tag, 'metadata enrichment skipped: $error');
      }

      // Deliberately outside the block above. The artwork used to be cached
      // only when the catalogue answered, so a track it had never heard of —
      // anything self-released, any mix, every track cut out of a compilation
      // — kept a perfectly good thumbnail URL and never showed a cover at all.
      // Whatever URL we ended up with is worth saving.
      if (current.artworkPath == null) {
        final path = await _saveFirstArtwork(
          current,
          [current.artworkUrl, sourceArtworkUrl],
        );
        if (path != null) {
          current = current.copyWith(artworkPath: path);
          changed = true;
        }
      }

      // Last resort: the cover of the playlist this track belongs to.
      //
      // Deliberately last, and only when everything specific has been tried.
      // A track cut out of a compilation is not on any release, so no
      // catalogue has a picture of it and it carries no thumbnail of its own —
      // that is precisely the case where the video's thumbnail is not a
      // substitute for the real cover but *is* the cover, and every one of
      // those tracks was showing a grey placeholder note instead. Anything the
      // track can find for itself still wins, so a song that does have a
      // release is unaffected by this.
      if (current.artworkPath == null) {
        final path = await _savePlaylistArtwork(current);
        if (path != null) {
          current = current.copyWith(artworkPath: path);
          changed = true;
        }
      }

      if (changed) _saveEnrichment(current);
    }

    if (artworkOnly) {
      if (changed) {
        _enrichments++;
        notifyListeners();
      }
      return;
    }

    if ((settings.autoFetchLyrics || force) &&
        !_library.lyricsChecked(current.id)) {
      try {
        final lyrics = await _sources.lyrics.find(
          trackId: current.id,
          title: current.title,
          artist: current.artist,
          album: current.album,
          duration: current.duration,
        );
        if (lyrics == null) {
          _library.markLyricsNotFound(current.id);
        } else {
          _library.saveLyrics(lyrics);
          log.debug(_tag, 'lyrics found for ${current.title}');
        }
        changed = true;
      } on Object catch (error) {
        log.debug(_tag, 'lyrics lookup skipped: $error');
      }
    }

    // Only when something actually moved. Enrichment is run over whole
    // imports, and a track that was already complete used to announce itself
    // anyway — a thousand notifications for a thousand no-ops, each of which
    // re-read the queue and re-queried every library view on screen.
    if (changed) {
      _enrichments++;
      notifyListeners();
    }
  }

  /// Writes back only the fields enrichment owns.
  ///
  /// A lookup can take seconds, and since imports start one straight away it
  /// now routinely overlaps the download of the same track. Saving the copy the
  /// lookup began with would put back a row that says "not downloaded" over the
  /// one the transfer just finished writing — the exact stale-copy bug that
  /// used to have tracks re-queued after they had already arrived. So the
  /// current row is re-read and only the metadata is laid on top of it.
  void _saveEnrichment(Track enriched) {
    final latest = _library.track(enriched.id);
    if (latest == null) return;
    _library.save(
      latest.copyWith(
        album: latest.album ?? enriched.album,
        year: latest.year ?? enriched.year,
        genres: latest.genres.isEmpty ? enriched.genres : latest.genres,
        artworkUrl: enriched.artworkUrl ?? latest.artworkUrl,
        artworkPath: enriched.artworkPath ?? latest.artworkPath,
      ),
    );
  }

  /// Re-runs enrichment for tracks that are still missing artwork or lyrics.
  ///
  /// The automatic pass happens once, when a track finishes downloading. This
  /// is the manual second chance for everything imported while a provider was
  /// down, or before the lookups knew how to ask.
  Future<int> enrichMissing(
    Iterable<Track> tracks, {
    bool force = false,
  }) async {
    var touched = 0;
    for (final track in tracks) {
      if (track.artworkPath != null && _library.lyricsChecked(track.id)) {
        continue;
      }
      await enrich(_library.track(track.id) ?? track, force: force);
      touched++;
    }
    return touched;
  }

  /// Fills in cover art for the tracks in [tracks] that have none.
  ///
  /// The narrow pass, and the one worth reaching for over a whole playlist:
  /// tracks that already have a cover are not touched, no lyrics are searched,
  /// and — the part that makes it quick — a track whose cover URL is already
  /// known only has its *image* fetched again. That is by far the most common
  /// way a cover goes missing: the catalogue answered, the URL was stored, and
  /// the image download failed on its own. Re-asking Deezer for something it
  /// has already told us is two requests spent to learn nothing.
  ///
  /// [onProgress] is called with how many have been tried out of how many, so a
  /// long pass can say something other than nothing.
  ///
  /// Returns the number that gained a cover.
  Future<int> findMissingArtwork(
    Iterable<Track> tracks, {
    void Function(int done, int total)? onProgress,
  }) async {
    final pending = [
      for (final track in tracks)
        if ((_library.track(track.id) ?? track).artworkPath == null) track.id,
    ];

    var found = 0;
    var done = 0;
    onProgress?.call(0, pending.length);

    for (final id in pending) {
      final track = _library.track(id);
      // Re-read each time: a download finishing in the background may have
      // enriched this one while the pass was working through the list.
      if (track != null && track.artworkPath == null) {
        if (await _cacheKnownArtwork(track)) {
          found++;
        } else {
          // Forced, and artwork only: the person pressed a button asking for
          // covers.
          await enrich(track, force: true, artworkOnly: true);
          if (_library.track(id)?.artworkPath != null) found++;
        }
      }
      onProgress?.call(++done, pending.length);
    }

    if (found > 0) {
      _enrichments++;
      notifyListeners();
    }
    return found;
  }

  /// Downloads the cover a track already has the address of.
  ///
  /// Returns false when there is no URL to try or the image cannot be had, in
  /// which case the caller falls back to a full catalogue lookup.
  Future<bool> _cacheKnownArtwork(Track track) async {
    final url = track.artworkUrl;
    if (url == null) return false;
    final path = await _saveArtwork(track, url);
    if (path == null) return false;
    _saveEnrichment(track.copyWith(artworkPath: path));
    return true;
  }

  /// Throws away what is stored and looks artwork and lyrics up again.
  ///
  /// [enrichMissing] deliberately leaves a track that already has a cover
  /// alone, which is what makes it cheap to run over a whole library. This is
  /// the other request — "that is the wrong picture, try again" — and it has to
  /// clear the answer before asking the question.
  Future<int> refetchArtworkAndLyrics(Iterable<Track> tracks) async {
    var touched = 0;
    for (final track in tracks) {
      await _library.clearArtworkAndLyrics(track.id);
      final refreshed = _library.track(track.id);
      if (refreshed == null) continue;
      await enrich(refreshed, force: true);
      touched++;
    }
    _enrichments++;
    notifyListeners();
    return touched;
  }

  /// Caches the cover a playlist was imported with.
  ///
  /// A playlist has a picture of its own — the YouTube or Spotify thumbnail —
  /// and it is a better preview than any mosaic built out of its tracks,
  /// because it is the image the person who made the playlist chose. Fetched
  /// once, at import, and stored beside the music like every other cover, so
  /// the sidebar draws it offline afterwards.
  Future<void> cachePlaylistArtwork(Playlist playlist) async {
    if (!_settings.value.autoFetchArtwork) return;
    final url = playlist.artworkUrl;
    if (url == null || playlist.artworkPath != null) return;

    final bytes = await _fetchImage(url);
    if (bytes == null) return;

    final relativePath = _library.storage.playlistArtworkPathFor(playlist);
    try {
      await _library.storage.writeBytes(relativePath, bytes);
    } on XPlayFailure catch (failure) {
      log.debug(_tag, 'playlist cover not written: ${failure.code}');
      return;
    }

    // Re-read: the playlist may have been renamed or added to while the image
    // was in flight, and writing the copy we started with would undo that.
    final current = _library.playlist(playlist.id);
    if (current == null) return;
    _library.savePlaylist(
      // The path is where the file happens to live on *this* device, so the
      // row is not dirty in the sense sync means, and the timestamp it would
      // otherwise carry would make every device think it had lost a race.
      current.copyWith(artworkPath: relativePath, updatedAt: current.updatedAt),
      dirty: false,
    );
    _enrichments++;
    notifyListeners();
  }

  /// Saves the first of [urls] that yields an image.
  ///
  /// Nulls and repeats are skipped, so callers can pass "the cover we would
  /// prefer, and the one we already had" without checking either first.
  Future<String?> _saveFirstArtwork(Track track, List<String?> urls) async {
    final tried = <String>{};
    for (final url in urls) {
      if (url == null || !tried.add(url)) continue;
      final path = await _saveArtwork(track, url);
      if (path != null) return path;
    }
    return null;
  }

  /// Gives [track] the cover of a playlist it is in, when it has none of its
  /// own. See [LibraryRepository.artworkPlaylistFor] for which playlist.
  ///
  /// The playlist's cached file is preferred over its URL: that image was
  /// fetched once at import and is sitting on this disk, and going back to the
  /// network for it is a request spent to be handed the same bytes — a hundred
  /// times over for a hundred-chapter mix.
  Future<String?> _savePlaylistArtwork(Track track) async {
    final playlist = _library.artworkPlaylistFor(track.id);
    if (playlist == null) return null;

    final cached = playlist.artworkPath;
    if (cached != null) {
      final bytes = await _library.storage.readBytes(cached);
      if (bytes != null) {
        try {
          final relativePath = _library.storage.artworkPathFor(track);
          await _library.storage.writeBytes(relativePath, bytes);
          log.debug(
            _tag,
            '${track.title}: took its cover from "${playlist.name}"',
          );
          return relativePath;
        } on Object catch (error) {
          log.debug(_tag, 'playlist cover not copied: $error');
        }
      }
    }

    final url = playlist.artworkUrl;
    return url == null ? null : _saveArtwork(track, url);
  }

  Future<String?> _saveArtwork(Track track, String url) async {
    final bytes = await _fetchImage(url);
    if (bytes == null) return null;
    try {
      final relativePath = _library.storage.artworkPathFor(track);
      await _library.storage.writeBytes(relativePath, bytes);
      return relativePath;
    } on Object catch (error) {
      log.debug(_tag, 'artwork not written: $error');
      return null;
    }
  }

  /// Fetches an image, or null for anything that went wrong on the way.
  ///
  /// A missing cover is never worth failing a download or an import over, so
  /// every outcome short of "here are the bytes" is the same outcome.
  ///
  /// Retried, though, which it was not. A dropped connection or a refusal under
  /// load used to cost a track its cover permanently: the catalogue's answer
  /// was saved, the image was not, and nothing ever went back for it. An import
  /// of a thousand tracks makes a thousand requests at one image CDN and the
  /// failures come in runs, so this is the difference between most of a library
  /// having covers and most of it not. Both the URL and the reason are logged
  /// at warn — at debug they were invisible in a release build, which is why
  /// the whole thing looked like the lookup failing rather than the download.
  Future<List<int>?> _fetchImage(String url) async {
    final parsed = Uri.tryParse(url);
    if (parsed == null || !parsed.hasScheme) return null;

    for (var attempt = 1; attempt <= _artworkAttempts; attempt++) {
      try {
        final response = await _artworkClient
            .get(parsed, headers: const {'User-Agent': JsonHttp.userAgent})
            .timeout(const Duration(seconds: 20));

        if (response.statusCode == 200 && response.bodyBytes.isNotEmpty) {
          return response.bodyBytes;
        }

        // 404 and 410 are answers, not accidents: that image is gone, and
        // asking twice more is time spent to be told so again.
        if (response.statusCode == 404 || response.statusCode == 410) {
          log.warn(_tag, 'artwork gone (${response.statusCode}): $url');
          return null;
        }
        log.warn(
          _tag,
          'artwork fetch got ${response.statusCode} '
          '(attempt $attempt/$_artworkAttempts): $url',
        );
      } on Object catch (error) {
        log.warn(
          _tag,
          'artwork fetch failed (attempt $attempt/$_artworkAttempts): $url',
          error,
        );
      }

      if (attempt < _artworkAttempts) {
        await Future<void>.delayed(_artworkRetryDelay * attempt);
      }
    }
    return null;
  }

  /// How many times one cover is worth asking for. See [_fetchImage].
  static const int _artworkAttempts = 3;

  /// Backoff between those attempts, multiplied by the attempt number.
  ///
  /// Long enough to let a CDN that is shedding load stop shedding it, short
  /// enough that a pass over a playlist still finishes while it is being
  /// watched.
  static const Duration _artworkRetryDelay = Duration(milliseconds: 800);

  /// The hint to store against a row, given whether anything will try again.
  ///
  /// Several failures are worded for the optimistic case, and the worst of
  /// them is the one people actually see: [SourceFailure.signInRequired] says
  /// the download "will be retried automatically. If it keeps happening, try
  /// again in a few minutes". That is true for the first two attempts and a
  /// lie on the third — which is the only one that stays on screen, because
  /// the first two put the row back in the queue. So a track that has run out
  /// of attempts against a bot check sat there promising a retry that was
  /// never coming, and the honest reading of it — that this source is done and
  /// the user has to do something — was available nowhere in the app.
  ///
  /// A hint is only rewritten when it would otherwise promise something. A
  /// failure that was never retryable already says what it says, and its own
  /// wording is better than anything generic: "no downloadable audio was
  /// found" comes with "the source may be a live stream", and replacing that
  /// with a sentence about attempts would lose the part worth reading.
  static String? _hintFor(XPlayFailure failure, {required bool willRetry}) {
    if (willRetry || !failure.isRetryable) return failure.hint;
    return 'XPlay tried ${DownloadJob.maxAttempts} times and has stopped. '
        'The sources it asked are listed below — pick one of them by hand, '
        'or try again later.';
  }

  void _fail(DownloadJob job, XPlayFailure failure) {
    // The manager was torn down while this job was in flight. [dispose]
    // cancels the running tokens, but a transfer already past its last
    // cancellation check still unwinds through here — and every branch below
    // writes to the database, which by then is closed. The row is not worth
    // recovering: the process is going away, and the job is picked up again on
    // the next launch by the same boot pass that re-queues interrupted
    // downloads.
    if (_disposed) return;

    _noteBackPressure(job, failure);

    // Being refused is not this track's fault, and counting it against the
    // track is how a heavily limited afternoon ended with hundreds of songs
    // marked permanently failed for a block that had long since lifted. The
    // job goes back in the queue with its attempts intact, and the queue as a
    // whole stops for a while — see [_enterCooldown].
    if (failure is RateLimitFailure) {
      _enterCooldown(failure);
      final current = _dao.byId(job.id) ?? job;
      // Held back for as long as that source is resting. The queue itself
      // carries on — there is another provider — but handing this job straight
      // back would have it knock on the same closed door as fast as the event
      // loop allows.
      _defer(
        job.id,
        _health.remainingFor(_sources.providerKeyFor(failure.service)) ??
            // Null means the rest is already over, not that it is unknown.
            _requeueDelay,
      );
      // No error is written to the row: the row is fine, and a red "failed"
      // line against a track that is simply waiting its turn is what sent
      // people looking for a fault in the track. The wait is a property of the
      // queue, and the downloads screen says so once, at the top.
      _dao.update(
        current.copyWith(
          state: DownloadState.queued,
          bytesDone: 0,
          failure: null,
        ),
      );
      notifyListeners();
      return;
    }

    final attempts = job.attempts + 1;
    final canRetry =
        failure.isRetryable && attempts < DownloadJob.maxAttempts;

    if (failure is CancelledFailure) {
      log.debug(_tag, 'job ${job.id} cancelled');
      final current = _dao.byId(job.id);

      // The user asked for this one to stop, so it stops — whatever the row
      // says. See [_userCancelled] for why the row cannot be trusted here.
      if (_userCancelled.remove(job.id)) {
        if (current != null && !current.state.isTerminal) {
          _dao.update(
            current.copyWith(state: DownloadState.cancelled, bytesDone: 0),
          );
        }
        return;
      }

      // A cancellation that nobody has already recorded — a pause, or a token
      // tripped somewhere below — must still leave the row in a state the
      // runner can pick up again. Leaving it `downloading` strands the job for
      // good, because only `queued` rows are ever started.
      if (current != null && current.state.isActive) {
        _dao.update(
          current.copyWith(
            state: _paused ? DownloadState.paused : DownloadState.queued,
            bytesDone: 0,
          ),
        );
      }
      return;
    }

    log.failure(_tag, failure);

    // Remember that this recording is unavailable so its siblings fail
    // immediately instead of each repeating the same expensive lookup.
    if (!canRetry) {
      final sourceKey = _jobSourceKeys[job.id];
      if (sourceKey != null) _rememberFailedSource(sourceKey, failure);
      // Across restarts as well, and per track rather than per recording. See
      // [_recordAttempt].
      _recordAttempt(job, failure);
    }

    _dao.update(
      job.copyWith(
        state: canRetry ? DownloadState.queued : DownloadState.failed,
        attempts: attempts,
        failure: StoredFailure(
          code: failure.code,
          message: failure.message,
          hint: _hintFor(failure, willRetry: canRetry),
        ),
      ),
    );

    if (canRetry) {
      // Back off so a flaky connection does not spin through all attempts in
      // a fraction of a second.
      //
      // Being rate limited is a different kind of wait: the service has decided
      // to ignore this address for a while, and three seconds is not a while.
      // Retrying on the ordinary schedule burns every attempt inside the window
      // and reports failure for something that would have worked a minute
      // later. Proportional rather than a fixed number of seconds, so a test
      // that injects a short backoff still gets a short one.
      final delay = failure is RateLimitFailure
          ? _retryDelay(attempts) * _rateLimitBackoff
          : _retryDelay(attempts);
      log.info(_tag, 'retrying in ${delay.inSeconds}s (attempt $attempts)');
      // Deferred, not merely timed: the runner pumps the queue as soon as this
      // job returns, so a bare timer would not stop the retry starting
      // immediately and burning every attempt in a few milliseconds.
      _defer(job.id, delay);
    }
  }

  /// File extension for a stream.
  ///
  /// WebM-contained Opus is stored as `.opus` in an Ogg-style name only when
  /// the container really is Ogg; otherwise the true container is kept, since
  /// lying about it would break every other player the user might open the
  /// folder with.
  static String _extensionFor(StreamCandidate stream) {
    final container = stream.container.toLowerCase();
    if (container.contains('webm')) return 'webm';
    if (container.contains('mp4') || container.contains('m4a')) return 'm4a';
    // YouTube's Opus arrives in an Ogg container and is named for its codec,
    // as players expect; an Ogg holding Vorbis is an `.ogg`.
    if (container.contains('ogg')) {
      return stream.codec == AudioCodec.vorbis ? 'ogg' : 'opus';
    }
    if (container.isEmpty) return 'bin';
    return p.extension('x.$container').replaceFirst('.', '');
  }

  // ---------------------------------------------------------- notifications

  /// Shortest gap between two progress-driven notifications.
  ///
  /// Each transfer reports four times a second and each notification re-reads
  /// the visible queue and its totals, so with several running at once the
  /// screen was being rebuilt far more often than it could be looked at.
  /// Coalescing to five updates a second is past the point anyone can see the
  /// difference, and the number of transfers no longer decides how much work
  /// the UI does.
  static const Duration _progressNotifyInterval = Duration(milliseconds: 200);

  DateTime _lastNotified = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _pendingNotify;

  /// Announces a progress tick, at most [_progressNotifyInterval] apart.
  ///
  /// Never drops the last tick: one that arrives inside the window is held by
  /// a timer rather than thrown away, so a transfer that finishes right after
  /// reporting still leaves the bar where it really got to.
  void _notifyProgress() {
    if (_disposed) return;
    final waited = DateTime.now().difference(_lastNotified);
    if (waited >= _progressNotifyInterval) {
      notifyListeners();
      return;
    }
    _pendingNotify ??= Timer(_progressNotifyInterval - waited, () {
      _pendingNotify = null;
      notifyListeners();
    });
  }

  @override
  void notifyListeners() {
    // Downloads outlive the widget tree: a transfer, an enrichment lookup or a
    // retry timer can still land after shutdown has begun. Reporting to a
    // disposed notifier is an assertion failure, and losing the last update of
    // a queue that is being torn down costs nothing.
    if (_disposed) return;
    // Anything announced here supersedes a held progress tick, and restarts
    // the window: a state change is an update in its own right.
    _pendingNotify?.cancel();
    _pendingNotify = null;
    _lastNotified = DateTime.now();
    super.notifyListeners();
  }

  bool _disposed = false;

  @override
  void dispose() {
    // Idempotent on purpose: this object is owned by [AppServices] and also
    // handed to a `ChangeNotifierProvider`, and both dispose what they hold.
    // Whichever gets there second must not bring the app down on its way out.
    if (_disposed) return;
    _disposed = true;
    _paused = true;
    _pendingNotify?.cancel();
    _pendingNotify = null;
    _sweepTimer?.cancel();
    _sweepTimer = null;
    for (final token in _running.values) {
      token.cancel();
    }
    _artworkClient.close();
    super.dispose();
  }
}
