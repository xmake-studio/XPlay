import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import '../core/ids.dart';
import '../data/repositories/library_repository.dart';
import '../downloads/download_manager.dart';
import '../playback/audio_probe.dart';
import '../sources/chapter_parser.dart';
import '../sources/source_models.dart';
import '../sources/source_registry.dart';
import '../sources/spotify_account.dart';
import '../sources/title_parser.dart';
import '../sources/track_matcher.dart';
import '../sources/track_source.dart';
import 'page_list.dart';
import 'spotify_export.dart';
import 'spotify_liked_list.dart';

/// What to do with a long video that has a track list in its description.
enum ChapterMode {
  /// Import the video itself as one track.
  wholeVideo(
    'Keep as one track',
    'The whole video becomes a single entry.',
  ),

  /// Split it, with every track playing out of the one downloaded file.
  splitInPlace(
    'Split by timecodes',
    'The video is downloaded once and each song plays a slice of it. '
        'Exact, and by far the smallest download.',
  ),

  /// Take only the names, and find each song at its own source.
  ///
  /// Timecodes in a description are written by hand and are routinely a second
  /// or two out, and plenty of mixes are beat-matched or cross-faded so that
  /// there is no clean cut to make at all. Both are barely noticeable played
  /// in order and ruinous on shuffle, where every track starts with the tail
  /// of whatever preceded it in the mix. This mode throws the video away and
  /// keeps the track list, downloading each song separately.
  separateSources(
    'Use the track list only',
    'Reads the names from the description and finds each song on its own, '
        'ignoring the video. Bigger download, but no bleed from the mix and '
        'no timecodes that are slightly off.',
  );

  const ChapterMode(this.label, this.blurb);

  final String label;
  final String blurb;

  bool get usesChapters => this != ChapterMode.wholeVideo;
}

/// What an import will do, shown to the user before anything is downloaded.
@immutable
class ImportPreview {
  const ImportPreview({
    required this.title,
    required this.kind,
    required this.origin,
    required this.tracks,
    required this.alreadyInLibrary,
    this.sourceUrl,
    this.author,
    this.artworkUrl,
    this.chapters = const [],
    this.chapterTracks = const [],
    this.separateChapterTracks = const [],
    this.calibratedBytesPerSecond,
  });

  final String title;
  final LinkKind kind;
  final PlaylistOrigin origin;
  final String? sourceUrl;
  final String? author;
  final String? artworkUrl;

  /// What will be imported if chapters are not used.
  final List<SourceTrack> tracks;

  /// Chapters detected inside a single long video, if any.
  final List<Chapter> chapters;

  /// The same chapters expressed as importable tracks, each pointing at its
  /// slice of the one video.
  final List<SourceTrack> chapterTracks;

  /// The same chapters as tracks with no source at all, to be found
  /// individually at download time.
  final List<SourceTrack> separateChapterTracks;

  /// How many of [tracks] the library already has.
  final int alreadyInLibrary;

  /// Real bytes per second measured from a sample of streams.
  ///
  /// Used to turn a duration-based guess into a close estimate. Null when no
  /// sample could be taken.
  final double? calibratedBytesPerSecond;

  bool get canSplitChapters => chapters.length >= 3;

  bool get isSingleTrack => tracks.length == 1 && !canSplitChapters;

  int get newTrackCount => tracks.length - alreadyInLibrary;

  /// What importing under [mode] would actually add.
  List<SourceTrack> tracksFor(ChapterMode mode) {
    if (!canSplitChapters) return tracks;
    return switch (mode) {
      ChapterMode.wholeVideo => tracks,
      ChapterMode.splitInPlace => chapterTracks,
      ChapterMode.separateSources => separateChapterTracks,
    };
  }

  /// Estimated download size at [quality].
  ///
  /// Marked exact only when every track reported a real content length, which
  /// happens for single-track imports. For a playlist the total is calibrated
  /// against a sample and clearly presented as approximate.
  DownloadEstimate estimateFor(
    AudioQuality quality, {
    ChapterMode mode = ChapterMode.wholeVideo,
  }) {
    // Splitting a video in place downloads the source exactly once, so the
    // size is the video's own size — summing the parts would report a two-hour
    // mix thirty times over. Sourcing each song separately is the opposite:
    // there the parts really are separate downloads, and the total is their
    // sum, which is roughly the same number for a well-cut mix and much larger
    // for one with long gaps.
    final measured =
        mode == ChapterMode.separateSources && canSplitChapters
            ? separateChapterTracks
            : tracks;
    if (measured.isEmpty) return const DownloadEstimate.empty();

    final bytesPerSecond = calibratedBytesPerSecond ??
        (quality.nominalKbps * 1000 / 8) * 1.02;

    var estimate = const DownloadEstimate.empty();
    for (final track in measured) {
      estimate = estimate.add(
        StreamCandidate(
          url: '',
          codec: AudioCodec.opus,
          bitrateKbps: quality.nominalKbps,
          sizeBytes: (track.duration.inSeconds * bytesPerSecond).round(),
          container: 'webm',
          isSizeExact: false,
        ),
        track.duration,
      );
    }
    return estimate;
  }
}

/// Result of committing an import.
@immutable
class ImportResult {
  const ImportResult({
    required this.added,
    required this.skipped,
    required this.queued,
    this.starred = 0,
    this.dated = 0,
    this.trackIds = const [],
    this.playlist,
  });

