import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import '../data/db/app_database.dart';
import '../data/db/playlist_dao.dart';
import '../data/db/track_dao.dart';
import '../data/settings/settings_controller.dart';

/// What an import did, so the screen can say more than "done".
@immutable
class ArchiveMergeReport {
  const ArchiveMergeReport({
    this.tracksAdded = 0,
    this.tracksUpdated = 0,
    this.tracksRecognised = 0,
    this.tracksSkipped = 0,
    this.playlistsAdded = 0,
    this.playlistsUpdated = 0,
    this.tracksQueued = 0,
    this.exportedAt,
    this.deviceName,
  });

  /// Songs this library had never seen.
  final int tracksAdded;

  /// Songs already here whose row the archive changed.
  final int tracksUpdated;

  /// Songs already here under a different id, matched by their source or their
  /// name. Counted separately because it is the number that says whether the
  /// two libraries recognised each other or merely piled up.
  final int tracksRecognised;

  /// Entries that could not be read at all.
  final int tracksSkipped;

  final int playlistsAdded;
  final int playlistsUpdated;

  /// Songs the import sent to the download queue, because they arrived without
  /// audio and nothing was already fetching them.
  final int tracksQueued;

  /// When the archive was written, and by which device.
  final DateTime? exportedAt;
  final String? deviceName;

  bool get changedNothing =>
      tracksAdded == 0 &&
      tracksUpdated == 0 &&
      playlistsAdded == 0 &&
      playlistsUpdated == 0 &&
      // A re-import of an archive nothing here has changed since still counts
      // as having done something if it got the missing audio moving.
      tracksQueued == 0;
}

/// The library as a zip the user carries themselves.
///
/// The same library the sync server would hold, written to a file instead of a
/// socket: the archive carries exactly what a push carries — the track rows,
/// their tombstones and the playlists — and an import applies it exactly as a
/// pull is applied, through [SyncMerge] and the DAOs' `applyRemote`. So it
/// merges rather than replaces: nothing here is dropped because the archive
/// does not mention it, and where both sides changed the same song the newer
/// change wins, play counts add up and a delete is not undone.
///
/// Audio files are not in it, for the reason they are not in a push either:
/// they are large, they are re-downloadable, and a metadata archive of a
/// library of thousands of songs is a few megabytes.
///
/// The one thing a server does that a file cannot is guarantee that both sides
/// mean the same thing by an id. Two libraries built independently give the
/// same song two different UUIDs, and merging on the id alone would import a
/// second copy of everything. So an unrecognised id is looked up the way an
/// import is: by the source refs the track has ever been known by, then by
/// artist and title. See [_resolveTrack].
class LibraryArchive {
  LibraryArchive({
    required AppDatabase database,
    required TrackDao tracks,
    required PlaylistDao playlists,
    required SettingsController settings,
  })  : _database = database,
        _tracks = tracks,
        _playlists = playlists,
        _settings = settings;

  final AppDatabase _database;
  final TrackDao _tracks;
  final PlaylistDao _playlists;
  final SettingsController _settings;

  /// Told which tracks the import brought in, so their audio can be fetched.
  ///
  /// A callback rather than a [DownloadManager] held here, for the reason the
  /// player's is one: this class is the file half of sync and has no business
  /// knowing what a download queue is, and it stays constructible in a test
  /// that only cares about the merge. Wired in [AppServices].
  ///
  /// It is given every track the archive named, not only the new ones — an
  /// archive re-imported after a failed first attempt should still start the
  /// downloads. Deciding what is actually missing belongs to the queue, which
  /// is the only thing that knows what it is already fetching; see
  /// [DownloadManager.queueMissing]. It answers with how many it took on, which
  /// is what the report tells the user.
  int Function(List<String> trackIds)? onTracksArrived;

  static const String _tag = 'archive';

  /// Bumped when the layout inside the zip changes incompatibly. An archive
  /// from the future is refused rather than half-read.
  static const int formatVersion = 1;

  static const String manifestEntry = 'manifest.json';
  static const String tracksEntry = 'tracks.json';
  static const String playlistsEntry = 'playlists.json';

