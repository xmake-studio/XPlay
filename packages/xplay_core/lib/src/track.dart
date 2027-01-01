import 'package:meta/meta.dart';

import 'audio_quality.dart';

/// Which flavour of a song this record is.
///
/// Drives the "find other versions" button: given a track, XPlay searches its
/// sources for the variants it does not have yet.
enum TrackVariant {
  original('Original', ''),
  instrumental('Instrumental', 'instrumental'),
  slowed('Slowed + reverb', 'slowed reverb'),
  spedUp('Sped up', 'sped up'),
  nightcore('Nightcore', 'nightcore'),
  remix('Remix', 'remix'),
  cover('Cover', 'cover'),
  acoustic('Acoustic', 'acoustic'),
  live('Live', 'live'),
  extended('Extended', 'extended mix');

  const TrackVariant(this.label, this.searchTerm);

  final String label;

  /// Appended to "<artist> <title>" when searching sources for this variant.
  final String searchTerm;

  bool get isOriginal => this == TrackVariant.original;

  /// The variants offered behind the "other versions" button, in display order.
  static const List<TrackVariant> browsable = [
    TrackVariant.instrumental,
    TrackVariant.slowed,
    TrackVariant.spedUp,
    TrackVariant.remix,
    TrackVariant.cover,
    TrackVariant.acoustic,
    TrackVariant.live,
    TrackVariant.nightcore,
  ];

  static TrackVariant fromName(String? name) => TrackVariant.values.firstWhere(
        (variant) => variant.name == name,
        orElse: () => TrackVariant.original,
      );
}

/// Where a track's audio came from.
@immutable
class SourceRef {
  const SourceRef({
    required this.provider,
    required this.id,
    this.url,
  });

  /// Provider key as registered in the source registry: `youtube`, `spotify`,
  /// `archive`, `jamendo`, `local`.
  final String provider;

  /// Provider-scoped identifier, e.g. a YouTube video id.
  final String id;

  /// Canonical web URL, kept so the user can open the original.
  final String? url;

  static const SourceRef local = SourceRef(provider: 'local', id: 'file');

  /// Provider key for a track that is known by name but has no audio source
  /// yet, so one has to be found for it at download time.
  ///
  /// Spotify entries arrive in this shape naturally — a track list and nothing
  /// to download — and so do the songs read out of a compilation's description
  /// when the user asks for the track list without the video. Both are matched
  /// to a real source by the download queue rather than at import time, which
  /// is what keeps pasting a 200-track playlist instant.
  static const String pendingProvider = 'lookup';

  /// Builds a ref for a track whose audio still has to be found.
  ///
  /// [id] must be unique per track rather than shared with its siblings: a
  /// shared base id is how the queue recognises tracks cut out of one
  /// recording, and these are the opposite of that — each one is deliberately
  /// going to end up as its own separate file.
  static SourceRef pending(String id) =>
      SourceRef(provider: pendingProvider, id: id);

  bool get isLocal => provider == 'local';

  /// True when this track still needs a downloadable source found for it.
  bool get needsMatching => provider == pendingProvider;

  /// The provider's own identifier, without any XPlay-added suffix.
  ///
  /// Tracks split out of one long video all share a single source video but
  /// need distinct ids, so their ids carry a `#<startSeconds>` suffix. This
  /// strips it, which is what the extractor must be given.
  String get baseId {
    final hash = id.indexOf('#');
    return hash < 0 ? id : id.substring(0, hash);
  }

  /// True when this refers to a slice of a longer recording.
  bool get isClip => id.contains('#');

  /// Builds the ref for a chapter starting at [start] within this source.
  SourceRef clipAt(Duration start) => SourceRef(
        provider: provider,
        id: '$baseId#${start.inSeconds}',
        url: url,
      );

  Map<String, Object?> toJson() => {
        'provider': provider,
        'id': id,
        if (url != null) 'url': url,
      };