  final int added;
  final int skipped;
  final int queued;

  /// How many tracks this import starred, which is how many it put into Liked
  /// Songs. Non-zero only for the liked half of a Spotify export.
  final int starred;

  /// The library track each imported entry ended up as, in the list's order.
  final List<String> trackIds;

  /// How many tracks came with the date they were added at the source.
  final int dated;

  final Playlist? playlist;

  String get summary {
    final parts = <String>[
      if (added > 0) '$added added',
      if (skipped > 0) '$skipped already in library',
      if (starred > 0) '$starred starred',
      if (queued > 0) '$queued queued for download',
      if (added == 0 && dated > 0) 'dates updated',
    ];
    return parts.isEmpty ? 'Nothing to import' : parts.join(' · ');
  }
}

/// What one whole Spotify export added, part by part.
@immutable
class SpotifyImportResult {
  const SpotifyImportResult({required this.parts});

  /// One entry per playlist imported, plus one for the liked songs.
  final List<({String name, ImportResult result})> parts;

  int get added => parts.fold(0, (sum, part) => sum + part.result.added);

  int get skipped => parts.fold(0, (sum, part) => sum + part.result.skipped);

  int get queued => parts.fold(0, (sum, part) => sum + part.result.queued);

  int get starred => parts.fold(0, (sum, part) => sum + part.result.starred);

  int get playlistsCreated =>
      parts.where((part) => part.result.playlist != null).length;

  String get summary {
    final bits = <String>[
      if (added > 0) '$added track${added == 1 ? '' : 's'} added',
      if (skipped > 0) '$skipped already in library',
      if (playlistsCreated > 0)
        '$playlistsCreated playlist${playlistsCreated == 1 ? '' : 's'}',
      if (starred > 0) '$starred starred',
      if (queued > 0) '$queued queued for download',
    ];
    return bits.isEmpty ? 'Nothing to import' : bits.join(' · ');
  }
}

/// Turns a pasted link, a search result or a local file into library entries.
class ImportService {
  ImportService({
    required LibraryRepository library,
    required SourceRegistry sources,
    required DownloadManager downloads,
    AudioProbe? probe,
  })  : _library = library,
        _sources = sources,
        _downloads = downloads,
        _probe = probe ?? AudioProbe();

  final LibraryRepository _library;
  final SourceRegistry _sources;
  final DownloadManager _downloads;
  final AudioProbe _probe;

  static const String _tag = 'import';

  /// How many streams to resolve when calibrating a playlist size estimate.
  ///
  /// Each one is a network round trip, so this trades a second of waiting for
  /// a total that is close instead of theoretical.
  static const int _calibrationSample = 4;

  /// How many tracks an import looks up artwork and lyrics for up front.
  ///
  /// Enough to cover the top of any list the user is about to open, and small
  /// enough that importing a whole Spotify library does not turn into
  /// thousands of queued catalogue requests.
  static const int _enrichmentBudget = 60;

  // ---------------------------------------------------------------- preview

  /// Inspects [input] and describes what importing it would do.
  Future<ImportPreview> preview(String input) async {
    final trimmed = input.trim();
    if (trimmed.isEmpty) {
      throw const ValidationFailure(field: 'Link', problem: 'is empty');
    }

    final kind = _sources.classify(trimmed);
    log.info(_tag, 'input classified as ${kind.name}');

    return switch (kind) {
      LinkKind.youtubeVideo => _previewVideo(trimmed),
      LinkKind.youtubePlaylist ||
      LinkKind.spotifyPlaylist ||
      LinkKind.spotifyAlbum ||
      LinkKind.spotifyTrack ||
      LinkKind.soundcloud ||
      LinkKind.bandcamp ||
      LinkKind.audius ||
      LinkKind.archive ||
      LinkKind.deezer =>
        _previewCollection(trimmed, kind),
      LinkKind.searchQuery => _previewSearch(trimmed),
      LinkKind.yandexMusic ||
      LinkKind.zvuk ||
      LinkKind.unknown => throw ImportFailure.unrecognisedLink(input: trimmed),
    };
  }

  Future<ImportPreview> _previewVideo(String url) async {
    final videoId = _sources.audio.handles(url)
        ? SourceRef(provider: _sources.audioSource.key, id: _requireVideoId(url))
        : throw ImportFailure.unrecognisedLink(input: url);

    final details = await _sources.audio.details(videoId);

    // A long video with a track list in its description is almost always a
    // compilation, so offer to split it.
    final chapters = ChapterParser.fromDescription(
      details.description ?? '',
      totalDuration: details.duration,
    );

    final chapterTracks = [
      for (final chapter in chapters)
        _chapterToSourceTrack(chapter, details),
    ];

    final separateChapterTracks = [
      for (final chapter in chapters)
        _chapterToSourceTrack(chapter, details, separate: true),
    ];

    final streams = await _sources.audio.resolveStreams(videoId);

    return ImportPreview(
      title: details.title,
      kind: LinkKind.youtubeVideo,
      origin: PlaylistOrigin.chapters,
      sourceUrl: url,
      author: details.artist,
      artworkUrl: details.artworkUrl,
      tracks: [details],
      chapters: chapters,
      chapterTracks: chapterTracks,
      separateChapterTracks: separateChapterTracks,
      alreadyInLibrary: _countExisting([details]),
      calibratedBytesPerSecond: _bytesPerSecondFrom(
        streams,
        details.duration,
      ),
    );
  }

