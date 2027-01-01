import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import 'app_services.dart';
import 'data/repositories/library_repository.dart';
import 'data/settings/app_settings.dart';
import 'data/settings/settings_controller.dart';
import 'data/storage/library_relocator.dart';
import 'downloads/download_manager.dart';
import 'imports/browser_bridge.dart';
import 'imports/import_service.dart';
import 'imports/spotify_account_service.dart';
import 'playback/loudness_service.dart';
import 'playback/player_controller.dart';
import 'sources/match_audit.dart';
import 'sources/source_registry.dart';
import 'sync/lan_sync.dart';
import 'sync/library_archive.dart';
import 'sync/sync_service.dart';
import 'update/app_updater.dart';

/// Keeps the app up to date. Overridden in `main`; a test gets one that does
/// nothing.
final appUpdaterProvider =
    ChangeNotifierProvider<AppUpdater>((ref) => AppUpdater.unavailable());

/// The service container. Overridden in `main` with the booted instance.
///
/// Reading it without that override is a programming error, hence the throw:
/// it fails loudly at the first read rather than handing out a half-built app.
final servicesProvider = Provider<AppServices>(
  (ref) => throw StateError(
    'servicesProvider was read before AppServices.boot() supplied it. '
    'Override it in the root ProviderScope.',
  ),
);

final libraryProvider = Provider<LibraryRepository>(
  (ref) => ref.watch(servicesProvider).library,
);

final playerProvider = ChangeNotifierProvider<PlayerController>(
  (ref) => ref.watch(servicesProvider).player,
);

final loudnessProvider = Provider<LoudnessService>(
  (ref) => ref.watch(servicesProvider).loudness,
);

/// Checks whether downloaded recordings are the songs they claim to be.
final matchAuditProvider = Provider<MatchAudit>(
  (ref) => ref.watch(servicesProvider).matchAudit,
);

final settingsControllerProvider = ChangeNotifierProvider<SettingsController>(
  (ref) => ref.watch(servicesProvider).settings,
);

/// Current settings value, so widgets can watch settings without watching the
/// controller's every notification.
final settingsProvider = Provider<AppSettings>(
  (ref) => ref.watch(settingsControllerProvider).value,
);

/// How wide the playlists rail is, as the user has dragged it.
///
/// Narrowed out of [settingsProvider] on purpose: settings change on every
/// frame of a volume drag, and the sidebar has no business rebuilding for that.
final railWidthProvider = Provider<double>(
  (ref) => ref.watch(settingsProvider.select((settings) => settings.railWidth)),
);

/// Bumped after any write to the library.
///
/// The library is a synchronous SQLite database rather than a stream, so this
/// is what tells dependent providers to re-query. Explicit invalidation beats
/// a reactive query layer here: it is one integer, it is obvious in a stack
/// trace, and it costs nothing when nothing changes.
final libraryRevisionProvider = StateProvider<int>((ref) => 0);

/// Call after any mutation so the visible lists refresh.
void invalidateLibrary(Ref ref) =>
    ref.read(libraryRevisionProvider.notifier).state++;

/// Same, from a widget.
void invalidateLibraryFrom(WidgetRef ref) =>
    ref.read(libraryRevisionProvider.notifier).state++;

/// Everything that means "the library may have changed since you last read it".
///
/// Two things can change it, and only one of them announces itself. Widgets
/// call [invalidateLibrary] after a write; the download queue cannot, because
/// it runs below the widget layer and has no `ref` — so it writes the finished
/// file straight into the database and nothing above notices. The library then
/// goes on handing out the copies it read before the file existed, which is how
/// a track whose row said *Done* was still reported as never downloaded when it
/// was played, and quietly queued all over again.
///
/// Recomputed on every download notification, which is several times a second
/// during a transfer, but the value only *changes* when a track gains a file
/// or gains cover art, a genre or lyrics. Dependents therefore re-query when
/// something moved and not otherwise.
/// The browser bridge counts as a third: it commits a finished file from below
/// the widget layer exactly as the queue does, and a track handed over by the
/// extension has to appear in the library without the user reloading anything.
final libraryChangedProvider = Provider<(int, int, int, int)>(
  (ref) => (
    ref.watch(libraryRevisionProvider),
    ref.watch(downloadManagerProvider).completions,
    ref.watch(downloadManagerProvider).enrichments,
    ref.watch(browserBridgeProvider).arrivals +
        ref.watch(lanSyncProvider.select((service) => service.libraryRevision)),
  ),
);

/// The filter currently applied to the library view.
///
/// The stored sort is the *starting* value and is deliberately read rather
/// than watched. Watching it rebuilds this provider — discarding the search
/// text and every active filter — whenever any unrelated setting changes, and
/// settings change constantly: every frame of a volume drag, every repeat or
/// shuffle toggle, and the sort menu's own write. Picking a sort order would
/// have cleared the filters the user had just set.
final libraryQueryProvider = StateProvider<LibraryQuery>(
  (ref) => LibraryQuery(sort: ref.read(settingsProvider).librarySort),
);

