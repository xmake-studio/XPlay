import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/app_services.dart';
import 'package:xplay/core/app_log.dart';
import 'package:xplay/core/ids.dart';
import 'package:xplay/data/db/app_database.dart';
import 'package:xplay/data/db/attempt_dao.dart';
import 'package:xplay/data/db/download_dao.dart';
import 'package:xplay/data/db/lyrics_dao.dart';
import 'package:xplay/data/db/playlist_dao.dart';
import 'package:xplay/data/db/track_dao.dart';
import 'package:xplay/data/repositories/library_repository.dart';
import 'package:xplay/data/settings/app_settings.dart';
import 'package:xplay/data/settings/settings_controller.dart';
import 'package:xplay/data/storage/media_store.dart';
import 'package:xplay/domain/download_job.dart';
import 'package:xplay/downloads/download_manager.dart';
import 'package:xplay/downloads/file_downloader.dart';
import 'package:xplay/downloads/rate_governor.dart';
import 'package:xplay/imports/import_service.dart';
import 'package:xplay/playback/player_controller.dart';
import 'package:xplay/sources/source_registry.dart';
import 'package:xplay/sources/track_source.dart';
import 'package:xplay/sync/lan_sync.dart';
import 'package:xplay/sync/sync_service.dart';
import 'package:xplay_core/xplay_core.dart';

import 'fakes.dart';

/// A whole app's worth of services, wired to an in-memory database, a throwaway
/// media root and fake providers.
///
/// Built as one object rather than a pile of setUp variables so a test reads as
/// a sequence of user actions against a real stack: real SQLite, real
/// repository, real queue runner. Only the network and the audio backend are
/// faked, which is exactly where the seams belong.
class TestEnv {
  TestEnv._({
    required this.database,
    required this.storage,
    required this.tempRoot,
    required this.tracks,
    required this.playlists,
    required this.lyricsDao,
    required this.downloadDao,
    required this.library,
    required this.settings,
    required this.sources,
    required this.audio,
    required this.lyrics,
    required this.metadata,
    required this.spotify,
    required this.fallback,
    required this.downloader,
    required this.downloads,
    required this.artwork,
  });

  final AppDatabase database;
  final MediaStore storage;
  final Directory tempRoot;
  final TrackDao tracks;
  final PlaylistDao playlists;
  final LyricsDao lyricsDao;
  final DownloadDao downloadDao;
  final LibraryRepository library;
  final SettingsController settings;
  final SourceRegistry sources;
  final FakeAudioSource audio;
  final FakeLyricsSource lyrics;
  final FakeMetadataSource metadata;
  final FakeCollectionSource spotify;

  /// The second audio source, standing in for SoundCloud.
  final FakeAudioSource fallback;

  final FileDownloader downloader;
  final DownloadManager downloads;

  /// Serves cover images to the download queue, so a test can prove the file
  /// lands on disk without a network round trip.
  final FakeArtworkServer artwork;

  FakeAudioEngine? _engine;
  PlayerController? _player;
  AppServices? _services;
  SyncService? _sync;
  LanSyncService? _lanSync;
  ImportService? _imports;

  /// The service container the widget layer reads everything through.
  ///
  /// Built lazily and cached, so a widget test and the assertions around it
  /// are looking at the same objects.
  AppServices get services => _services ??= AppServices.forTesting(
        database: database,
        storage: storage,
        settings: settings,
        library: library,
        engine: engine,
        player: player,
        downloads: downloadDao,
        sources: sources,
        downloadManager: downloads,
        imports: imports,
        sync: sync,
        lanSync: lanSync,
      );

  SyncService get sync => _sync ??= SyncService(
        database: database,
        tracks: tracks,
        playlists: playlists,
        settings: settings,
      );

  /// LAN sync, built lazily and never started by the getter alone, so a widget
  /// test that never asks for it opens no sockets. A test that wants real LAN
  /// exchange injects its own instance with discovery pointed at loopback — see
  /// test/lan_sync_test.dart.
  /// Makes the app under test use [service], which its owner disposes.
  void useLanSync(LanSyncService service) => _injectedLanSync = service;
  LanSyncService? _injectedLanSync;

  LanSyncService get lanSync => _injectedLanSync ?? _ownLanSync;

  LanSyncService get _ownLanSync => _lanSync ??= LanSyncService(
        database: database,
        tracks: tracks,
        playlists: playlists,
        settings: settings,
      );