  Future<ImportPreview> _previewCollection(String url, LinkKind kind) async {
    final source = _sources.collectionSourceFor(url);
    if (source == null) throw ImportFailure.unrecognisedLink(input: url);

    final collection = await source.collection(url);

    return ImportPreview(
      title: collection.title,
      kind: kind,
      origin: collection.origin,
      sourceUrl: url,
      author: collection.author,
      artworkUrl: collection.artworkUrl,
      tracks: collection.tracks,
      alreadyInLibrary: _countExisting(collection.tracks),
      calibratedBytesPerSecond: await _calibrate(collection.tracks),
    );
  }

  Future<ImportPreview> _previewSearch(String query) async {
    final results = await _searchEverywhere(
      query,
      primaryLimit: 20,
      otherLimit: _otherSourceResults,
    );
    if (results.isEmpty) {
      throw NotFoundFailure(
        what: '"$query"',
        hint: 'Try a different spelling, or paste a link instead.',
      );
    }
    return ImportPreview(
      title: query,
      kind: LinkKind.searchQuery,
      origin: PlaylistOrigin.manual,
      tracks: results,
      alreadyInLibrary: _countExisting(results),
    );
  }

  /// Resolves a handful of real streams to learn the true bytes per second.
  Future<double?> _calibrate(List<SourceTrack> tracks) async {
    final sample = tracks
        .where((track) => track.duration.inSeconds > 30)
        .take(_calibrationSample)
        .toList();
    if (sample.isEmpty) return null;

    var totalBytes = 0;
    var totalSeconds = 0;

    for (final track in sample) {
      // Asked of the provider the track came from. A track list with no audio
      // of its own — Spotify, Deezer — has no stream to measure yet, and a
      // SoundCloud set is not YouTube's to answer for.
      final source = _sources.audioSourceFor(track.ref.provider);
      if (source == null) continue;
      try {
        final streams = await source.resolveStreams(track.ref);
        final chosen = StreamCandidate.pickBest(streams, AudioQuality.high);
        if (chosen == null) continue;
        totalBytes += chosen.sizeBytes;
        totalSeconds += track.duration.inSeconds;
      } on XPlayFailure catch (failure) {
        // Calibration is a nicety; a failure here just means a rougher
        // estimate, never a failed import.
        log.debug(_tag, 'calibration skipped: ${failure.code}');
      }
    }

    if (totalSeconds == 0) return null;
    return totalBytes / totalSeconds;
  }

  // ----------------------------------------------------- searching everywhere

  /// How many results each source other than the primary adds to a search.
  ///
  /// Enough that the right upload, if a source has it, is in the list; few
  /// enough that twenty YouTube results are not buried under sixty others.
  static const int _otherSourceResults = 8;

  /// How long a person waits on any one source before its answer is dropped.
  ///
  /// The sources are asked together, so the slowest one sets the wait. A
  /// provider that is having a bad afternoon should cost its own results, not
  /// hold everyone else's back for the full network timeout.
  static const Duration _interactiveSearchTimeout = Duration(seconds: 12);

  /// Searches every enabled source at once and merges what they found.
  ///
  /// Merged a rank at a time — each source's first result, then each one's
  /// second — so the best answer from every catalogue is near the top, where
  /// it can be seen, rather than below the primary source's twentieth.
  ///
  /// One source failing costs only its own results. Every source failing
  /// throws the primary's failure, which is the one most worth reading.
  Future<List<SourceTrack>> _searchEverywhere(
    String query, {
    required int primaryLimit,
    required int otherLimit,
  }) async {
    final sources = _sources.searchSources;

    final answers = await Future.wait([
      for (final source in sources)
        _searchOne(
          source,
          query,
          identical(source, _sources.audio) ? primaryLimit : otherLimit,
        ),
    ]);

    if (answers.every((answer) => answer.results == null)) {
      for (final answer in answers) {
        if (answer.failure case final failure?) throw failure;
      }
    }
    return _interleave([
      for (final answer in answers) answer.results ?? const [],
    ]);
  }

  /// One source's answer, with a refusal or a timeout turned into a value so
  /// that [Future.wait] does not abandon everyone else's over it.
  Future<({List<SourceTrack>? results, XPlayFailure? failure})> _searchOne(
    TrackSource source,
    String query,
    int limit,
  ) async {
    try {
      final results = await source
          .search(query, limit: limit)
          .timeout(_interactiveSearchTimeout);
      return (results: results, failure: null);
    } on TimeoutException {
      log.info(_tag, '${source.displayName} search timed out');
      return (
        results: null,
        failure: NetworkFailure.timeout(what: source.displayName),
      );
    } on XPlayFailure catch (failure) {
      log.info(_tag, '${source.displayName} search failed (${failure.code})');
      return (results: null, failure: failure);
    }
  }

  /// Takes one from each list in turn until all are empty.
  static List<SourceTrack> _interleave(List<List<SourceTrack>> lists) {
    final seen = <SourceRef>{};
    final merged = <SourceTrack>[];
    final longest = lists.fold(0, (most, list) => math.max(most, list.length));
    for (var rank = 0; rank < longest; rank++) {
      for (final list in lists) {
        if (rank < list.length && seen.add(list[rank].ref)) {
          merged.add(list[rank]);
        }
      }
    }
    return merged;
  }

