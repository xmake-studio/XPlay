import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:xplay_core/xplay_core.dart';

import 'core/app_log.dart';
import 'core/device_name.dart';
import 'core/ids.dart';
import 'data/db/app_database.dart';
import 'data/db/attempt_dao.dart';
import 'data/db/download_dao.dart';
import 'data/db/lyrics_dao.dart';
import 'data/db/playlist_dao.dart';
import 'data/db/track_dao.dart';
import 'data/repositories/library_repository.dart';
import 'data/settings/app_settings.dart';
import 'data/settings/settings_controller.dart';
import 'data/storage/library_relocator.dart';
import 'data/storage/media_store.dart';
import 'downloads/download_manager.dart';
import 'imports/browser_bridge.dart';
import 'imports/browser_extension_files.dart';
import 'imports/import_service.dart';
import 'playback/audio_engine.dart';
import 'playback/loudness_service.dart';
import 'playback/media_controls.dart';
import 'playback/media_controls_binder.dart';
import 'playback/media_kit_engine.dart';
import 'playback/player_controller.dart';
import 'sources/match_audit.dart';
import 'sources/source_registry.dart';
import 'sources/youtube_source.dart';
import 'sync/lan_sync.dart';
import 'sync/library_archive.dart';
import 'sync/sync_service.dart';

/// Everything the app needs, constructed once at startup.
///
/// Built eagerly in `main` rather than lazily through providers so that a
/// failure to open the database or the media folder happens before the first
/// frame, where it can be shown as a proper error screen instead of a red
/// widget somewhere deep in the tree.
class AppServices {
  AppServices._({
    required this.database,
    required this.storage,
    required this.settings,
    required this.library,
    required this.engine,
    required this.player,
    required this.downloads,
    required this.mediaControls,
    required this.loudness,
    required this.matchAudit,
    required this.sources,
    required this.downloadManager,
    required this.imports,
    required this.bridge,
    required this.sync,
    required this.archive,
    required this.lanSync,
    required this.relocator,
  });

  /// Assembles a container from parts a test already built.
  ///
  /// The widget layer reaches almost everything through this object, so
  /// without a seam here a screen test would have to override a provider per
  /// service and would still miss the ones a screen reads directly.
  @visibleForTesting
  factory AppServices.forTesting({
    required AppDatabase database,
    required MediaStore storage,
    required SettingsController settings,
    required LibraryRepository library,
    required AudioEngine engine,
    required PlayerController player,
    required DownloadDao downloads,
    required SourceRegistry sources,
    required DownloadManager downloadManager,
    required ImportService imports,
    required SyncService sync,
    MediaControlsBinder? mediaControls,
    BrowserBridge? bridge,
    LanSyncService? lanSync,
  }) {
    // The same wiring `boot` does, because a screen test that imports an
    // archive is testing exactly the path this callback completes.
    final archive = LibraryArchive(
      database: database,
      // Built here rather than taken as arguments: the DAOs hold no state of
      // their own, so a fresh pair reads and writes exactly the rows the rest
      // of the test is looking at.
      tracks: TrackDao(database),
      playlists: PlaylistDao(database),
      settings: settings,
    )..onTracksArrived = downloadManager.queueMissing;
    sync.onTracksArrived = downloadManager.queueMissing;

    return AppServices._(
      database: database,
      storage: storage,
      settings: settings,
      library: library,
      engine: engine,
      player: player,
      downloads: downloads,
      mediaControls: mediaControls ??
          MediaControlsBinder(
            player: player,
            library: library,
            controls: const NoopMediaControls(),
          ),
      // Costs nothing until something asks it to scan: the decoder behind it
      // is built on first use, and a test that never measures never makes one.
      loudness: LoudnessService(library: library),
      matchAudit: MatchAudit(library: library, sources: sources),
      sources: sources,
      downloadManager: downloadManager,
      imports: imports,
      // Not started: a test that never asks for the bridge must not open a
      // socket, and one that does starts it itself.
      bridge: bridge ??
          BrowserBridge(
            library: library,
            downloads: downloadManager,
            settings: settings,
            imports: imports,
          ),
      sync: sync,
      archive: archive,
      // Built but not started: a screen test must not open sockets by
      // accident. A test that wants LAN sync injects its own instance, with
      // discovery pointed at loopback.
      lanSync: lanSync ??
          LanSyncService(
            database: database,
            tracks: TrackDao(database),
            playlists: PlaylistDao(database),
            settings: settings,
          ),
      relocator: LibraryRelocator(
        storage: storage,
        settings: settings,
        player: player,
        downloads: downloadManager,
      ),
    );
  }

  final AppDatabase database;
  final MediaStore storage;
  final SettingsController settings;
  final LibraryRepository library;
  final AudioEngine engine;
  final PlayerController player;
  final DownloadDao downloads;

  /// Bridge to the OS media controls: SMTC on Windows, the notification on
  /// Android.
  final MediaControlsBinder mediaControls;