  static SourceRef fromJson(Map<String, Object?> json) => SourceRef(
        provider: json['provider']! as String,
        id: json['id']! as String,
        url: json['url'] as String?,
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is SourceRef && other.provider == provider && other.id == id);

  @override
  int get hashCode => Object.hash(provider, id);

  @override
  String toString() => '$provider:$id';
}

/// The downloaded file behind a track. Null on a track that is metadata-only.
///
/// [relativePath] is deliberately relative to the app's media root so the whole
/// library stays portable between machines and survives the media root moving.
@immutable
class LocalAudio {
  const LocalAudio({
    required this.relativePath,
    required this.codec,
    required this.bitrateKbps,
    required this.sizeBytes,
    required this.quality,
    required this.downloadedAt,
    this.sampleRate = 48000,
    this.channels = 2,
    this.clipStart,
    this.clipEnd,
    this.loudnessLufs,
    this.peak,
  });

  final String relativePath;
  final AudioCodec codec;
  final int bitrateKbps;
  final int sizeBytes;
  final AudioQuality quality;
  final DateTime downloadedAt;
  final int sampleRate;
  final int channels;

  /// Integrated loudness of this file in LUFS, measured once against EBU R128,
  /// or null while nobody has measured it.
  ///
  /// On [LocalAudio] rather than on [Track] because it is a fact about *this
  /// file* — a re-download at a different quality, or a different recording
  /// picked from the source list, is a different measurement — and because
  /// everything on this class is deliberately left out of the sync payload.
  /// Another device has its own copy of the audio and measures it itself.
  ///
  /// See [Loudness] for what the number is turned into at playback.
  final double? loudnessLufs;

  /// Highest sample in the file as a linear amplitude, from the same pass.
  ///
  /// Kept because it is what says how much of a boost the file can take
  /// without clipping; see [Loudness.safeGainDbFor].
  final double? peak;

  /// Start of this track within [relativePath], for tracks split out of one
  /// long recording. Null means the file is the whole track.
  ///
  /// Splitting this way means a two-hour mix is downloaded and stored exactly
  /// once no matter how many songs are cut from it, and no transcoding or
  /// bundled encoder is involved — playback simply starts and stops at the
  /// right offsets.
  final Duration? clipStart;
  final Duration? clipEnd;

  bool get isClip => clipStart != null || clipEnd != null;

  /// Playable length: the clip's span, or the whole file when not clipped.
  Duration? get clipDuration {
    final start = clipStart;
    final end = clipEnd;
    if (start == null || end == null || end <= start) return null;
    return end - start;
  }

  Map<String, Object?> toJson() => {
        'path': relativePath,
        'codec': codec.name,
        'bitrate': bitrateKbps,
        'size': sizeBytes,
        'quality': quality.id,
        'downloadedAt': downloadedAt.toUtc().toIso8601String(),
        'sampleRate': sampleRate,
        'channels': channels,
        if (loudnessLufs != null) 'loudnessLufs': loudnessLufs,
        if (peak != null) 'peak': peak,
        if (clipStart != null) 'clipStartMs': clipStart!.inMilliseconds,
        if (clipEnd != null) 'clipEndMs': clipEnd!.inMilliseconds,
      };

  static LocalAudio fromJson(Map<String, Object?> json) => LocalAudio(
        relativePath: json['path']! as String,
        codec: AudioCodec.fromName(json['codec'] as String?),
        bitrateKbps: (json['bitrate'] as num?)?.toInt() ?? 0,
        sizeBytes: (json['size'] as num?)?.toInt() ?? 0,
        quality: AudioQuality.fromId(json['quality'] as String?),
        downloadedAt:
            DateTime.parse(json['downloadedAt']! as String).toUtc(),
        sampleRate: (json['sampleRate'] as num?)?.toInt() ?? 48000,
        channels: (json['channels'] as num?)?.toInt() ?? 2,
        loudnessLufs: (json['loudnessLufs'] as num?)?.toDouble(),
        peak: (json['peak'] as num?)?.toDouble(),
        clipStart: json['clipStartMs'] == null
            ? null
            : Duration(milliseconds: (json['clipStartMs']! as num).toInt()),
        clipEnd: json['clipEndMs'] == null
            ? null
            : Duration(milliseconds: (json['clipEndMs']! as num).toInt()),
      );
}