  /// The player, built lazily so tests that never touch playback pay nothing.
  PlayerController get player => _player ??= PlayerController(
        engine: engine,
        library: library,
        settings: settings,
        onNeedsDownload: (track) => downloads.enqueue(track, priority: 100),
      );

  FakeAudioEngine get engine => _engine ??= FakeAudioEngine();

  /// Reads durations without a decoder, so local-file imports are testable.
  final FakeAudioProbe probe = FakeAudioProbe();

  ImportService get imports => _imports ??= ImportService(
        library: library,
        sources: sources,
        downloads: downloads,
        probe: probe,
      );

  /// Builds the stack.
  ///
  /// The byte-level downloader is the *real* one by default: it writes to a
  /// real `.part` file under [tempRoot] and commits it through the real
  /// [MediaStore], so a download test proves the file actually lands on disk.
  /// Pass [downloader] to force write failures.
  static Future<TestEnv> create({
    AudioQuality downloadQuality = AudioQuality.high,
    int maxConcurrentDownloads = 3,
    bool autoFetchArtwork = false,
    bool autoFetchLyrics = false,
    FileDownloader? downloader,
    Duration retryDelay = const Duration(milliseconds: 5),
    Duration requeueDelay = const Duration(milliseconds: 5),
    List<Duration> cooldownSteps = const [
      Duration(milliseconds: 10),
      Duration(milliseconds: 20),
    ],
    // Far longer than any test runs, so the sweep only exists for the tests
    // that ask for it. One firing mid-test would requeue a failure another
    // test is in the middle of asserting on.
    Duration recoverySweep = const Duration(hours: 1),
    AudioSource? liveAudio,
    RateGovernor? governor,
    BulkPace bulkPace = BulkPace.unlimited,
  }) async {
    // Tests are noisy enough without every DAO write printing a line.
    log.minimumLevel = LogLevel.error;

    final tempRoot = await Directory.systemTemp.createTemp('xplay_test_');
    final storage = await MediaStore.open(overrideRoot: tempRoot.path);
    final database = AppDatabase.openInMemory();

    final settingsStore = SettingsStore(database);
    settingsStore.save(
      AppSettings(
        deviceId: 'test-device',
        downloadQuality: downloadQuality,
        maxConcurrentDownloads: maxConcurrentDownloads,
        autoFetchArtwork: autoFetchArtwork,
        autoFetchLyrics: autoFetchLyrics,
        // Unpaced unless a test asks otherwise. Pacing is a property of the
        // real queue that is measured in seconds per request, and switching it
        // on everywhere would add a minute and a half to a suite that is
        // testing what the queue does, not how patiently it does it.
        bulkPace: bulkPace,
      ),
    );
    final settings = SettingsController(settingsStore);

    final tracks = TrackDao(database);
    final playlists = PlaylistDao(database);
    final lyricsDao = LyricsDao(database);
    final downloadDao = DownloadDao(database);

    final library = LibraryRepository(
      database: database,
      tracks: tracks,
      playlists: playlists,
      lyrics: lyricsDao,
      storage: storage,
    );

    final audio = FakeAudioSource();
    final lyrics = FakeLyricsSource();
    final metadata = FakeMetadataSource();
    final spotify = FakeCollectionSource();
    // Registered but empty unless a test fills it in, so the fallback path is
    // exercised only where a test means to.
    final fallback = FakeAudioSource(key: 'soundcloud');
    final sources = SourceRegistry.of(
      // The live suite swaps in the real provider here; everything else in the
      // stack stays exactly as the offline tests build it.
      audio: liveAudio ?? audio,
      fallbacks: [fallback],
      spotify: spotify,
      lyrics: lyrics,
      metadata: metadata,
    );

    final transfer = downloader ?? FileDownloader();
    final artwork = FakeArtworkServer();
    final downloads = DownloadManager(
      dao: downloadDao,
      library: library,
      sources: sources,
      settings: settings,
      // Real, so the memo is exercised by every test that runs the queue
      // rather than only by the ones written for it.
      attempts: SourceAttemptDao(database),
      downloader: transfer,
      retryDelay: (attempts) => retryDelay * attempts,
      requeueDelay: requeueDelay,
      // The real ladder starts at half a minute, which is right in the app and
      // unusable in a test.
      cooldownSteps: cooldownSteps,
      // Same reasoning as the ladder: the real spacing is a second and a half
      // and climbing, which is correct in the app and unusable here.
      governor: governor ??
          RateGovernor(
            initialSpacing: Duration.zero,
            minSpacing: Duration.zero,
            maxSpacing: const Duration(milliseconds: 20),
            relaxStep: Duration.zero,
          ),
      recoverySweep: recoverySweep,
      artworkClient: artwork.client,
    );

    return TestEnv._(
      database: database,
      storage: storage,
      tempRoot: tempRoot,
      tracks: tracks,
      playlists: playlists,
      lyricsDao: lyricsDao,
      downloadDao: downloadDao,
      library: library,
      settings: settings,
      sources: sources,
      audio: audio,
      lyrics: lyrics,
      metadata: metadata,
      spotify: spotify,
      fallback: fallback,
      downloader: transfer,
      downloads: downloads,
      artwork: artwork,
    );
  }

