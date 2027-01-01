import 'package:flutter/foundation.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/app_log.dart';
import '../../core/ids.dart';
import '../../domain/match_report.dart';
import '../db/app_database.dart';
import '../db/audit_dao.dart';
import '../db/lyrics_dao.dart';
import '../db/playlist_dao.dart';
import '../db/track_dao.dart';
import '../storage/media_store.dart';

/// The library's public API.
///
/// Composes the DAOs and the file store so callers never have to remember that
/// deleting a track also means deleting a file, or that adding a track means
/// touching two tables. The UI and the download manager talk to this; nothing
/// above this layer imports a DAO.
class LibraryRepository {
  LibraryRepository({
    required AppDatabase database,
    required TrackDao tracks,
    required PlaylistDao playlists,
    required LyricsDao lyrics,
    required MediaStore storage,
    AuditDao? audit,
  })  : _database = database,
        _tracks = tracks,
        _playlists = playlists,
        _lyrics = lyrics,
        _storage = storage,
        // Built here when it is not supplied, unlike the others. It is the one
        // DAO nothing outside this file constructs, and making every existing
        // caller — six of them, five in tests — pass one in would be five
        // edits to say the same thing.
        _audit = audit ?? AuditDao(database);

  final AppDatabase _database;
  final TrackDao _tracks;
  final PlaylistDao _playlists;
  final LyricsDao _lyrics;
  final MediaStore _storage;
  final AuditDao _audit;

  static const String _tag = 'library';

  MediaStore get storage => _storage;

  // ------------------------------------------------------------------ reads

  List<Track> search(LibraryQuery query, {int? limit}) =>
      _tracks.search(query, limit: limit);

  Track? track(String id) => _tracks.byId(id);

  List<Track> tracksByIds(Iterable<String> ids) => _tracks.byIds(ids);

  /// The library entry for [source], if it has already been imported.
  Track? trackBySource(SourceRef source) {
    final found = _tracks.bySource(source);
    return found == null || found.deleted ? null : found;
  }

  /// The library entry for a song by name, for when no ref can identify it.
  ///
  /// See [TrackDao.byName]: this is what recognises a Spotify export entry
  /// whose id was lost when the song was re-sourced.
  Track? trackByName({
    required String title,
    required String artist,
    TrackVariant variant = TrackVariant.original,
  }) =>
      _tracks.byName(title: title, artist: artist, variant: variant);

  /// Records [source] as another ref [trackId] answers to.
  void claimSource(String trackId, SourceRef source) =>
      _tracks.claimSource(trackId, source);

  /// Variants of [trackId] already in the library.
  List<Track> variantsOf(String trackId) => _tracks.variantsOf(trackId);

  List<Playlist> playlists() => _playlists.all();

  Playlist? playlist(String id) => _playlists.byId(id);

  /// Tracks of a playlist, in playlist order, skipping any that have been
  /// deleted since the playlist was built.
  List<Track> playlistTracks(String playlistId) {
    final playlist = _playlists.byId(playlistId);
    if (playlist == null) return const [];
    return _tracks
        .byIds(playlist.trackIds)
        .where((track) => !track.deleted)
        .toList();
  }

  List<FacetCount> genres() => _tracks.facets(TagKind.genre);

  List<FacetCount> moods() => _tracks.facets(TagKind.mood);

  List<FacetCount> artists() => _tracks.facets(TagKind.artist);

  List<FacetCount> albums() => _tracks.albums();

  /// Everything credited to [artist], for their page.
  List<Track> tracksByArtist(String artist) => _tracks.byArtist(artist);

  /// Everything on [album], for its page.
  List<Track> tracksByAlbum(String album, {String? artist}) =>
      _tracks.byAlbum(album, artist: artist);

  Lyrics? lyrics(String trackId) => _lyrics.byTrack(trackId);

  bool lyricsChecked(String trackId) => _lyrics.hasBeenChecked(trackId);

  /// Absolute path to a track's audio, or null when it is not downloaded.
  ///
  /// Also verifies the file is really there, so a stale row produces a clear
  /// failure at play time rather than a confusing backend error.
  String? audioPath(Track track) {
    final audio = track.audio;
    if (audio == null) return null;
    if (!_storage.exists(audio)) {
      log.warn(_tag, 'file missing for ${track.id}: ${audio.relativePath}');
      return null;
    }
    return _storage.absolutePath(audio.relativePath);
  }