  double? _bytesPerSecondFrom(List<StreamCandidate> streams, Duration duration) {
    if (streams.isEmpty || duration.inSeconds == 0) return null;
    final chosen = StreamCandidate.pickBest(streams, AudioQuality.high);
    if (chosen == null) return null;
    return chosen.sizeBytes / duration.inSeconds;
  }

  /// Turns one chapter into an importable track.
  ///
  /// [separate] chooses between the two ways to own a compilation. The default
  /// points every chapter at the same recording with its own offsets, which is
  /// one download for the lot. [separate] instead keeps only the name, artist
  /// and length and leaves the source to be found per track, which is what the
  /// user wants when the timecodes are approximate or the mix is cross-faded.
  ///
  /// The separate form deliberately does *not* use a `#start` suffix on a
  /// shared base id. That suffix is precisely how the download queue
  /// recognises siblings cut out of one file and attaches them all to the
  /// first download — the behaviour this mode exists to avoid.
  SourceTrack _chapterToSourceTrack(
    Chapter chapter,
    SourceTrack video, {
    bool separate = false,
  }) {
    final parsed = chapter.parsed(fallbackArtist: video.artist);
    return SourceTrack(
      // The `#start` suffix keeps each chapter's id distinct while still
      // pointing at the one underlying recording.
      ref: separate
          ? SourceRef.pending('${video.ref.baseId}-${chapter.start.inSeconds}')
          : video.ref.clipAt(chapter.start),
      title: parsed.title,
      artist: parsed.artist,
      featuring: parsed.featuring,
      // Only the in-place split really belongs to the video. A separately
      // sourced track is its own recording, and filing it under the mix's
      // title would put a made-up album on every one of them.
      album: separate ? null : video.title,
      duration: chapter.duration,
      // Same reasoning: the compilation's thumbnail is not this song's cover,
      // and leaving it off lets the metadata lookup supply a real one.
      artworkUrl: separate ? null : video.artworkUrl,
      year: video.year,
      variant: parsed.variant,
      uploaderName: separate ? null : video.uploaderName,
    );
  }

  /// The library's copy of [source], found by name because its ref cannot say.
  ///
  /// Only for entries that carry no audio of their own — a Spotify export row,
  /// or a track list read out of a description. Those are matched to a real
  /// recording at download time, and the row keeps the ref of whatever it was
  /// matched to, so on a library written before source aliases existed the id
  /// the entry was imported under is simply gone. Without this the next import
  /// of the same export cannot tell that it has the song, and adds it again.
  ///
  /// Deliberately not done for a ref that *is* a recording: two YouTube videos
  /// with the same artist and title are two different uploads of it, and the
  /// user asked for the one they linked.
  Track? _existingByName(SourceTrack source) {
    final isListOnly = source.ref.needsMatching ||
        _sources.audioSourceFor(source.ref.provider) == null;
    if (!isListOnly) return null;
    Track? named(String title) => _library.trackByName(
          title: title,
          artist: source.artist,
          variant: source.variant,
        );
    // Some lists keep "(feat. …)" in the title, where the library, which files
    // guests separately, does not.
    final parsed = TitleParser.parse(source.title);
    return named(source.title) ??
        (parsed.featuring.isEmpty || parsed.artist != 'Unknown artist'
            ? null
            : named(parsed.title));
  }

  int _countExisting(List<SourceTrack> tracks) => tracks
      .where((track) =>
          _library.trackBySource(track.ref) != null ||
          _existingByName(track) != null)
      .length;

  static String _requireVideoId(String url) {
    final match = RegExp(
      r'(?:v=|youtu\.be/|/shorts/|/embed/|/live/)([A-Za-z0-9_-]{11})',
    ).firstMatch(url);
    if (match != null) return match.group(1)!;
    if (RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(url.trim())) return url.trim();
    throw ImportFailure.unrecognisedLink(input: url);
  }

  // ----------------------------------------------------------------- commit