  /// How large an entry may be before it is refused.
  ///
  /// A metadata archive of a very large library is a few tens of megabytes;
  /// this is far above that and well below what a hand-crafted zip would need
  /// to exhaust memory.
  static const int _maxEntryBytes = 512 * 1024 * 1024;

  // ----------------------------------------------------------------- export

  /// Builds the archive. Returns the zip's bytes for the caller to save.
  Uint8List export() {
    final tracks = _tracks.all();
    final playlists = [
      for (final playlist in _playlists.all(includeDeleted: true))
        // Liked Songs is derived from the stars, which travel on the track
        // rows. Writing it as well would put the same fact in the archive
        // twice and let the two copies disagree — the same reason it is never
        // pushed to the server.
        if (!playlist.isLiked) playlist,
    ];

    final archive = Archive()
      ..addFile(
        _jsonEntry(manifestEntry, {
          'format': formatVersion,
          'protocol': syncProtocolVersion,
          'exportedAt': DateTime.now().toUtc().toIso8601String(),
          'deviceId': _settings.value.deviceId,
          'deviceName': _settings.value.deviceName,
          'trackCount': tracks.length,
          'playlistCount': playlists.length,
        }),
      )
      ..addFile(
        _jsonEntry(tracksEntry, {
          'tracks': [for (final track in tracks) track.toSyncJson()],
        }),
      )
      ..addFile(
        _jsonEntry(playlistsEntry, {
          'playlists': [
            for (final playlist in playlists) playlist.toSyncJson(),
          ],
        }),
      );

    final bytes = ZipEncoder().encodeBytes(archive);
    log.info(
      _tag,
      'exported ${tracks.length} tracks and ${playlists.length} playlists '
      '(${bytes.length} bytes)',
    );
    return bytes;
  }

  /// A file name that sorts by date and says which library it came from.
  String suggestedFileName() {
    final now = DateTime.now();
    String two(int value) => value.toString().padLeft(2, '0');
    return 'xplay-library-${now.year}-${two(now.month)}-${two(now.day)}.zip';
  }

  // ----------------------------------------------------------------- import