  LibraryStats stats() => LibraryStats(
        trackCount: _tracks.countAll(),
        downloadedCount: _tracks.countAll(downloadedOnly: true),
        audioBytes: _tracks.totalAudioBytes(),
        databaseBytes: _database.sizeBytes,
      );

  // ----------------------------------------------------------------- writes

  /// Adds a track, or returns the existing one if the same source is already
  /// in the library.
  ///
  /// Import paths call this rather than [save] so re-importing a playlist does
  /// not create duplicates.
  Track addOrGet(Track track) {
    final source = track.source;
    if (source != null && !source.isLocal) {
      final existing = _tracks.bySource(source);
      if (existing != null && !existing.deleted) return existing;
    }
    _tracks.upsert(track);
    return track;
  }

  void save(Track track) => _tracks.upsert(track);

  void saveAll(Iterable<Track> tracks) => _tracks.upsertAll(tracks);

  /// Creates a new track record from scratch, filling in ids and timestamps.
  Track create({
    required String title,
    required String artist,
    required Duration duration,
    String? album,
    List<String> additionalArtists = const [],
    Set<String> genres = const {},
    Set<String> moods = const {},
    TrackVariant variant = TrackVariant.original,
    String? parentTrackId,
    SourceRef? source,
    String? artworkUrl,
    int? year,
    int? trackNumber,
  }) {
    final now = DateTime.now().toUtc();
    return Track(
      id: Ids.uuid(),
      title: title.trim().isEmpty ? 'Unknown title' : title.trim(),
      artist: artist.trim().isEmpty ? 'Unknown artist' : artist.trim(),
      additionalArtists: additionalArtists,
      album: album,
      duration: duration,
      genres: genres,
      moods: moods,
      variant: variant,
      parentTrackId: parentTrackId,
      source: source,
      artworkUrl: artworkUrl,
      year: year,
      trackNumber: trackNumber,
      addedAt: now,
      updatedAt: now,
    );
  }

  void recordPlay(String trackId) => _tracks.recordPlay(trackId);

  /// Stars or unstars a track, which is also what puts it in Liked Songs or
  /// takes it out.
  ///
  /// The two are one action, not two: Liked Songs holds the starred tracks and
  /// nothing else, and the star is the only control over it there is.
  void setFavorite(String trackId, {required bool favorite}) =>
      setFavorites([trackId], favorite: favorite);

  /// The same for many tracks at once.
  void setFavorites(Iterable<String> trackIds, {required bool favorite}) {
    final ids = trackIds.toList();
    if (ids.isEmpty) return;

    _database.transaction(() {
      _tracks.setFavoriteAll(ids, favorite: favorite);
      if (favorite) {
        _playlists.addToLiked(ids);
      } else {
        _playlists.removeFromLiked(ids);
      }
    });
  }

  /// Puts Liked Songs into [orderedTrackIds], newest-liked first.
  ///
  /// See [PlaylistDao.setLikedOrder]. Reorders only: a track that is not
  /// starred is not starred by being listed here.
  void setLikedOrder(
    Iterable<String> orderedTrackIds, {
    Map<String, DateTime> dates = const {},
  }) =>
      _playlists.setLikedOrder(orderedTrackIds, dates: dates);

  /// Liked Songs, the app's own playlist. Never null: it is created by the
  /// migration that introduced it, so every library has one.
  Playlist? likedSongs() => _playlists.byId(Playlist.likedId);

  /// Every ref [trackId] has ever been known by.
  List<SourceRef> sourcesFor(String trackId) => _tracks.sourcesFor(trackId);

  /// A playlist [trackId] is in whose own cover could stand in for the track's.
  ///
  /// For songs the catalogues have never heard of, which is most of what comes
  /// out of splitting a two-hour mix into its chapters. Those have no release
  /// to look a cover up from, and the picture on the compilation they were cut
  /// out of is a real one — it is the image under which they were published.
  ///
  /// A chapter playlist wins over any other, because there the connection is
  /// exact rather than incidental: every track in it came off that one video.
  /// Playlists with no cover of their own are skipped, Liked Songs among them.
  Playlist? artworkPlaylistFor(String trackId) {
    Playlist? fallback;
    for (final id in _playlists.playlistIdsContaining(trackId)) {
      final playlist = _playlists.byId(id);
      if (playlist == null) continue;
      if (playlist.artworkPath == null && playlist.artworkUrl == null) continue;
      if (playlist.origin == PlaylistOrigin.chapters) return playlist;
      fallback ??= playlist;
    }
    return fallback;
  }