  /// Creates the library entries described by [preview] and queues downloads.
  ///
  /// [only] narrows the import to a chosen subset. It must come from the list
  /// [mode] selects, which is what the import screen hands back.
  ///
  /// [star] stars everything imported, new or already present, which is how a
  /// list of liked songs arrives: the star is what puts a track in Liked Songs,
  /// so there is nothing else for that import to do.
  Future<ImportResult> commit(
    ImportPreview preview, {
    required AudioQuality quality,
    ChapterMode mode = ChapterMode.wholeVideo,
    bool createPlaylist = true,
    bool startDownloads = true,
    String? playlistName,
    List<SourceTrack>? only,
    bool star = false,

    /// Source ids to star, for the hearts in the search preview.
    ///
    /// Liking a track used to mean importing it, going to find it in the
    /// library and liking it there — three steps for the thing people do at
    /// the moment they decide to add a song. This is that decision recorded
    /// where it is made.
    Set<String> starSourceIds = const {},

    /// A playlist the imported tracks are appended to, on top of any the
    /// import creates for itself.
    String? addToPlaylistId,

    /// Whether the list is in the order its source keeps it in. A page sorted
    /// by title is not, and must not reorder a playlist already here.
    bool ordered = true,
  }) async {
    final incoming = only ?? preview.tracksFor(mode);

    if (incoming.isEmpty) {
      return const ImportResult(added: 0, skipped: 0, queued: 0);
    }

    final tracks = <Track>[];
    final created = <Track>[];
    var skipped = 0;

    // The new rows are collected and written in one transaction rather than
    // saved one at a time. A playlist of a few dozen never made that worth
    // caring about; an imported Spotify export is four figures of tracks, and
    // there it is the difference between one commit and a thousand.
    // Refs created in this pass, so a list that names the same song twice is
    // still stored once. Saving row by row used to give that for free, since
    // the second lookup found what the first had just written.
    final createdByRef = <String, Track>{};

    for (final source in incoming) {
      final key = '${source.ref.provider}:${source.ref.id}';
      final existing = _library.trackBySource(source.ref) ??
          createdByRef[key] ??
          _existingByName(source);
      if (existing != null) {
        skipped++;
        tracks.add(existing);
        // The ref this entry arrived under now belongs to the track it was
        // recognised as, so the next import takes the fast path — and so a
        // track whose original id was lost gets it back.
        _library.claimSource(existing.id, source.ref);
        continue;
      }
      final track = source.toTrack(id: Ids.uuid());
      createdByRef[key] = track;
      created.add(track);
      tracks.add(track);
    }
    if (created.isNotEmpty) _library.saveAll(created);

    final dates = <String, DateTime>{
      for (var i = 0; i < incoming.length; i++)
        if (incoming[i].addedAt case final date?) tracks[i].id: date,
    };
    // A song already here was added when its source says, if that is earlier:
    // a library imported in one evening otherwise all dates from that evening.
    final redated = {
      for (final track in tracks)
        if (dates[track.id] case final date? when date.isBefore(track.addedAt))
          track.id: date,
    };
    if (redated.isNotEmpty) {
      _library.saveAll([
        for (final MapEntry(:key, :value) in redated.entries)
          if (_library.track(key) case final track?)
            track.copyWith(addedAt: value),
      ]);
    }

    // Every track in the import, not only the new ones: a song already in the
    // library that turns up in Liked Songs is liked, whenever it arrived.
    //
    // [tracks] runs parallel to [incoming] — one entry per source, whether it
    // was created or recognised — which is what lets a per-row heart be turned
    // back into the id of the row it ended up as.
    final starred = [
      for (var i = 0; i < incoming.length; i++)
        if (star || starSourceIds.contains(incoming[i].ref.id)) tracks[i].id,
    ];
    if (starred.isNotEmpty) {
      _library.setFavorites(starred, favorite: true);
    }

    if (addToPlaylistId != null) {
      _library.addToPlaylist(
        addToPlaylistId,
        [for (final track in tracks) track.id],
      );
    }

    Playlist? playlist;
    // A search used to be excluded here, so the "Create a playlist" switch was
    // offered for a multi-result import, left on, and then quietly ignored.
    // The switch is the user saying what they want; nothing about the results
    // having come from a search box makes that request less valid.
    final shouldCreatePlaylist = createPlaylist && tracks.length > 1;

    // A Spotify playlist imported again is the same playlist, whichever way it
    // came the first time.
    final again = createPlaylist && preview.origin == PlaylistOrigin.spotify
        ? _spotifyPlaylist(
            name: playlistName ?? preview.title,
            url: preview.sourceUrl,
            trackIds: {for (final track in tracks) track.id},
          )
        : null;

    if (again != null) {
      playlist = _library.refreshPlaylist(
        again.id,
        [for (final track in tracks) track.id],
        dates: dates,
        reorder: ordered && only == null,
        sourceUrl: preview.sourceUrl,
      );
    } else if (shouldCreatePlaylist) {
      playlist = _library.createPlaylist(
        name: playlistName ?? preview.title,
        trackIds: [for (final track in tracks) track.id],
        addedDates: dates,
        origin: mode.usesChapters ? PlaylistOrigin.chapters : preview.origin,
        sourceUrl: preview.sourceUrl,
        description: preview.author,
        // The playlist's own thumbnail, which is what the lists of playlists
        // show. Cached in the background: an import must not wait on a picture.
        artworkUrl: preview.artworkUrl,
      );
      unawaited(_downloads.cachePlaylistArtwork(playlist));
    }

    var queued = 0;
    if (startDownloads) {
      final pending = tracks.where((track) => !track.isDownloaded).toList();
      _downloads.enqueueAll(pending, quality: quality);
      queued = pending.length;
    }

    // Cover art and lyrics used to be looked up only when a download finished,
    // which meant an imported playlist showed placeholder notes for as long as
    // its queue took — and forever for anything whose download failed or was
    // never started. The lookups are cheap, independent of the audio, and the
    // setting that turns them on says "as each track is added". Backgrounded:
    // an import must not wait on a catalogue. `enrichMissing` is the one that
    // consults the settings and skips what is already complete, so calling it
    // unconditionally costs nothing when the feature is off.
    //
    // Capped, though. The lookups are two network calls each and they run one
    // after another, so a thousand-track import would spend hours of catalogue
    // traffic competing with the very downloads it just queued — and every
    // track that downloads is enriched on arrival anyway. The cap covers what
    // the user is about to look at; the rest is filled in as each file lands,
    // or by "find artwork and lyrics" over a selection.
    unawaited(
      _downloads
          .enrichMissing(tracks.take(_enrichmentBudget))
          .catchError((Object error) {
        log.debug(_tag, 'import enrichment skipped: $error');
        return 0;
      }),
    );

    log.info(
      _tag,
      'imported ${tracks.length - skipped} new, $skipped existing, '
      '$queued queued',
    );

    return ImportResult(
      added: tracks.length - skipped,
      skipped: skipped,
      queued: queued,
      starred: starred.length,
      dated: dates.length,
      trackIds: [for (final track in tracks) track.id],
      playlist: playlist,
    );
  }