/// A song in the library.
///
/// Immutable by design: every mutation goes through [copyWith] and produces a
/// new record with a fresh [updatedAt], which is what makes delta sync with the
/// server straightforward.
@immutable
class Track {
  const Track({
    required this.id,
    required this.title,
    required this.artist,
    required this.duration,
    required this.addedAt,
    required this.updatedAt,
    this.album,
    this.additionalArtists = const [],
    this.trackNumber,
    this.year,
    this.genres = const {},
    this.moods = const {},
    this.variant = TrackVariant.original,
    this.parentTrackId,
    this.source,
    this.audio,
    this.artworkPath,
    this.artworkUrl,
    this.favorite = false,
    this.favoriteChangedAt,
    this.playCount = 0,
    this.lastPlayedAt,
    this.deleted = false,
  });

  /// Locally generated UUID. Stable across devices once synced.
  final String id;

  final String title;

  /// Display artist. [additionalArtists] holds features and collaborators.
  final String artist;
  final List<String> additionalArtists;

  final String? album;
  final int? trackNumber;
  final int? year;
  final Duration duration;

  final Set<String> genres;
  final Set<String> moods;

  final TrackVariant variant;

  /// For a variant, the id of the original track it belongs to.
  final String? parentTrackId;

  final SourceRef? source;

  /// Null means the track is known but not downloaded yet.
  final LocalAudio? audio;

  /// Cached cover art on disk, relative to the artwork directory.
  final String? artworkPath;
  final String? artworkUrl;

  final bool favorite;
  final DateTime? favoriteChangedAt;
  final int playCount;
  final DateTime? lastPlayedAt;

  final DateTime addedAt;

  /// Last local modification, in UTC. The sync protocol orders by this.
  final DateTime updatedAt;

  /// Tombstone flag. Deleted rows are kept until both sides have seen them.
  final bool deleted;

  bool get isDownloaded => audio != null;

  /// `Artist - Title`, the form used for source searches and file names.
  String get searchKey => '$artist - $title';

  String get displayArtist => additionalArtists.isEmpty
      ? artist
      : '$artist, ${additionalArtists.join(', ')}';

  Track copyWith({
    String? title,
    String? artist,
    List<String>? additionalArtists,
    Object? album = _unset,
    Object? trackNumber = _unset,
    Object? year = _unset,
    Duration? duration,
    Set<String>? genres,
    Set<String>? moods,
    TrackVariant? variant,
    Object? parentTrackId = _unset,
    Object? source = _unset,
    Object? audio = _unset,
    Object? artworkPath = _unset,
    Object? artworkUrl = _unset,
    bool? favorite,
    DateTime? favoriteChangedAt,
    int? playCount,
    Object? lastPlayedAt = _unset,
    DateTime? addedAt,
    bool? deleted,
    DateTime? updatedAt,
  }) =>
      Track(
        id: id,
        title: title ?? this.title,
        artist: artist ?? this.artist,
        additionalArtists: additionalArtists ?? this.additionalArtists,
        album: album == _unset ? this.album : album as String?,
        trackNumber:
            trackNumber == _unset ? this.trackNumber : trackNumber as int?,
        year: year == _unset ? this.year : year as int?,
        duration: duration ?? this.duration,
        genres: genres ?? this.genres,
        moods: moods ?? this.moods,
        variant: variant ?? this.variant,
        parentTrackId: parentTrackId == _unset
            ? this.parentTrackId
            : parentTrackId as String?,
        source: source == _unset ? this.source : source as SourceRef?,
        audio: audio == _unset ? this.audio : audio as LocalAudio?,
        artworkPath:
            artworkPath == _unset ? this.artworkPath : artworkPath as String?,
        artworkUrl:
            artworkUrl == _unset ? this.artworkUrl : artworkUrl as String?,
        favorite: favorite ?? this.favorite,
        favoriteChangedAt: favoriteChangedAt ?? this.favoriteChangedAt,
        playCount: playCount ?? this.playCount,
        lastPlayedAt: lastPlayedAt == _unset
            ? this.lastPlayedAt
            : lastPlayedAt as DateTime?,
        addedAt: addedAt ?? this.addedAt,
        updatedAt: updatedAt ?? DateTime.now().toUtc(),
        deleted: deleted ?? this.deleted,
      );