  /// Merges [bytes] into this library.
  ///
  /// [what] is the file name, used only in error messages.
  ///
  /// Runs in one transaction: an archive that turns out to be damaged half way
  /// through leaves the library exactly as it was.
  ArchiveMergeReport merge(Uint8List bytes, {required String what}) {
    final archive = _open(bytes, what);

    final manifest = _readJson(archive, manifestEntry, what);
    if (manifest == null) throw ImportFailure.notALibraryArchive(what: what);

    final format = (manifest['format'] as num?)?.toInt() ?? 0;
    if (format > formatVersion) {
      throw ImportFailure.archiveTooNew(
        format: format,
        supported: formatVersion,
      );
    }

    final trackFile = _readJson(archive, tracksEntry, what);
    final playlistFile = _readJson(archive, playlistsEntry, what);
    if (trackFile == null && playlistFile == null) {
      throw ImportFailure.notALibraryArchive(what: what);
    }

    var skipped = 0;
    final remoteTracks = <Track>[];
    for (final raw in (trackFile?['tracks'] as List<Object?>? ?? const [])) {
      if (raw is! Map) {
        skipped++;
        continue;
      }
      try {
        remoteTracks.add(Track.fromSyncJson(raw.cast<String, Object?>()));
      } on Object {
        // One unreadable row must not cost the user the other nine hundred.
        skipped++;
      }
    }

    final remotePlaylists = <Playlist>[];
    for (final raw
        in (playlistFile?['playlists'] as List<Object?>? ?? const [])) {
      if (raw is! Map) continue;
      try {
        remotePlaylists.add(Playlist.fromSyncJson(raw.cast<String, Object?>()));
      } on Object {
        // Counted with the tracks: to the user it is one archive.
        skipped++;
      }
    }

    var tracksAdded = 0;
    var tracksUpdated = 0;
    var recognised = 0;
    var playlistsAdded = 0;
    var playlistsUpdated = 0;

    // Archive id to the id this library knows the same song by. Usually they
    // are equal; they differ exactly when the two libraries were built
    // separately, and then the playlists have to be translated through it.
    final idMap = <String, String>{};

    // Local ids of every song the archive named, tombstones aside: what the
    // download queue is handed once the transaction has committed.
    final arrived = <String>[];

    _database.transaction(() {
      // A local row may only be claimed by one archive row. Two songs in the
      // archive that resolve to the same track here — a duplicated import on
      // the other device — would otherwise be merged into one, and the second
      // one's identity lost; instead the first claims it and the second comes
      // in as itself, where the user can see it and decide.
      final claimedTracks = <String>{};

      for (final remote in remoteTracks) {
        final target = _resolveTrack(remote, claimedTracks);
        final incoming = target.id == remote.id
            ? remote
            : Track.fromSyncJson({...remote.toSyncJson(), 'id': target.id});

        if (!remote.deleted) arrived.add(target.id);

        // `pushBack`: unlike a pull, nothing on the server knows about this
        // change, so the merged row stays dirty and the next sync offers it.
        final changed = _tracks.applyRemote(incoming, pushBack: true);
        if (changed) {
          if (target.exists) {
            tracksUpdated++;
          } else {
            tracksAdded++;
          }
        }

        if (target.id != remote.id) {
          idMap[remote.id] = target.id;
          recognised++;
          // Remember how the other library named this song, so the next
          // archive from it is recognised by its ref rather than re-derived
          // from artist and title.
          final source = remote.source;
          if (source != null && !source.isLocal && !source.needsMatching) {
            _tracks.claimSource(target.id, source);
          }
        }
      }

      final claimedPlaylists = <String>{};

      for (final remote in remotePlaylists) {
        // Liked Songs is rebuilt from the stars below, exactly as it is after
        // a pull. An older archive that carries a copy of it must not write
        // over that.
        if (remote.isLiked || remote.id == Playlist.likedId) continue;

        final target = _resolvePlaylist(remote, claimedPlaylists);
        final incoming = Playlist.fromSyncJson({
          ...remote.toSyncJson(),
          'id': target.id,
          'trackIds': _translateMembership(remote.trackIds, idMap),
        });

        if (_playlists.applyRemote(incoming, pushBack: true)) {
          if (target.exists) {
            playlistsUpdated++;
          } else {
            playlistsAdded++;
          }
        }
      }

      // The stars arrived on the track rows; this is what turns them back into
      // the playlist. Same call the pull path makes, for the same reason.
      if (remoteTracks.isNotEmpty) _playlists.reconcileLiked();
    });

    // After the transaction, not inside it: queuing writes rows of its own and
    // starts the runner, and a transaction is no place to do either — a
    // download that completed while this one was still open would be waiting
    // on it. By here the rows the queue is about to read are committed.
    final notify = onTracksArrived;
    final queued = arrived.isEmpty || notify == null ? 0 : notify(arrived);

    final report = ArchiveMergeReport(
      tracksAdded: tracksAdded,
      tracksUpdated: tracksUpdated,
      tracksRecognised: recognised,
      tracksSkipped: skipped,
      playlistsAdded: playlistsAdded,
      playlistsUpdated: playlistsUpdated,
      tracksQueued: queued,
      exportedAt: DateTime.tryParse(manifest['exportedAt'] as String? ?? ''),
      deviceName: manifest['deviceName'] as String?,
    );

    log.info(
      _tag,
      'merged $what: $tracksAdded new, $tracksUpdated updated, '
      '$recognised recognised, $skipped unreadable; '
      'playlists $playlistsAdded new, $playlistsUpdated updated; '
      '$queued queued for download',
    );
    return report;
  }

  // ------------------------------------------------------------- identity