/// Tracks matching [libraryQueryProvider].
final libraryTracksProvider = Provider<List<Track>>((ref) {
  ref.watch(libraryChangedProvider);
  final query = ref.watch(libraryQueryProvider);
  return ref.watch(libraryProvider).search(query);
});

final playlistsProvider = Provider<List<Playlist>>((ref) {
  ref.watch(libraryChangedProvider);
  return ref.watch(libraryProvider).playlists();
});

/// One playlist, or null once it has been deleted, stamped with when it was
/// read.
///
/// Stamped for the same reason [currentTrackProvider] is: [Playlist] compares
/// by id, so renaming the open playlist produced a value Riverpod considered
/// identical to the last one and the header kept its old name.
@immutable
class OpenPlaylist {
  const OpenPlaylist({required this.playlist, required this.stamp});

  final Playlist? playlist;
  final (int, int, int, int) stamp;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is OpenPlaylist &&
          other.playlist?.id == playlist?.id &&
          other.stamp == stamp);

  @override
  int get hashCode => Object.hash(playlist?.id, stamp);
}

final playlistProvider = Provider.family<OpenPlaylist, String>((ref, id) {
  final stamp = ref.watch(libraryChangedProvider);
  return OpenPlaylist(
    playlist: ref.watch(libraryProvider).playlist(id),
    stamp: stamp,
  );
});

/// A playlist's tracks, in playlist order.
final playlistTracksProvider = Provider.family<List<Track>, String>((ref, id) {
  ref.watch(libraryChangedProvider);
  return ref.watch(libraryProvider).playlistTracks(id);
});

/// The filter currently applied to one playlist's view.
///
/// Per playlist rather than one shared filter: searching inside "Workout" and
/// then opening "Focus" to find it silently showing three of its ninety tracks
/// would be a filter the user never set on a list they did not filter.
///
/// The sort is left at the default and never used — a playlist is shown in
/// playlist order, which is the user's own ordering and not something a filter
/// bar should quietly replace.
final playlistQueryProvider = StateProvider.family<LibraryQuery, String>(
  (ref, id) => LibraryQuery.all,
);

/// A playlist's tracks, in playlist order, narrowed by [playlistQueryProvider].
///
/// Filtered rather than sorted: [LibraryQuery.apply] would reorder the list,
/// and the order is the point of a playlist.
final filteredPlaylistTracksProvider = Provider.family<List<Track>, String>((
  ref,
  id,
) {
  final tracks = ref.watch(playlistTracksProvider(id));
  final query = ref.watch(playlistQueryProvider(id));
  if (!query.hasFilters) return tracks;
  return tracks.where(query.matches).toList();
});

/// Cover paths for a playlist's preview mosaic.
///
/// Kept apart from [playlistTracksProvider] because the sidebar draws every
/// playlist at once: loading each one's whole track list to look at four
/// covers would re-query the library end to end on every download that
/// finishes.
final playlistCoversProvider = Provider.family<List<String>, String>((ref, id) {
  ref.watch(libraryChangedProvider);
  return ref.watch(libraryProvider).playlistCoverPaths(id);
});

/// The playlists a track belongs to, for ticking the ones it is already in.
final playlistsContainingProvider = Provider.family<Set<String>, String>((
  ref,
  trackId,
) {
  ref.watch(libraryChangedProvider);
  return ref.watch(libraryProvider).playlistIdsContaining(trackId);
});

final genreFacetsProvider = Provider<List<FacetCount>>((ref) {
  ref.watch(libraryChangedProvider);
  return ref.watch(libraryProvider).genres();
});

final moodFacetsProvider = Provider<List<FacetCount>>((ref) {
  ref.watch(libraryChangedProvider);
  return ref.watch(libraryProvider).moods();
});

final artistFacetsProvider = Provider<List<FacetCount>>((ref) {
  ref.watch(libraryChangedProvider);
  return ref.watch(libraryProvider).artists();
});

final albumFacetsProvider = Provider<List<FacetCount>>((ref) {
  ref.watch(libraryChangedProvider);
  return ref.watch(libraryProvider).albums();
});

/// Everything credited to one artist, for their page.
final artistTracksProvider = Provider.family<List<Track>, String>((
  ref,
  artist,
) {
  ref.watch(libraryChangedProvider);
  return ref.watch(libraryProvider).tracksByArtist(artist);
});

/// One album's tracks, in track order.
///
/// Keyed on the pair, because an album title is not unique — "Greatest Hits"
/// names dozens of records — and a family keyed on the title alone would hand
/// two different albums the same cached list.
typedef AlbumKey = ({String album, String? artist});

final albumTracksProvider = Provider.family<List<Track>, AlbumKey>((ref, key) {
  ref.watch(libraryChangedProvider);
  return ref
      .watch(libraryProvider)
      .tracksByAlbum(key.album, artist: key.artist);
});

