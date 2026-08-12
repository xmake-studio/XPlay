import 'package:meta/meta.dart';

/// How a playlist entered the library. Kept so the UI can offer "re-sync from
/// source" only where that makes sense, and so imports are re-runnable.
enum PlaylistOrigin {
  manual('Created here'),
  spotify('Imported from Spotify'),
  youtube('Imported from YouTube'),
  chapters('Split from a single video'),
  folder('Imported from a folder');

  const PlaylistOrigin(this.label);

  final String label;

  /// Whether re-running the original import can refresh this playlist.
  bool get isRefreshable =>
      this == PlaylistOrigin.spotify || this == PlaylistOrigin.youtube;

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
    this.deleted = false,
  });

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
  final bool deleted;

  int get length => trackIds.length;

  bool get isEmpty => trackIds.isEmpty;

  Playlist copyWith({
    String? name,
    Object? description = _unset,
    List<String>? trackIds,
    PlaylistOrigin? origin,
    Object? sourceUrl = _unset,
    Object? artworkPath = _unset,
    Object? artworkUrl = _unset,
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

  Playlist withTracksAppended(Iterable<String> ids) =>
      copyWith(trackIds: [...trackIds, ...ids]);

  /// Removes every occurrence of [trackId].
  Playlist withoutTrack(String trackId) => copyWith(
        trackIds: trackIds.where((id) => id != trackId).toList(),
      );

  Map<String, Object?> toSyncJson() => {
        'id': id,
        'name': name,
        if (description != null) 'description': description,
        'trackIds': trackIds,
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
        origin: PlaylistOrigin.fromName(json['origin'] as String?),
        sourceUrl: json['sourceUrl'] as String?,
        artworkUrl: json['artworkUrl'] as String?,
        createdAt: DateTime.parse(json['createdAt']! as String).toUtc(),
        updatedAt: DateTime.parse(json['updatedAt']! as String).toUtc(),
        deleted: json['deleted'] as bool? ?? false,
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is Playlist && other.id == id);

  @override
  int get hashCode => id.hashCode;

  @override
  String toString() => 'Playlist($id, $name, ${trackIds.length} tracks)';
}

const Object _unset = Object();