  /// Which row in *this* library [remote] is, and whether it is already here.
  ///
  /// The id first, which is the only certain answer and the one every library
  /// that has ever shared a server will give. Failing that the source refs,
  /// which are exact but need the two libraries to have found the song in the
  /// same place, and then artist and title, which is the key the Spotify
  /// import de-duplicates on and includes the variant so a slowed edit is
  /// never mistaken for the song it was made from.
  ///
  /// A tombstone is never matched by anything but its id. Applying one deletes
  /// a song, and a guess is not enough to go on for that: an archive whose
  /// deleted rows were matched by name would quietly remove songs the user
  /// still has here. Unrecognised, it comes in as a tombstone of its own,
  /// which costs a row and settles the identity for next time.
  ({String id, bool exists}) _resolveTrack(Track remote, Set<String> claimed) {
    if (_tracks.byId(remote.id) != null) return (id: remote.id, exists: true);
    if (remote.deleted) return (id: remote.id, exists: false);

    final source = remote.source;
    if (source != null && !source.isLocal && !source.needsMatching) {
      final match = _tracks.bySource(source);
      if (match != null && !match.deleted && claimed.add(match.id)) {
        return (id: match.id, exists: true);
      }
    }

    final named = _tracks.byName(
      title: remote.title,
      artist: remote.artist,
      variant: remote.variant,
    );
    if (named != null && claimed.add(named.id)) {
      return (id: named.id, exists: true);
    }

    return (id: remote.id, exists: false);
  }

  /// The same question for a playlist, answered by id and then by name.
  ///
  /// Deleted playlists are left to their ids for the reason tombstoned tracks
  /// are: a name is not enough to delete somebody's playlist on.
  ({String id, bool exists}) _resolvePlaylist(
    Playlist remote,
    Set<String> claimed,
  ) {
    if (_playlists.byId(remote.id) != null) {
      return (id: remote.id, exists: true);
    }
    if (remote.deleted) return (id: remote.id, exists: false);

    final named = _playlists.byName(remote.name);
    if (named != null && claimed.add(named.id)) {
      return (id: named.id, exists: true);
    }
    return (id: remote.id, exists: false);
  }

  /// Membership, translated into this library's ids.
  ///
  /// Ids that name nothing are dropped. A pull cannot do that — the track may
  /// be on a page that has not arrived yet — but an archive is whole by the
  /// time this runs, so an id still unaccounted for refers to a song that is
  /// genuinely not here, and leaving it in would only leave the playlist
  /// claiming a length it cannot show.
  List<String> _translateMembership(
    List<String> trackIds,
    Map<String, String> idMap,
  ) {
    if (trackIds.isEmpty) return const [];
    final translated = [for (final id in trackIds) idMap[id] ?? id];
    final live = {
      for (final track in _tracks.byIds(translated))
        if (!track.deleted) track.id,
    };
    final seen = <String>{};
    return [
      for (final id in translated)
        if (live.contains(id) && seen.add(id)) id,
    ];
  }

  // ------------------------------------------------------------- plumbing

  Archive _open(Uint8List bytes, String what) {
    try {
      return ZipDecoder().decodeBytes(bytes);
    } on Object catch (error) {
      log.warn(_tag, 'could not open $what: $error');
      throw ImportFailure.notALibraryArchive(what: what);
    }
  }

  /// Reads one of the archive's JSON entries.
  ///
  /// Matched on the trailing path so an archive somebody unpacked and zipped
  /// again — which puts everything inside a folder — still reads.
  static Map<String, Object?>? _readJson(
    Archive archive,
    String name,
    String what,
  ) {
    for (final entry in archive.files) {
      if (!entry.isFile) continue;
      if (entry.name != name && !entry.name.endsWith('/$name')) continue;
      if (entry.size > _maxEntryBytes) {
        throw ImportFailure.notALibraryArchive(what: what);
      }
      final bytes = entry.readBytes();
      if (bytes == null) return null;
      try {
        final decoded = jsonDecode(
          const Utf8Decoder(allowMalformed: true).convert(bytes),
        );
        if (decoded is Map) return decoded.cast<String, Object?>();
      } on FormatException {
        return null;
      }
      return null;
    }
    return null;
  }

  static ArchiveFile _jsonEntry(String name, Map<String, Object?> json) =>
      ArchiveFile.string(name, const JsonEncoder.withIndent('  ').convert(json));
}
