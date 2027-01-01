import 'package:meta/meta.dart';

/// How a playlist entered the library. Kept so the UI can offer "re-sync from
/// source" only where that makes sense, and so imports are re-runnable.
enum PlaylistOrigin {
  manual('Created here'),
  spotify('Imported from Spotify'),
  youtube('Imported from YouTube'),
  chapters('Split from a single video'),
  folder('Imported from a folder'),
  soundcloud('Imported from SoundCloud'),
  bandcamp('Imported from Bandcamp'),
  audius('Imported from Audius'),
  archive('Imported from the Internet Archive'),
  deezer('Imported from Deezer'),
  yandexMusic('Imported from Yandex Music'),
  zvuk('Imported from Zvuk'),

  /// The one playlist the app owns rather than the user: everything starred,
  /// and nothing else. See [Playlist.likedId].
  liked('Everything you have liked');

  const PlaylistOrigin(this.label);

  final String label;

  /// Whether re-running the original import can refresh this playlist.
  bool get isRefreshable => const {
        PlaylistOrigin.spotify,
        PlaylistOrigin.youtube,
        PlaylistOrigin.soundcloud,
        PlaylistOrigin.bandcamp,
        PlaylistOrigin.audius,
        PlaylistOrigin.archive,
        PlaylistOrigin.deezer,
      }.contains(this);

  static PlaylistOrigin fromName(String? name) =>
      PlaylistOrigin.values.firstWhere(
        (origin) => origin.name == name,
        orElse: () => PlaylistOrigin.manual,
      );
}

/// An ordered collection of tracks.
///
/// Holds ids rather than [Track] objects so a playlist stays cheap to load and
/// so the same track can appear in many playlists without duplication.
@immutable
class Playlist {
  const Playlist({
    required this.id,
    required this.name,
    required this.trackIds,
    required this.createdAt,
    required this.updatedAt,
    this.description,
    this.origin = PlaylistOrigin.manual,
    this.sourceUrl,
    this.artworkPath,
    this.artworkUrl,
    this.lastPlayedAt,
    this.addedDates = const {},
    this.deleted = false,
  });

  /// The id of the app's own Liked Songs playlist.
  ///
  /// Fixed rather than generated, because this playlist is not a thing the user
  /// created: it exists in every library, it is the same one everywhere, and
  /// code that has to recognise it — the sidebar, the star, the Spotify
  /// importer — needs a name for it that does not depend on a lookup.
  static const String likedId = 'liked-songs';

  static const String likedName = 'Liked Songs';

  final String id;
  final String name;
  final String? description;

  /// Ordered track ids. Duplicates are allowed: the same song may legitimately
  /// appear twice in a set.
  final List<String> trackIds;

  final PlaylistOrigin origin;

  /// The URL this was imported from, for refresh and for "open original".
  final String? sourceUrl;

  final String? artworkPath;
  final String? artworkUrl;

  final DateTime createdAt;
  final DateTime updatedAt;

  /// When this playlist was last started, or null if it never has been.
  ///
  /// What the lists of playlists sort on, and deliberately local: it says how
  /// this device has been listened to, so it is absent from [toSyncJson] and a
  /// pull can never reorder somebody else's sidebar.
  final DateTime? lastPlayedAt;

  /// When each track was put in, by track id. Only the ones that are known: an
  /// import that carries no dates leaves its tracks out.
  final Map<String, DateTime> addedDates;

  final bool deleted;

  int get length => trackIds.length;

  bool get isEmpty => trackIds.isEmpty;

  /// Whether this is the app's Liked Songs playlist.
  ///
  /// Its membership is the set of starred tracks and nothing else, so every
  /// way of editing a playlist — adding, removing, reordering, renaming,
  /// deleting — is closed on it. The star is the only control it has.
  bool get isLiked => origin == PlaylistOrigin.liked;