  /// Ids of tracks that are in the library but have no audio on this device.
  List<String> idsMissingAudio() => _tracks.idsMissingAudio();

  /// A downloaded track sharing [source]'s underlying recording, if any.
  Track? downloadedSharingSource(SourceRef source) =>
      _tracks.downloadedSharingSource(source);

  /// Removes a track from the library and deletes its files.
  ///
  /// The row survives as a tombstone so the deletion reaches other devices.
  Future<void> delete(String trackId) async {
    final track = _tracks.byId(trackId);
    if (track == null) return;

    _lyrics.remove(trackId);
    // Before the row goes: a playlist counts its own `trackIds`, and a deleted
    // track left in that list keeps being counted. The list of tracks filters
    // tombstones out when it reads them, so the playlist showed nine songs and
    // a "10 tracks" caption in the sidebar until the next launch, when startup
    // housekeeping happened to prune it.
    _removeFromEveryPlaylist(trackId);
    _tracks.softDelete(trackId);
    await _deleteAudioIfUnused(track);
    await _storage.deleteRelative(track.artworkPath);
    log.info(_tag, 'deleted track $trackId');
  }

  /// Drops [trackId] from every playlist that holds it.
  ///
  /// The playlists are written dirty, because losing a track really is a change
  /// the other devices need to hear about: the track's own tombstone travels,
  /// and a playlist that still lists it would resurrect the membership on the
  /// next sync.
  void _removeFromEveryPlaylist(String trackId) {
    for (final playlistId in _playlists.playlistIdsContaining(trackId)) {
      // Liked Songs is not rewritten wholesale; it has its own one-row removal,
      // which is also the only one that leaves it undirty.
      if (playlistId == Playlist.likedId) {
        _playlists.removeFromLiked([trackId]);
        continue;
      }
      final playlist = _playlists.byId(playlistId);
      if (playlist == null) continue;
      _playlists.upsert(playlist.withoutTrack(trackId));
    }
  }

  /// Deletes only the audio file, keeping the track in the library so it can
  /// be re-downloaded later.
  Future<void> removeDownload(String trackId) async {
    final track = _tracks.byId(trackId);
    if (track?.audio == null) return;

    _tracks.upsert(track!.copyWith(audio: null));
    await _deleteAudioIfUnused(track);
    log.info(_tag, 'removed download for $trackId');
  }

  // ------------------------------------------------------- match auditing

  /// The verdict on [trackId]'s current recording, or null when there is none.
  MatchReport? matchReport(String trackId) => _audit.byTrack(trackId);

  /// Every open finding, worst first, with the track each is about.
  ///
  /// The ordering the DAO can express is by score; the rest is done here,
  /// where [MatchIssue] is in reach and its declaration order *is* the
  /// ordering — see the comment on the enum.
  List<MatchProblem> matchProblems() {
    final reports = _audit.open();
    if (reports.isEmpty) return const [];

    final tracks = {
      for (final track in _tracks.byIds([
        for (final report in reports) report.trackId,
      ]))
        track.id: track,
    };

    final problems = [
      for (final report in reports)
        if (tracks[report.trackId] case final track?)
          MatchProblem(track: track, report: report),
    ];

    problems.sort((a, b) {
      final byIssue = (a.issue?.index ?? 99).compareTo(b.issue?.index ?? 99);
      if (byIssue != 0) return byIssue;
      // Then the least convincing match first: within one kind of problem,
      // the worst score is the one somebody should look at first.
      final byScore = a.report.score.compareTo(b.report.score);
      if (byScore != 0) return byScore;
      return a.track.title.toLowerCase().compareTo(b.track.title.toLowerCase());
    });
    return problems;
  }

  int openMatchProblemCount() => _audit.openCount();