  /// The playlist here that [url] or, for one that never had an address,
  /// [name] was imported into before.
  ///
  /// The account-data export gives playlists no address, so one imported from
  /// it is known by its name alone. Of several by one name, the one holding
  /// most of the same songs; an empty overlap is a different playlist that
  /// happens to be called the same.
  Playlist? _spotifyPlaylist({
    required String name,
    required String? url,
    required Set<String> trackIds,
  }) {
    final imported = [
      for (final playlist in _library.playlists())
        if (!playlist.deleted && playlist.origin == PlaylistOrigin.spotify)
          playlist,
    ];
    final address = url ?? '';
    if (address.isNotEmpty) {
      for (final playlist in imported) {
        if (playlist.sourceUrl == address) return playlist;
      }
    }
    int shared(Playlist playlist) =>
        playlist.trackIds.where(trackIds.contains).length;
    final wanted = Ids.fold(name.trim());
    final named = [
      for (final playlist in imported)
        if (Ids.fold(playlist.name.trim()) == wanted &&
            (address.isEmpty || (playlist.sourceUrl ?? '').isEmpty) &&
            shared(playlist) > 0)
          playlist,
    ]..sort((a, b) => shared(b).compareTo(shared(a)));
    return named.firstOrNull;
  }

  // ------------------------------------------------- from the browser's button

  /// Imports what the browser extension's button sent: a link this app reads
  /// itself, a track list the extension read off the page, or Liked Songs.
  ///
  /// A playlist sent a second time gains what is new in it rather than
  /// becoming a second playlist.
  Future<ImportResult> importFromBrowser(
    Map<String, Object?> request, {
    required AudioQuality quality,
  }) async {
    if (request['liked'] == true) {
      return importLikedFromAccount(
        SpotifyLikedList.parseEntries(request['tracks']),
        quality: quality,
      );
    }

    final ImportPreview found;
    var isCollection = true;
    if (request['tracks'] == null) {
      final url = '${request['url'] ?? ''}';
      if (_sources.classify(url) != LinkKind.deezer) {
        throw ImportFailure.unrecognisedLink(input: url);
      }
      found = await _previewCollection(url, LinkKind.deezer);
    } else {
      final list = PageList.parse(request);
      isCollection = list.isCollection;
      found = ImportPreview(
        title: list.title,
        kind: list.kind,
        origin: list.origin,
        sourceUrl: list.url,
        author: list.author,
        artworkUrl: list.artworkUrl,
        tracks: list.tracks,
        alreadyInLibrary: _countExisting(list.tracks),
      );
    }

    final url = found.sourceUrl ?? '';
    // Spotify's are recognised, and brought up to date, by [commit].
    final existing = url.isEmpty || found.origin == PlaylistOrigin.spotify
        ? null
        : _library
            .playlists()
            .where((playlist) => !playlist.deleted && playlist.sourceUrl == url)
            .firstOrNull;
    return commit(
      found,
      quality: quality,
      createPlaylist: isCollection && existing == null,
      addToPlaylistId: existing?.id,
      ordered: request['sorted'] != true,
    );
  }

  // --------------------------------------------------------- spotify export

  /// Reads the zip, or the unpacked folder, that Spotify sends when a user
  /// asks for their account data.
  ///
  /// This is the route for an account whose playlists are private: the export
  /// has the lot, and needs no credentials and no login.
  ///
  /// It is not the best route for Liked Songs. The export lists them, but with
  /// no date on any of them and in an order unrelated to the library's, so the
  /// list can only arrive in an order nobody chose. [importLikedFromAccount]
  /// reads the same songs from the account itself, where the dates are.
  Future<SpotifyExport> readSpotifyExport(String path) =>
      SpotifyExportReader.read(path);