  // ---- fixtures -----------------------------------------------------------

  /// Adds a track to the library and returns it.
  Track addTrack({
    String? id,
    String title = 'Song',
    String artist = 'Artist',
    List<String> additionalArtists = const [],
    String? album,
    Duration duration = const Duration(minutes: 3),
    SourceRef? source,
    bool downloaded = false,
    bool favorite = false,
    int playCount = 0,
    DateTime? addedAt,
    DateTime? lastPlayedAt,
    Set<String> genres = const {},
    Set<String> moods = const {},
    TrackVariant variant = TrackVariant.original,
    int? trackNumber,
    String? relativePath,
    Duration? clipStart,
    Duration? clipEnd,
  }) {
    final now = addedAt ?? DateTime.now().toUtc();
    final trackId = id ?? Ids.uuid();
    final track = Track(
      id: trackId,
      title: title,
      artist: artist,
      additionalArtists: additionalArtists,
      album: album,
      duration: duration,
      source: source ?? SourceRef(provider: 'youtube', id: trackId),
      favorite: favorite,
      playCount: playCount,
      lastPlayedAt: lastPlayedAt,
      genres: genres,
      moods: moods,
      variant: variant,
      trackNumber: trackNumber,
      addedAt: now,
      updatedAt: now,
      audio: downloaded
          ? LocalAudio(
              relativePath: relativePath ?? 'audio/A/$trackId.opus',
              codec: AudioCodec.opus,
              bitrateKbps: 160,
              sizeBytes: 1024,
              quality: AudioQuality.high,
              downloadedAt: now,
              clipStart: clipStart,
              clipEnd: clipEnd,
            )
          : null,
    );
    library.save(track);
    if (downloaded) writeAudioFile(track);
    return track;
  }

  /// Puts a real (tiny) file where a downloaded track claims its audio lives,
  /// so `LibraryRepository.audioPath` finds it.
  void writeAudioFile(Track track) {
    final audio = track.audio;
    if (audio == null) return;
    final file = File(storage.absolutePath(audio.relativePath));
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(List<int>.filled(1024, 7));
  }

  /// Registers a downloadable stream for [baseId].
  void offerStream(
    String baseId, {
    int bitrateKbps = 160,
    int sizeBytes = 1024,
    String container = 'webm',
    AudioCodec codec = AudioCodec.opus,
    FakeAudioSource? from,
    bool isSizeExact = true,
  }) {
    (from ?? audio).streams[baseId] = [
      StreamCandidate(
        url: 'https://example.invalid/$baseId',
        codec: codec,
        bitrateKbps: bitrateKbps,
        sizeBytes: sizeBytes,
        container: container,
        providerTag: '251',
        isSizeExact: isSizeExact,
      ),
    ];
  }