  /// Tracks whose downloaded recording nobody has checked yet.
  List<Track> tracksNeedingMatchCheck({int? limit}) =>
      _tracks.byIds(_audit.needingCheck(limit: limit));

  /// How many of those there are.
  ///
  /// Separate from the list because the progress bar wants the number and
  /// nothing else, and turning nine hundred rows into [Track]s with their tags
  /// to then call `.length` on them is a query nobody needed.
  int pendingMatchCheckCount() => _audit.needingCheck().length;

  /// How many tracks a full check would look at.
  int matchCheckableCount() => _audit.checkableCount();

  /// Tracks matched to a recording some other track also claims.
  Set<String> tracksSharingAnUpload() => _audit.sharingAnUpload();

  void saveMatchReports(Iterable<MatchReport> reports) =>
      _audit.saveAll(reports);

  /// Records that the user has looked at this finding and it is fine.
  void acceptMatch(String trackId) => _audit.accept(trackId);

  void acceptMatches(Iterable<String> trackIds) => _audit.acceptAll(trackIds);

  /// Drops the verdict on [trackId], because its recording is being replaced.
  void forgetMatchReport(String trackId) => _audit.clear(trackId);

  /// Throws away every verdict, so the next scan re-checks the whole library.
  void forgetAllMatchReports() => _audit.clearAll();

  // ---------------------------------------------------------- loudness

  /// Downloaded tracks whose file nobody has measured yet.
  List<Track> tracksNeedingLoudnessScan({int limit = 100}) =>
      _tracks.needingLoudnessScan(limit: limit);

  /// How many downloaded tracks are still unmeasured.
  int unmeasuredLoudnessCount() => _tracks.unmeasuredCount();

  /// Stores what a scan measured. Local only — see [TrackDao.setLoudness].
  void setLoudness(String trackId, {required double lufs, double? peak}) =>
      _tracks.setLoudness(trackId, lufs: lufs, peak: peak);

  /// Deletes a track's audio only when nothing else still points at it.
  ///
  /// Tracks split from one long recording share a file; deleting one of them
  /// must not silently break the other twenty-nine. The row is updated before
  /// this runs, so the count reflects the remaining users.
  Future<void> _deleteAudioIfUnused(Track track) async {
    final audio = track.audio;
    if (audio == null) return;

    final remaining = _tracks.countUsingAudioPath(audio.relativePath);
    if (remaining > 0) {
      log.debug(
        _tag,
        'keeping ${audio.relativePath}: $remaining other track(s) use it',
      );
      return;
    }
    await _storage.deleteRelative(audio.relativePath);
  }

  Playlist createPlaylist({
    required String name,
    List<String> trackIds = const [],
    PlaylistOrigin origin = PlaylistOrigin.manual,
    String? sourceUrl,
    String? description,
    String? artworkUrl,
    Map<String, DateTime> addedDates = const {},
  }) {
    final now = DateTime.now().toUtc();
    final playlist = Playlist(
      id: Ids.uuid(),
      name: name.trim().isEmpty ? 'New playlist' : name.trim(),
      trackIds: trackIds,
      addedDates: addedDates,
      origin: origin,
      sourceUrl: sourceUrl,
      description: description,
      artworkUrl: artworkUrl,
      createdAt: now,
      updatedAt: now,
    );
    _playlists.upsert(playlist);
    return playlist;
  }

  /// Writes a playlist back.
  ///
  /// [dirty] is what decides whether sync will offer it to the server. A change
  /// that only exists on this device — where a cover happens to be cached on
  /// this disk — is not one the other devices need to hear about.
  void savePlaylist(Playlist playlist, {bool dirty = true}) =>
      _playlists.upsert(playlist, dirty: dirty);

  /// Cover paths for the first few *different* covers in a playlist.
  ///
  /// Different, because a compilation split into chapters gives every track the
  /// same still, and four copies of one image is not a preview. Only the head
  /// of the playlist is looked at: this runs for every playlist in the sidebar,
  /// and reading ten thousand rows to find four pictures is not worth it.
  List<String> playlistCoverPaths(
    String playlistId, {
    int limit = 4,
    int scan = 32,
  }) {
    final playlist = _playlists.byId(playlistId);
    if (playlist == null) return const [];

    final paths = <String>[];
    final seen = <String>{};
    for (final trackId in playlist.trackIds.take(scan)) {
      final path = _tracks.byId(trackId)?.artworkPath;
      if (path == null || !seen.add(path)) continue;
      paths.add(path);
      if (paths.length == limit) break;
    }
    return paths;
  }