final libraryStatsProvider = Provider<LibraryStats>((ref) {
  ref.watch(libraryChangedProvider);
  return ref.watch(libraryProvider).stats();
});

final libraryRelocatorProvider = ChangeNotifierProvider<LibraryRelocator>(
  (ref) => ref.watch(servicesProvider).relocator,
);

final downloadManagerProvider = ChangeNotifierProvider<DownloadManager>(
  (ref) => ref.watch(servicesProvider).downloadManager,
);

final importServiceProvider = Provider<ImportService>(
  (ref) => ref.watch(servicesProvider).imports,
);

/// The loopback endpoint the browser extension talks to.
final browserBridgeProvider = ChangeNotifierProvider<BrowserBridge>(
  (ref) => ref.watch(servicesProvider).bridge,
);

/// The connected Spotify account, which is the only route to Liked Songs in
/// the order they were liked.
///
/// Built here rather than in [AppServices] because it holds nothing but a
/// token: no sockets, no timers, nothing to dispose.
final spotifyAccountProvider = Provider<SpotifyAccountService>(
  (ref) =>
      SpotifyAccountService(settings: ref.watch(settingsControllerProvider)),
);

final sourceRegistryProvider = Provider<SourceRegistry>(
  (ref) => ref.watch(servicesProvider).sources,
);

final syncServiceProvider = ChangeNotifierProvider<SyncService>(
  (ref) => ref.watch(servicesProvider).sync,
);

/// Export and import of the library as a zip, for syncing by hand.
final libraryArchiveProvider = Provider<LibraryArchive>(
  (ref) => ref.watch(servicesProvider).archive,
);

/// LAN sync: discovery plus the per-peer exchange endpoint.
final lanSyncProvider = ChangeNotifierProvider<LanSyncService>(
  (ref) => ref.watch(servicesProvider).lanSync,
);

/// The id of whatever is playing, and nothing else about it.
///
/// The player notifies on every position tick, so anything that watches it
/// wholesale re-runs several times a second. Narrowing to the id keeps the
/// providers below from doing that work when nothing they care about moved.
final currentTrackIdProvider = Provider<String?>(
  (ref) =>
      ref.watch(playerProvider.select((player) => player.currentTrack?.id)),
);

/// The playing track as the *library* currently has it, stamped with when it
/// was read.
///
/// [PlayerController.currentTrack] is the copy the queue was handed when
/// playback started, and it never changes again: starring the track, or finding
/// it a cover, writes to the database and leaves that copy untouched. Anything
/// that draws the track's own state — the heart, the artwork, the "no cover"
/// prompt — has to re-read the row instead, or it shows the state the track was
/// in when it began playing for as long as it plays.
///
/// The stamp is what makes that re-read *visible*. [Track] compares by id
/// alone, and Riverpod only tells a widget to rebuild when the new value is
/// `!=` the old one — so a provider handing out a bare `Track` recomputed the
/// starred row and then decided nothing had changed, every time. The heart in
/// the player bar therefore did not move until something unrelated forced a
/// rebuild, which is how "the like button does not work down there" while the
/// identical button in the row menu worked fine.
@immutable
class NowPlaying {
  const NowPlaying({required this.track, required this.stamp});

  /// The library's row for whatever is playing, or null when nothing is.
  final Track? track;

  /// [libraryChangedProvider] as it stood when [track] was read.
  final (int, int, int, int) stamp;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is NowPlaying &&
          other.track?.id == track?.id &&
          other.stamp == stamp);

  @override
  int get hashCode => Object.hash(track?.id, stamp);
}

final currentTrackProvider = Provider<NowPlaying>((ref) {
  final stamp = ref.watch(libraryChangedProvider);
  final id = ref.watch(currentTrackIdProvider);
  if (id == null) return NowPlaying(track: null, stamp: stamp);
  // Falls back to the player's copy for a track that is not in the library —
  // nothing plays that way today, but "playing yet invisible" is the worse
  // failure of the two.
  return NowPlaying(
    track: ref.watch(libraryProvider).track(id) ??
        ref.read(playerProvider).currentTrack,
    stamp: stamp,
  );
});

/// Whether the engine is running, and nothing else about it.
///
/// Narrow for the same reason as [currentTrackIdProvider]: the playing marker
/// on every row and every playlist watches this, and watching the whole player
/// would rebuild all of them on every position tick.
final isPlayingProvider = Provider<bool>(
  (ref) => ref.watch(playerProvider.select((player) => player.isPlaying)),
);

/// The playlist the current queue was started from, if any.
final playingPlaylistIdProvider = Provider<String?>(
  (ref) =>
      ref.watch(playerProvider.select((player) => player.playingCollectionId)),
);

/// Lyrics for the track that is currently playing, if any have been stored.
final currentLyricsProvider = Provider<Lyrics?>((ref) {
  ref.watch(libraryChangedProvider);
  final trackId = ref.watch(currentTrackIdProvider);
  if (trackId == null) return null;
  return ref.watch(libraryProvider).lyrics(trackId);
});