  /// Sync payload. Deliberately excludes [audio] and [artworkPath]: file
  /// locations are per-device and never travel between clients.
  Map<String, Object?> toSyncJson() => {
        'id': id,
        'title': title,
        'artist': artist,
        if (additionalArtists.isNotEmpty)
          'additionalArtists': additionalArtists,
        if (album != null) 'album': album,
        if (trackNumber != null) 'trackNumber': trackNumber,
        if (year != null) 'year': year,
        'durationMs': duration.inMilliseconds,
        if (genres.isNotEmpty) 'genres': genres.toList(),
        if (moods.isNotEmpty) 'moods': moods.toList(),
        'variant': variant.name,
        if (parentTrackId != null) 'parentTrackId': parentTrackId,
        if (source != null) 'source': source!.toJson(),
        if (artworkUrl != null) 'artworkUrl': artworkUrl,
        'favorite': favorite,
        if (favoriteChangedAt != null)
          'favoriteChangedAt': favoriteChangedAt!.toUtc().toIso8601String(),
        'playCount': playCount,
        if (lastPlayedAt != null)
          'lastPlayedAt': lastPlayedAt!.toUtc().toIso8601String(),
        'addedAt': addedAt.toUtc().toIso8601String(),
        'updatedAt': updatedAt.toUtc().toIso8601String(),
        'deleted': deleted,
      };

  static Track fromSyncJson(Map<String, Object?> json) => Track(
        id: json['id']! as String,
        title: json['title']! as String,
        artist: json['artist']! as String,
        additionalArtists: (json['additionalArtists'] as List<Object?>?)
                ?.cast<String>()
                .toList() ??
            const [],
        album: json['album'] as String?,
        trackNumber: (json['trackNumber'] as num?)?.toInt(),
        year: (json['year'] as num?)?.toInt(),
        duration: Duration(
          milliseconds: (json['durationMs'] as num?)?.toInt() ?? 0,
        ),
        genres:
            (json['genres'] as List<Object?>?)?.cast<String>().toSet() ?? const {},
        moods:
            (json['moods'] as List<Object?>?)?.cast<String>().toSet() ?? const {},
        variant: TrackVariant.fromName(json['variant'] as String?),
        parentTrackId: json['parentTrackId'] as String?,
        source: json['source'] == null
            ? null
            : SourceRef.fromJson(
                (json['source']! as Map).cast<String, Object?>(),
              ),
        artworkUrl: json['artworkUrl'] as String?,
        favoriteChangedAt: DateTime.tryParse(
          json['favoriteChangedAt'] as String? ?? '',
        )?.toUtc(),
        favorite: json['favorite'] as bool? ?? false,
        playCount: (json['playCount'] as num?)?.toInt() ?? 0,
        lastPlayedAt: json['lastPlayedAt'] == null
            ? null
            : DateTime.parse(json['lastPlayedAt']! as String).toUtc(),
        addedAt: DateTime.parse(json['addedAt']! as String).toUtc(),
        updatedAt: DateTime.parse(json['updatedAt']! as String).toUtc(),
        deleted: json['deleted'] as bool? ?? false,
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is Track && other.id == id);

  @override
  int get hashCode => id.hashCode;

  @override
  String toString() => 'Track($id, $artist - $title)';
}

/// Sentinel that lets [Track.copyWith] tell "not provided" from "set to null".
const Object _unset = Object();