  /// Measures how loud each downloaded file is, for the loudness match.
  final LoudnessService loudness;

  /// Checks whether downloaded recordings are the songs they claim to be.
  final MatchAudit matchAudit;

  /// Every external provider XPlay can reach.
  final SourceRegistry sources;

  final DownloadManager downloadManager;
  final ImportService imports;

  /// Loopback endpoint the browser extension hands finished audio to.
  final BrowserBridge bridge;

  /// Talks to the self-hosted server. Metadata only; audio never leaves the
  /// device.
  final SyncService sync;

  /// The same library in a zip, for syncing by hand between two devices that
  /// share no server.
  final LibraryArchive archive;

  /// Keeps the library in step with other XPlay instances on the local
  /// network, without a server in between. Metadata only; audio never crosses
  /// the wire.
  final LanSyncService lanSync;

  /// Moves the library folder to another place on disk.
  final LibraryRelocator relocator;

  static const String _tag = 'boot';

  /// Boots every service in dependency order.
  ///
  /// Throws [XPlayFailure] on anything the user could plausibly fix, so the
  /// caller can render a readable startup error.
  /// [platformMediaControls] is supplied by `main` on Android, where the media
  /// session has to be created before the app starts. Other platforms leave it
  /// null and the binder picks its own implementation.
  static Future<AppServices> boot({MediaControls? platformMediaControls}) async {
    final stopwatch = Stopwatch()..start();

    // The database has to come first: settings live in it, and settings say
    // where the media root is.
    final storageRootProbe = await MediaStore.open();
    final databasePath = p.join(storageRootProbe.root.path, 'library.db');
    log.info(_tag, 'database: $databasePath');

    final database = AppDatabase.open(databasePath);
    final settingsStore = SettingsStore(database);
    final settings = SettingsController(settingsStore);

    // Applied here rather than in the settings screen, and re-applied on every
    // change, so a release build that is asked for debug lines starts
    // producing them from boot rather than from whenever the screen was last
    // opened. Boot is where several of the interesting lines are.
    void syncLogLevel() {
      log.minimumLevel = settings.value.verboseLogging
          ? LogLevel.debug
          : (kReleaseMode ? LogLevel.info : LogLevel.debug);
    }

    syncLogLevel();
    settings.addListener(syncLogLevel);

    // Re-open the store if the user has pointed the library somewhere else.
    final override = settings.value.mediaRootOverride;
    final storage = override == null
        ? storageRootProbe
        : await MediaStore.open(overrideRoot: override);

    final tracks = TrackDao(database);
    final playlists = PlaylistDao(database);
    final lyrics = LyricsDao(database);
    final downloads = DownloadDao(database);

    final library = LibraryRepository(
      database: database,
      tracks: tracks,
      playlists: playlists,
      lyrics: lyrics,
      storage: storage,
    );

    final engine = MediaKitEngine();
    await engine.initialize();

    // Downloads are built before the player so that pressing play on a track
    // that was never downloaded can queue it, rather than just complaining.
    final sources = SourceRegistry(settings: settings.value);
    // Deliberately not awaited. Finding yt-dlp means running it, and the first
    // frame must not wait on a source most installs do not have — see
    // [SourceRegistry.discoverYtDlp]. It joins the registry a moment later, or
    // never, and nothing above has to know which.
    unawaited(sources.discoverYtDlp());
    final downloadManager = DownloadManager(
      dao: downloads,
      library: library,
      sources: sources,
      settings: settings,
      attempts: SourceAttemptDao(database),
    );

    final player = PlayerController(
      engine: engine,
      library: library,
      settings: settings,
      onNeedsDownload: (track) =>
          downloadManager.enqueue(track, priority: 100),
    );
    await player.restoreSettings();

    // Closed here rather than in either constructor, because the two need each
    // other: the queue must exist before the player so play-an-undownloaded-
    // track can fetch it, and the player must exist before the queue can hand
    // back the file it is holding open.
    downloadManager
      ..onAudioReplacing = player.releaseForReplacement
      ..onAudioReplaced =
          (trackId) => unawaited(player.resumeReplacedTrack(trackId));

    final mediaControls = MediaControlsBinder(
      player: player,
      library: library,
      controls: platformMediaControls,
    );
    await mediaControls.start();
    final loudness = LoudnessService(library: library);
    final matchAudit = MatchAudit(library: library, sources: sources);
    final imports = ImportService(
      library: library,
      sources: sources,
      downloads: downloadManager,
    );
    // A token is minted once and then kept: the extension holds a copy, and
    // regenerating it on every launch would unpair the browser every time the
    // app restarted.
    if (settings.value.browserBridgeToken == null) {
      settings
        ..update((current) => current.copyWith(browserBridgeToken: Ids.token(32)))
        ..flush();
    }
    final bridge = BrowserBridge(
      library: library,
      downloads: downloadManager,
      settings: settings,
      imports: imports,
    );
    // The queue's way past an address YouTube refuses: the user's browser.
    downloadManager.browserFetcher = bridge;
    // And the same for finding the video in the first place.
    if (sources.audio case final YoutubeSource youtube) {
      youtube.browser = bridge;
    }
    sources.playbackSessions.suppressMint = () => bridge.available;
    // Deliberately not awaited into the critical path beyond the bind itself:
    // it never throws, and a port already taken must not delay the first frame.
    await bridge.sync();
    // An extension the user installed earlier picks up a newer copy the next
    // time the browser starts.
    unawaited(BrowserExtensionFiles.refresh());

    final sync = SyncService(
      database: database,
      tracks: tracks,
      playlists: playlists,
      settings: settings,
    );
    final archive = LibraryArchive(
      database: database,
      tracks: tracks,
      playlists: playlists,
      settings: settings,
    );
    final lanSync = LanSyncService(
      database: database,
      tracks: tracks,
      playlists: playlists,
      settings: settings,
      storage: storage,
    );

    // Neither a pull nor an archive carries audio, so both hand the queue the
    // songs they brought in. Without this the whole point of syncing a second
    // device was undone by hand: the library filled up with rows that had no
    // file and nothing was going to fetch one.
    sync.onTracksArrived = downloadManager.queueMissing;
    archive.onTracksArrived = downloadManager.queueMissing;
    lanSync.onTracksArrived = downloadManager.queueMissing;

    // Announces on the LAN and answers peers. Not on the critical path past
    // this point: a taken port or a refused bind is logged and LAN sync simply
    // stays off, never a reason the app fails to open.
    lanSync.start();
    if (settings.value.deviceName == defaultDeviceName) {
      unawaited(
        detectDeviceName().then(
          (name) => settings.update((s) => s.copyWith(deviceName: name)),
        ),
      );
    }

    // Startup housekeeping. None of it is allowed to prevent the app opening,
    // so failures are logged and swallowed.
    try {
      library.tidy();
      final recovered = downloads.recoverInterrupted();
      if (recovered > 0) {
        log.info(_tag, 're-queued $recovered interrupted download(s)');
      }
      await storage.cleanPartials();
      // After tidy, so a row purged a moment ago has already given up its
      // file, and before the queue starts, so nothing is mid-write.
      await library.sweepOrphanedAudio();

      // Everything in the library that has no audio and no queue row of its
      // own gets one. Rows arrive silent by every route that is not a download
      // — an archive merge, a sync pull, an import whose queue was cleared —
      // and until now the only thing that ever noticed was the user. One real
      // library shows what that came to: an archive merge brought in 1240
      // tracks, queued none of them, and seventy-six were still sitting there
      // unplayable several sessions later, with nothing in the queue to say so.
      //
      // [DownloadManager.queueMissing] is the careful half of this: a track
      // that already has a row — failed, cancelled, anything — is left exactly
      // as it is, so this can run on every launch without ever overruling a
      // decision the user made or retrying a track no source has.
      final missing = downloadManager.queueMissing(library.idsMissingAudio());
      if (missing > 0) {
        log.info(_tag, 'queued $missing track(s) with no audio yet');
      }

      // Start the queue. Recovering the rows only put them back in a state the
      // runner is *allowed* to pick up — nothing asked it to, and the runner
      // only looks when something happens. So a library with six hundred
      // tracks still to fetch opened to a full queue that sat there until the
      // user pressed something, which is not what "resumes on restart" is
      // supposed to mean.
      final waiting = downloads.summary().remaining;
      if (waiting > 0) {
        log.info(_tag, 'resuming $waiting queued download(s)');
        unawaited(downloadManager.pump());
      }
    } catch (error, stackTrace) {
      log.error(_tag, 'startup housekeeping failed', error, stackTrace);
    }

    log.info(_tag, 'booted in ${stopwatch.elapsedMilliseconds} ms');

    return AppServices._(
      database: database,
      storage: storage,
      settings: settings,
      library: library,
      engine: engine,
      player: player,
      downloads: downloads,
      mediaControls: mediaControls,
      loudness: loudness,
      matchAudit: matchAudit,
      sources: sources,
      downloadManager: downloadManager,
      imports: imports,
      bridge: bridge,
      sync: sync,
      archive: archive,
      lanSync: lanSync,
      relocator: LibraryRelocator(
        storage: storage,
        settings: settings,
        player: player,
        downloads: downloadManager,
      ),
    );
  }

  /// Releases everything, in reverse order of construction.
  Future<void> shutdown() async {
    log.info(_tag, 'shutting down');
    settings.flush();
    relocator.dispose();
    await mediaControls.stop();
    lanSync.dispose();
    sync.dispose();
    bridge.dispose();
    imports.close();
    matchAudit.dispose();
    downloadManager.dispose();
    sources.close();
    player.dispose();
    await engine.dispose();
    settings.dispose();
    database.close();
  }
}