  /// Pumps the event loop until [condition] holds, or fails the test.
  ///
  /// The queue runner is deliberately asynchronous, so tests have to wait for
  /// it rather than assert immediately. A polling helper keeps that from
  /// turning every test into a pile of `pump` calls.
  Future<void> waitFor(
    bool Function() condition, {
    String describe = 'condition',
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('Timed out waiting for $describe');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<void> waitForIdle({Duration timeout = const Duration(seconds: 5)}) =>
      waitFor(
        () => downloads.activeCount == 0 && downloads.summary.remaining == 0,
        describe: 'the download queue to drain',
        timeout: timeout,
      );

  /// Writes a queued job straight to the database, without waking the runner.
  ///
  /// Widget tests need a queue with something in it, but not a transfer in
  /// flight: real byte-shifting cannot complete inside `testWidgets`, and a
  /// half-finished one leaves timers pending past the end of the test. This
  /// gives the downloads screen exactly the rows it renders from.
  DownloadJob seedQueuedJob(
    Track track, {
    DownloadState state = DownloadState.queued,
    StoredFailure? failure,
    int bytesTotal = 0,
    int bytesDone = 0,
  }) {
    final now = DateTime.now().toUtc();
    final job = DownloadJob(
      id: Ids.uuid(),
      trackId: track.id,
      quality: settings.value.downloadQuality,
      state: state,
      failure: failure,
      bytesTotal: bytesTotal,
      bytesDone: bytesDone,
      createdAt: now,
      updatedAt: now,
    );
    downloadDao.enqueue(job);
    return job;
  }

  DownloadState? stateOf(String trackId) => downloadDao.byTrack(trackId)?.state;

  DownloadJob? jobFor(String trackId) => downloadDao.byTrack(trackId);

  Future<void> dispose() async {
    // Stop the runner before the database goes away, or an in-flight pump
    // queries a closed handle and fails a test that had already passed.
    downloads.pause();
    downloads.dispose();
    _sync?.dispose();
    _lanSync?.dispose();
    _imports?.close();
    _player?.dispose();
    await _engine?.dispose();
    settings.dispose();
    database.close();
    if (tempRoot.existsSync()) {
      try {
        tempRoot.deleteSync(recursive: true);
      } on FileSystemException {
        // Windows sometimes still holds a handle; the temp dir is disposable.
      }
    }
  }
}

/// Builds a [TestEnv] in `setUp` and registers its teardown.
///
/// Widget tests must use this rather than building the environment inside the
/// test body: `testWidgets` runs its body in a fake-async zone where real file
/// I/O never completes, so opening the media root there hangs forever. `setUp`
/// runs in the ordinary zone, where it works.
/// Call at the top of a group; read the result through [testEnv].
void setUpTestEnv({
  AudioQuality downloadQuality = AudioQuality.high,
  int maxConcurrentDownloads = 3,
  bool autoFetchArtwork = false,
  bool autoFetchLyrics = false,
}) {
  setUp(() async {
    _current = await newTestEnv(
      downloadQuality: downloadQuality,
      maxConcurrentDownloads: maxConcurrentDownloads,
      autoFetchArtwork: autoFetchArtwork,
      autoFetchLyrics: autoFetchLyrics,
    );
  });
  tearDown(() => _current = null);
}

TestEnv? _current;

/// The environment built by the enclosing [setUpTestEnv].
TestEnv get testEnv =>
    _current ?? (throw StateError('call setUpTestEnv() in the enclosing group'));

/// Builds a [TestEnv] and registers its teardown with the running test.
///
/// Every test owns its own stack: the queue runner is asynchronous, and a
/// shared instance left running past the end of a test goes on querying a
/// database the next test has already closed.
Future<TestEnv> newTestEnv({
  AudioQuality downloadQuality = AudioQuality.high,
  int maxConcurrentDownloads = 3,
  bool autoFetchArtwork = false,
  bool autoFetchLyrics = false,
  FileDownloader? downloader,
  Duration retryDelay = const Duration(milliseconds: 5),
  Duration requeueDelay = const Duration(milliseconds: 5),
  List<Duration> cooldownSteps = const [
    Duration(milliseconds: 10),
    Duration(milliseconds: 20),
  ],
  Duration recoverySweep = const Duration(hours: 1),
  AudioSource? liveAudio,
  RateGovernor? governor,
  BulkPace bulkPace = BulkPace.unlimited,
}) async {
  final env = await TestEnv.create(
    governor: governor,
    bulkPace: bulkPace,
    downloadQuality: downloadQuality,
    maxConcurrentDownloads: maxConcurrentDownloads,
    autoFetchArtwork: autoFetchArtwork,
    autoFetchLyrics: autoFetchLyrics,
    downloader: downloader,
    retryDelay: retryDelay,
    requeueDelay: requeueDelay,
    cooldownSteps: cooldownSteps,
    recoverySweep: recoverySweep,
    liveAudio: liveAudio,
  );
  addTearDown(env.dispose);
  return env;
}