  /// Imports the chosen parts of [export].
  ///
  /// [playlists] is the subset to take, defaulting to all of them. Each one
  /// becomes a playlist here, named as it was named on Spotify.
  ///
  /// Liked Songs is not one of them. It is starred instead: XPlay has its own
  /// Liked Songs, whose membership is the set of starred tracks, and a star is
  /// the Spotify like carried over intact. Importing it as an ordinary playlist
  /// — which is what this used to do — produced a second, frozen copy that no
  /// star could add to and no unstar could take from.
  ///
  /// The order they arrive in is the file's, which is not the order they were
  /// liked in and is not recoverable from the export at all. Connecting the
  /// account and running [importLikedFromAccount] afterwards puts them right;
  /// it adds nothing, because these are the same songs.
  ///
  /// Nothing is downloaded during the read: an export is a track list, so the
  /// entries are matched to a real audio source by the download queue, one at
  /// a time, exactly as a pasted Spotify link is. That is what keeps importing
  /// a thousand liked songs a matter of seconds.
  ///
  /// [onProgress] is called before each part with the part's name and how many
  /// of [totalParts] have finished, so a long import can show where it is.
  Future<SpotifyImportResult> importSpotifyExport(
    SpotifyExport export, {
    required AudioQuality quality,
    List<SpotifyExportPlaylist>? playlists,
    bool includeLikedSongs = true,
    bool startDownloads = true,
    void Function(String name, int done, int total)? onProgress,
  }) async {
    final chosen = playlists ?? export.playlists;
    final liked = includeLikedSongs
        ? export.likedSongs
        : const <SpotifyExportTrack>[];

    final parts = <({String name, ImportResult result})>[];
    final total = chosen.length + (liked.isEmpty ? 0 : 1);
    var done = 0;

    for (final playlist in chosen) {
      onProgress?.call(playlist.name, done, total);
      if (playlist.tracks.isNotEmpty) {
        parts.add((
          name: playlist.name,
          result: await commit(
            _previewOf(
              playlist.name,
              playlist.tracks,
              description: playlist.description,
            ),
            quality: quality,
            createPlaylist: true,
            startDownloads: startDownloads,
            playlistName: playlist.name,
          ),
        ));
      }
      done++;
      // An export is read and committed synchronously against SQLite, and a
      // few thousand rows in one go would hold the frame for long enough to
      // freeze the progress bar that is meant to be reporting them.
      await Future<void>.delayed(Duration.zero);
    }

    if (liked.isNotEmpty) {
      onProgress?.call(Playlist.likedName, done, total);
      parts.add((
        name: Playlist.likedName,
        result: await commit(
          _previewOf(Playlist.likedName, liked),
          quality: quality,
          // No playlist is created: the stars put these in the app's own Liked
          // Songs, which is where they belong and which already exists.
          createPlaylist: false,
          star: true,
          startDownloads: startDownloads,
        ),
      ));
      done++;
    }

    onProgress?.call('', done, total);

    final result = SpotifyImportResult(parts: parts);
    log.info(_tag, 'spotify export: ${result.summary}');
    return result;
  }

  // ------------------------------------------------------ spotify account

  /// Imports Liked Songs from the signed-in Spotify account, in order.
  ///
  /// This is the only route that knows *when* each song was liked. The
  /// account-data export carries no dates at all and lists the tracks in an
  /// order with no relation to the library's — measured against the songs
  /// whose dates are known from playlists, the correlation is zero — so a
  /// library imported from the export can only be in an order nobody chose.
  /// Spotify's own endpoint reports each save with its timestamp, newest
  /// first, and that is what this writes.
  ///
  /// Everything else is the ordinary import: songs already in the library are
  /// recognised and starred where they are, new ones are added, and the audio
  /// is found per track at download time. So running this over a library that
  /// was imported from the export adds nothing — it only puts it in order.
  Future<ImportResult> importLikedFromAccount(
    List<SpotifySavedTrack> saved, {
    required AudioQuality quality,
    bool startDownloads = true,
  }) async {
    if (saved.isEmpty) {
      return const ImportResult(added: 0, skipped: 0, queued: 0);
    }

    // Newest first is how Spotify returns them and how Liked Songs reads, so
    // the order is used exactly as it arrives.
    final result = await commit(
      ImportPreview(
        title: Playlist.likedName,
        kind: LinkKind.spotifyPlaylist,
        origin: PlaylistOrigin.spotify,
        tracks: [for (final entry in saved) entry.dated],
        alreadyInLibrary: _countExisting([
          for (final entry in saved) entry.track,
        ]),
      ),
      quality: quality,
      createPlaylist: false,
      star: true,
      startDownloads: startDownloads,
    );

    final ids = result.trackIds;
    final dates = {
      for (var i = 0; i < saved.length; i++)
        if (saved[i].addedAt case final date?) ids[i]: date,
    };
    _library.setLikedOrder(ids, dates: dates);

    log.info(
      _tag,
      'liked songs from the account: ${result.summary}, ordered, '
      '${dates.length} of ${saved.length} dated',
    );
    return result;
  }

  /// Builds the preview one part of an export commits through.
  ///
  /// Duplicates are dropped here rather than left to [commit]. Commit already
  /// refuses to store the same source twice, but it adds the existing track to
  /// the playlist again each time it sees it — which for a playlist that lists
  /// a song twice means a playlist with the same row in it twice.
  ImportPreview _previewOf(
    String title,
    List<SpotifyExportTrack> entries, {
    String? description,
  }) {
    final seen = <String>{};
    final tracks = <SourceTrack>[
      for (final entry in entries)
        if (seen.add(entry.dedupeKey)) entry.toSourceTrack(),
    ];

    return ImportPreview(
      title: title,
      kind: LinkKind.spotifyPlaylist,
      origin: PlaylistOrigin.spotify,
      author: description,
      tracks: tracks,
      alreadyInLibrary: _countExisting(tracks),
    );
  }

  // ------------------------------------------------------------ local files