  Playlist copyWith({
    String? name,
    Object? description = _unset,
    List<String>? trackIds,
    PlaylistOrigin? origin,
    Object? sourceUrl = _unset,
    Object? artworkPath = _unset,
    Object? artworkUrl = _unset,
    Map<String, DateTime>? addedDates,
    bool? deleted,
    DateTime? updatedAt,
  }) =>
      Playlist(
        id: id,
        name: name ?? this.name,
        description:
            description == _unset ? this.description : description as String?,
        trackIds: trackIds ?? this.trackIds,
        origin: origin ?? this.origin,
        sourceUrl: sourceUrl == _unset ? this.sourceUrl : sourceUrl as String?,
        artworkPath:
            artworkPath == _unset ? this.artworkPath : artworkPath as String?,
        artworkUrl:
            artworkUrl == _unset ? this.artworkUrl : artworkUrl as String?,
        createdAt: createdAt,
        updatedAt: updatedAt ?? DateTime.now().toUtc(),
        lastPlayedAt: lastPlayedAt,
        addedDates: addedDates ?? this.addedDates,
        deleted: deleted ?? this.deleted,
      );

  /// Returns a copy with the track at [from] moved to [to].
  ///
  /// Used by drag-to-reorder. Out-of-range indices are clamped rather than
  /// throwing, because reorder callbacks are inherently racy with list updates.
  Playlist reorder(int from, int to) {
    if (trackIds.isEmpty) return this;
    final source = from.clamp(0, trackIds.length - 1);
    final updated = List<String>.of(trackIds);
    final moved = updated.removeAt(source);
    updated.insert(to.clamp(0, updated.length), moved);
    return copyWith(trackIds: updated);
  }

  Playlist withTracksAppended(Iterable<String> ids) {
    final now = DateTime.now().toUtc();
    return copyWith(
      trackIds: [...trackIds, ...ids],
      addedDates: {for (final id in ids) id: now, ...addedDates},
    );
  }

  /// Removes every occurrence of [trackId].
  Playlist withoutTrack(String trackId) => copyWith(
        trackIds: trackIds.where((id) => id != trackId).toList(),
      );

  Map<String, Object?> toSyncJson() => {
        'id': id,
        'name': name,
        if (description != null) 'description': description,
        'trackIds': trackIds,
        if (addedDates.isNotEmpty)
          'addedDates': {
            for (final id in trackIds)
              if (addedDates[id] case final date?)
                id: date.toUtc().toIso8601String(),
          },
        'origin': origin.name,
        if (sourceUrl != null) 'sourceUrl': sourceUrl,
        if (artworkUrl != null) 'artworkUrl': artworkUrl,
        'createdAt': createdAt.toUtc().toIso8601String(),
        'updatedAt': updatedAt.toUtc().toIso8601String(),
        'deleted': deleted,
      };

  static Playlist fromSyncJson(Map<String, Object?> json) => Playlist(
        id: json['id']! as String,
        name: json['name']! as String,
        description: json['description'] as String?,
        trackIds:
            (json['trackIds'] as List<Object?>?)?.cast<String>().toList() ??
                const [],
        addedDates: datesFromJson(json['addedDates']),
        origin: PlaylistOrigin.fromName(json['origin'] as String?),
        sourceUrl: json['sourceUrl'] as String?,
        artworkUrl: json['artworkUrl'] as String?,
        createdAt: DateTime.parse(json['createdAt']! as String).toUtc(),
        updatedAt: DateTime.parse(json['updatedAt']! as String).toUtc(),
        deleted: json['deleted'] as bool? ?? false,
      );

  /// Reads a map of track id to ISO date, skipping what is neither.
  static Map<String, DateTime> datesFromJson(Object? json) => {
        if (json is Map)
          for (final MapEntry(:key, :value) in json.entries)
            if (key is String && value is String)
              if (DateTime.tryParse(value) case final date?) key: date.toUtc(),
      };

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is Playlist && other.id == id);

  @override
  int get hashCode => id.hashCode;

  @override
  String toString() => 'Playlist($id, $name, ${trackIds.length} tracks)';
}

const Object _unset = Object();