  /// Whether a playlist is the app's own Liked Songs, which cannot be edited.
  ///
  /// The UI hides every control that would try, so reaching one of these guards
  /// means something got past it; they return quietly rather than throwing,
  /// because a menu entry that should not have been there is not worth crashing
  /// a music player over.
  static bool _isLiked(String playlistId) => playlistId == Playlist.likedId;

  void deletePlaylist(String id) {
    if (_isLiked(id)) return;
    _playlists.softDelete(id);
  }

  /// Deletes a playlist and every track in it, files and all.
  ///
  /// The tracks go through [delete], so a track that is also in another
  /// playlist is dropped from that one too and audio shared with something
  /// being kept is left on disk. The playlist itself goes last: [delete]
  /// rewrites the membership of every playlist holding the track, and removing
  /// the rows out from under it first would only make that work harder.
  Future<void> deletePlaylistWithTracks(String id) async {
    if (_isLiked(id)) return;
    final playlist = _playlists.byId(id);
    if (playlist == null) return;

    for (final trackId in playlist.trackIds) {
      await delete(trackId);
    }
    _playlists.softDelete(id);
    log.info(_tag, 'deleted playlist $id and its tracks');
  }

  void renamePlaylist(String id, String name) {
    if (_isLiked(id)) return;
    final playlist = _playlists.byId(id);
    if (playlist == null) return;
    final trimmed = name.trim();
    if (trimmed.isEmpty) return;
    _playlists.upsert(playlist.copyWith(name: trimmed));
  }

  /// Appends tracks to a playlist, skipping any it already contains.
  ///
  /// Returns how many were actually added, which is what the confirmation
  /// message needs: "added 3 of 5, the rest were already there" is a useful
  /// thing to be told and "added 5" would be a lie.
  ///
  /// [Playlist.trackIds] does allow duplicates — the same song can genuinely
  /// appear twice in a set — but a bulk *add* is never how someone means to
  /// create one, so this path refuses them.
  int addToPlaylist(String playlistId, Iterable<String> trackIds) {
    if (_isLiked(playlistId)) return 0;
    final playlist = _playlists.byId(playlistId);
    if (playlist == null) return 0;

    final existing = playlist.trackIds.toSet();
    final incoming = [
      for (final id in trackIds)
        if (existing.add(id) && _tracks.byId(id) != null) id,
    ];
    if (incoming.isEmpty) return 0;

    _playlists.upsert(playlist.withTracksAppended(incoming));
    log.info(_tag, 'added ${incoming.length} track(s) to "${playlist.name}"');
    return incoming.length;
  }

  /// Brings a playlist imported before up to date with where it came from.
  ///
  /// [trackIds] are what the original holds now, in its order, and [dates] when
  /// each was added to it. Tracks added here instead are kept, after the
  /// rest. Without [reorder] only what is new is appended.
  Playlist? refreshPlaylist(
    String playlistId,
    List<String> trackIds, {
    Map<String, DateTime> dates = const {},
    bool reorder = true,
    String? sourceUrl,
  }) {
    if (_isLiked(playlistId)) return null;
    final playlist = _playlists.byId(playlistId);
    if (playlist == null) return null;

    final listed = trackIds.toSet();
    final held = playlist.trackIds.toSet();
    final updated = playlist.copyWith(
      trackIds: reorder
          ? [
              ...listed,
              for (final id in playlist.trackIds)
                if (!listed.contains(id)) id,
            ]
          : [
              ...playlist.trackIds,
              for (final id in listed)
                if (!held.contains(id)) id,
            ],
      addedDates: {...playlist.addedDates, ...dates},
      sourceUrl: playlist.sourceUrl ?? sourceUrl,
    );
    final same = listEquals(updated.trackIds, playlist.trackIds) &&
        mapEquals(updated.addedDates, playlist.addedDates) &&
        updated.sourceUrl == playlist.sourceUrl;
    if (same) return playlist;
    _playlists.upsert(updated);
    return updated;
  }

