import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import '../core/ids.dart';
import '../data/db/download_dao.dart';
import '../data/repositories/library_repository.dart';
import '../data/settings/settings_controller.dart';
import '../domain/download_job.dart';
import '../sources/source_registry.dart';
import '../sources/track_matcher.dart';
import 'file_downloader.dart';

/// Runs the download queue.
///
/// Owns the whole path from "user asked for this track" to "there is a
/// playable file and a complete library entry": resolving a stream, choosing
/// the quality, transferring bytes, moving the file into place, and then
/// filling in lyrics and cover art.
///
/// Nothing is transcoded. The source already serves Opus, so the bytes that
/// arrive are the bytes that get stored.
class DownloadManager extends ChangeNotifier {
  DownloadManager({
    required DownloadDao dao,
    required LibraryRepository library,
    required SourceRegistry sources,
    required SettingsController settings,
    FileDownloader? downloader,
    Duration Function(int attempts)? retryDelay,
    Duration requeueDelay = const Duration(seconds: 2),
    http.Client? artworkClient,
  })  : _dao = dao,
        _library = library,
        _sources = sources,
        _settings = settings,
        _downloader = downloader ?? FileDownloader(),
        _retryDelay = retryDelay ?? _defaultRetryDelay,
        _requeueDelay = requeueDelay,
        _artworkClient = artworkClient ?? http.Client();

  final DownloadDao _dao;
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

  bool _pumping = false;
  bool _paused = false;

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

  List<DownloadJob> get jobs => _dao.all();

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
  void enqueueAll(Iterable<Track> tracks, {AudioQuality? quality}) {
    var queued = 0;
    for (final track in tracks) {
      if (enqueue(track, quality: quality) != null) queued++;
    }
    log.info(_tag, 'queued $queued track(s)');
    notifyListeners();
    unawaited(pump());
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
    for (final job in _dao.all()) {
      if (job.state == DownloadState.failed) retry(job.id);
    }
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
    // Anything the pause stopped goes back in the queue.
    for (final job in _dao.all()) {
      if (job.state == DownloadState.paused ||
          job.state == DownloadState.cancelled) {
        _dao.update(job.copyWith(state: DownloadState.queued, bytesDone: 0));
      }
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
    _pumping = true;
    try {
      while (!_paused) {
        final free = _settings.value.maxConcurrentDownloads - _running.length;
        if (free <= 0) break;

        // Ask for extra rows: the ones at the front may be waiting out a retry
        // backoff, and skipping those must not hide the ones behind them.
        final next = [
          for (final job in _dao.nextPending(free + _deferred.length))
            if (!_isDeferred(job)) job,
        ].take(free).toList();
        if (next.isEmpty) break;

        for (final job in next) {
          // Mark it taken before awaiting, so the next loop iteration does not
          // pick up the same job.
          _dao.update(job.copyWith(state: DownloadState.resolving));
          unawaited(_run(job));
        }
        // Give the started jobs a chance to register before recounting.
        await Future<void>.delayed(Duration.zero);
      }
    } finally {
      _pumping = false;
    }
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

      final source = track.source;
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
    _failedSources[sourceKey] = failure;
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
      ),
    );
    log.info(_tag, '${track.title}: attached to existing ${shared.relativePath}');
    _completions++;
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