  /// Imports an audio file already on the device.
  ///
  /// [title] and [artist] override whatever the filename suggests, which is
  /// what makes importing a pile of badly named mp3s bearable.
  Future<Track> importLocalFile(
    String path, {
    String? title,
    String? artist,
    String? album,
  }) async {
    final file = File(path);
    if (!file.existsSync()) {
      throw StorageFailure.io(operation: 'read $path');
    }

    final extension =
        p.extension(path).replaceFirst('.', '').toLowerCase();
    const supported = {'mp3', 'm4a', 'aac', 'opus', 'ogg', 'oga', 'flac', 'wav', 'webm'};
    if (!supported.contains(extension)) {
      throw ImportFailure.unsupportedFile(extension: extension);
    }

    // Fall back to the filename, parsed the same way a video title is.
    final basename = p.basenameWithoutExtension(path);
    final parsed = TitleParser.parse(basename);

    final duration = await _probe.durationOf(path);
    final size = await file.length();

    final track = _library.create(
      title: title?.trim().isNotEmpty ?? false ? title!.trim() : parsed.title,
      artist:
          artist?.trim().isNotEmpty ?? false ? artist!.trim() : parsed.artist,
      additionalArtists: parsed.featuring,
      album: album,
      duration: duration,
      source: SourceRef.local,
      variant: parsed.variant,
    );

    // Copy into the library so it survives the original being moved.
    final relativePath =
        _library.storage.audioPathFor(track, extension);
    await _library.storage.writeBytes(relativePath, await file.readAsBytes());

    final stored = track.copyWith(
      audio: LocalAudio(
        relativePath: relativePath,
        codec: AudioCodec.fromName(extension),
        bitrateKbps: duration.inSeconds > 0
            ? (size * 8 / duration.inSeconds / 1000).round()
            : 0,
        sizeBytes: size,
        quality: AudioQuality.best,
        downloadedAt: DateTime.now().toUtc(),
      ),
    );
    _library.save(stored);
    log.info(_tag, 'imported local file ${p.basename(path)}');

    unawaited(_downloads.enrich(stored));
    return stored;
  }

  // -------------------------------------------------------------- variants

  /// Finds other versions of [track]: instrumental, slowed, remix and so on.
  ///
  /// Returns an empty list when nothing plausible comes back. It used to fall
  /// back to the raw search results, which meant the tab for a variant nobody
  /// had ever made filled up with unrelated songs by unrelated artists — a
  /// slowed edit of something else offered under "Sped up". Showing nothing is
  /// the honest answer, and the only one a user can act on.
  Future<List<SourceTrack>> findVariants(
    Track track,
    TrackVariant variant, {
    int limit = 12,
  }) async {
    final query = '${track.artist} ${track.title} ${variant.searchTerm}';
    // Every enabled source, not only the primary. Edits — slowed, sped up,
    // nightcore, remixes — are exactly what SoundCloud and Audius are full of
    // and what YouTube files under a hundred near-identical titles, so this is
    // the one list where asking more places changes the answer most.
    final results = await _searchEverywhere(
      query,
      primaryLimit: limit * 3,
      otherLimit: limit * 2,
    );

    return [
      for (final result in results)
        if (TrackMatcher.isPlausibleVariant(
          result,
          title: track.title,
          artist: track.artist,
          wanted: variant,
        ))
          result,
    ].take(limit).toList();
  }

  /// Every browsable variant at once, so the versions browser can offer an
  /// "All" tab.
  ///
  /// Eight tabs each holding one search is eight clicks and eight waits to
  /// find out that six of them are empty, which is the usual answer. Asked
  /// together they cost one wait, and a variant no source has simply
  /// contributes nothing.
  ///
  /// One variant failing must not take the rest with it: a source that refuses
  /// mid-sweep is common enough, and the seven answers that did arrive are
  /// still worth showing.
  Future<List<VariantCandidate>> findAllVariants(
    Track track, {
    int perVariant = 6,
  }) async {
    final batches = await Future.wait([
      for (final variant in TrackVariant.browsable)
        _variantsOrNothing(track, variant, perVariant),
    ]);

    // Deduplicated across variants: one upload can plausibly answer both
    // "slowed" and "nightcore", and listing it twice is not two options.
    final seen = <SourceRef>{};
    return [
      for (var i = 0; i < batches.length; i++)
        for (final candidate in batches[i])
          if (seen.add(candidate.ref))
            VariantCandidate(
              variant: TrackVariant.browsable[i],
              candidate: candidate,
            ),
    ];
  }

  Future<List<SourceTrack>> _variantsOrNothing(
    Track track,
    TrackVariant variant,
    int limit,
  ) async {
    try {
      return await findVariants(track, variant, limit: limit);
    } on XPlayFailure catch (failure) {
      log.info(_tag, 'no ${variant.label} results: ${failure.code}');
      return const [];
    }
  }

  /// Everything the audio sources offer for [track], best first.
  ///
  /// For the picker the download queue falls back to when it cannot choose by
  /// itself. Unfiltered on purpose: the whole reason it is being shown is that
  /// the automatic rules said no to everything.
  Future<SourceSearchResults> findSourcesFor(
    Track track, {
    int limit = 20,
  }) =>
      TrackMatcher.across(_sources.searchSources).rank(track, limit: limit);

  /// Adds a chosen variant, linked back to the original.
  Future<Track> addVariant(
    Track original,
    SourceTrack chosen,
    TrackVariant variant, {
    required AudioQuality quality,
  }) async {
    final existing = _library.trackBySource(chosen.ref);
    if (existing != null) return existing;

    final track = chosen
        .toTrack(id: Ids.uuid(), parentTrackId: original.id)
        .copyWith(variant: variant);
    _library.save(track);
    _downloads.enqueue(track, quality: quality, priority: 10);
    return track;
  }

  void close() => _probe.dispose();
}

/// One search result, with which variant it turned up under.
///
/// The "All" tab of the versions browser mixes eight searches into one list,
/// and adding a result to the library needs to know which of them it came from
/// — that is what the new entry is stored as.
@immutable
class VariantCandidate {
  const VariantCandidate({required this.variant, required this.candidate});

  final TrackVariant variant;
  final SourceTrack candidate;
}