  /// Removes tracks from a playlist. The tracks themselves are untouched.
  int removeFromPlaylist(String playlistId, Iterable<String> trackIds) {
    if (_isLiked(playlistId)) return 0;
    final playlist = _playlists.byId(playlistId);
    if (playlist == null) return 0;

    final unwanted = trackIds.toSet();
    final kept = [
      for (final id in playlist.trackIds)
        if (!unwanted.contains(id)) id,
    ];
    final removed = playlist.trackIds.length - kept.length;
    if (removed == 0) return 0;

    _playlists.upsert(playlist.copyWith(trackIds: kept));
    return removed;
  }

  /// Moves the entry at [from] to [to], for drag-to-reorder.
  void reorderPlaylist(String playlistId, int from, int to) {
    // Liked Songs has one order — the order things were starred in — and no
    // hand-arranging of it to preserve.
    if (_isLiked(playlistId)) return;
    final playlist = _playlists.byId(playlistId);
    if (playlist == null) return;
    _playlists.upsert(playlist.reorder(from, to));
  }

  /// Records that [playlistId] has just been started.
  ///
  /// This is what orders the lists of playlists — see [PlaylistDao.all] — so
  /// every path that begins playing a playlist goes through it. In practice
  /// that is the player's `playAll`, which each of them hands the id to
  /// already.
  void markPlaylistPlayed(String playlistId, {DateTime? at}) =>
      _playlists.markPlayed(playlistId, at: at);

  /// The playlists containing [trackId], so a menu can show which ones are
  /// already ticked.
  Set<String> playlistIdsContaining(String trackId) =>
      _playlists.playlistIdsContaining(trackId).toSet();

  /// Forgets a track's cover and its lyrics verdict, so a lookup runs afresh.
  ///
  /// The enrichment pass skips anything that already has a cover or has already
  /// been searched for lyrics, which is right for the automatic run and wrong
  /// for a person who has looked at the result and decided it is the wrong
  /// picture. This is what "search again" clears out of its way.
  Future<void> clearArtworkAndLyrics(String trackId) async {
    final track = _tracks.byId(trackId);
    if (track == null) return;

    _lyrics.remove(trackId);
    if (track.artworkPath == null) return;
    await _storage.deleteRelative(track.artworkPath);
    // The URL goes too: it is where the wrong picture came from, and keeping it
    // means the next pass caches the same image again without asking anybody.
    _tracks.upsert(track.copyWith(artworkPath: null, artworkUrl: null));
  }

  void saveLyrics(Lyrics lyrics, {String? rawLrc}) =>
      _lyrics.upsert(lyrics, rawLrc: rawLrc);

  void markLyricsNotFound(String trackId) => _lyrics.markNotFound(trackId);

  void setLyricsOffset(String trackId, Duration offset) =>
      _lyrics.setOffset(trackId, offset);

  /// Housekeeping run at startup: drop dangling playlist entries and very old
  /// tombstones.
  void tidy() {
    final pruned = _playlists.pruneMissingTracks();
    // Liked Songs is derived from the stars, and a library that was restored,
    // synced by an older build or edited by hand may have the two out of step.
    _playlists.reconcileLiked();
    final purged = _tracks.purgeTombstones();
    if (pruned > 0 || purged > 0) {
      log.info(_tag, 'tidy removed $pruned orphan entries, $purged tombstones');
    }
  }

  /// Deletes audio files nothing in the library points at any more.
  ///
  /// Separate from [tidy] because it touches the disk, and startup runs it
  /// where it can be awaited. The one thing that produces such files is the
  /// merge of two rows for the same song, which happens in a migration and so
  /// can only leave a note in the database for this to act on.
  Future<int> sweepOrphanedAudio() =>
      _storage.pruneUnreferencedAudio(_tracks.allAudioPaths());
}

/// Numbers for the storage section of Settings.
class LibraryStats {
  const LibraryStats({
    required this.trackCount,
    required this.downloadedCount,
    required this.audioBytes,
    required this.databaseBytes,
  });

  final int trackCount;
  final int downloadedCount;
  final int audioBytes;
  final int databaseBytes;

  int get totalBytes => audioBytes + databaseBytes;
}