  Future<void> _downloadAndCommit(
    DownloadJob job,
    Track initialTrack,
    SourceRef initialSource,
    CancellationToken token,
  ) async {
    var track = initialTrack;
    var source = initialSource;

    // ---- match -----------------------------------------------------------
    // Spotify and similar provide a track list but never audio. Those entries
    // are matched to a downloadable source here, at download time rather than
    // at import time, so pasting a 200-track playlist stays instant.
    if (source.provider != _sources.audioSource.key) {
      token.throwIfCancelled();
      final match = await TrackMatcher(_sources.audioSource).findAudioFor(
        track,
        // A track read out of a compilation's description knows its length
        // only as the gap between two hand-typed timecodes.
        approximateDuration: source.needsMatching,
      );
      source = match.ref;
      track = track.copyWith(
        source: match.ref,
        artworkUrl: track.artworkUrl ?? match.artworkUrl,
      );
      _library.save(track);
    }

    // ---- resolve ---------------------------------------------------------
    token.throwIfCancelled();
    final candidates = await _sources.audioSource.resolveStreams(source);
    final chosen = StreamCandidate.pickBest(candidates, job.quality);
    if (chosen == null) {
      throw SourceFailure.noAudioStream(title: track.title);
    }

    log.info(_tag, '${track.title}: chose $chosen');

    // Every later write starts from this snapshot rather than from `job`,
    // which still says "zero bytes of zero": rewriting the whole row from the
    // stale copy blanks the progress the transfer just reported.
    var current = job.copyWith(
      state: DownloadState.downloading,
      bytesTotal: chosen.sizeBytes,
    );
    _dao.update(current);
    notifyListeners();

    // ---- transfer --------------------------------------------------------
    final partialPath = _library.storage.partialPathFor(job.id);
    await _downloader.save(
      // The source streams its own bytes: it knows how to chunk a throttled
      // stream and how to recover when the resolved URL has expired, which a
      // plain GET of chosen.url does not.
      bytes: _sources.audioSource.download(source, chosen),
      partialPath: partialPath,
      expectedBytes: chosen.sizeBytes,
      cancellation: token,
      onProgress: (progress) {
        _progress[job.id] = progress;
        _dao.updateProgress(job.id, progress.bytesDone, progress.bytesTotal);
        notifyListeners();
      },
    );

    token.throwIfCancelled();

    // ---- commit ----------------------------------------------------------
    current = current.copyWith(
      state: DownloadState.finishing,
      bytesDone: chosen.sizeBytes,
    );
    _dao.update(current);
    notifyListeners();

    final extension = _extensionFor(chosen);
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
        codec: chosen.codec,
        bitrateKbps: chosen.bitrateKbps,
        sizeBytes: chosen.sizeBytes,
        quality: job.quality,
        sampleRate: chosen.sampleRate,
        channels: chosen.channels,
        downloadedAt: DateTime.now().toUtc(),
        clipStart: clip?.$1,
        clipEnd: clip?.$2,
      ),
    );
    _library.save(updated);

    _dao.update(
      current.copyWith(
        state: DownloadState.completed,
        bytesDone: chosen.sizeBytes,
        bytesTotal: chosen.sizeBytes,
      ),
    );
    log.info(_tag, 'completed ${track.artist} - ${track.title}');
    _completions++;
    notifyListeners();

    // ---- enrich ----------------------------------------------------------
    // Deliberately after the job is marked complete: the track is playable
    // now, and lyrics or artwork failing must not mark the download failed.
    unawaited(enrich(updated));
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
  Future<void> enrich(Track track, {bool force = false}) async {
    final settings = _settings.value;
    var current = track;
    var changed = false;

    if ((settings.autoFetchArtwork || force) &&
        (current.artworkPath == null || current.genres.isEmpty)) {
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
      final artworkUrl = current.artworkUrl;
      if (artworkUrl != null && current.artworkPath == null) {
        final path = await _saveArtwork(current, artworkUrl);
        if (path != null) {
          current = current.copyWith(artworkPath: path);
          changed = true;
        }
      }

      if (changed) _saveEnrichment(current);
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

    if (changed) _enrichments++;
    notifyListeners();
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
  Future<List<int>?> _fetchImage(String url) async {
    final parsed = Uri.tryParse(url);
    if (parsed == null || !parsed.hasScheme) return null;
    try {
      final response = await _artworkClient
          .get(parsed)
          .timeout(const Duration(seconds: 15));
      if (response.statusCode != 200 || response.bodyBytes.isEmpty) return null;
      return response.bodyBytes;
    } on Object catch (error) {
      log.debug(_tag, 'artwork download skipped: $error');
      return null;
    }
  }

  void _fail(DownloadJob job, XPlayFailure failure) {
    final attempts = job.attempts + 1;
    final canRetry =
        failure.isRetryable && attempts < DownloadJob.maxAttempts;

    if (failure is CancelledFailure) {
      log.debug(_tag, 'job ${job.id} cancelled');
      // A cancellation that nobody has already recorded — a pause, or a token
      // tripped somewhere below — must still leave the row in a state the
      // runner can pick up again. Leaving it `downloading` strands the job for
      // good, because only `queued` rows are ever started.
      final current = _dao.byId(job.id);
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
      if (sourceKey != null) _failedSources[sourceKey] = failure;
    }

    _dao.update(
      job.copyWith(
        state: canRetry ? DownloadState.queued : DownloadState.failed,
        attempts: attempts,
        failure: StoredFailure(
          code: failure.code,
          message: failure.message,
          hint: failure.hint,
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
    if (container.contains('ogg')) return 'opus';
    if (container.isEmpty) return 'bin';
    return p.extension('x.$container').replaceFirst('.', '');
  }

  @override
  void notifyListeners() {
    // Downloads outlive the widget tree: a transfer, an enrichment lookup or a
    // retry timer can still land after shutdown has begun. Reporting to a
    // disposed notifier is an assertion failure, and losing the last update of
    // a queue that is being torn down costs nothing.
    if (_disposed) return;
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
    for (final token in _running.values) {
      token.cancel();
    }
    _artworkClient.close();
    super.dispose();
  }
}
