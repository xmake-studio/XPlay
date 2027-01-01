import 'package:xplay_core/xplay_core.dart';

import '../sources/source_models.dart';
import '../sources/source_registry.dart';
import '../sources/spotify_source.dart';
import '../sources/title_parser.dart';

/// A track list the browser extension read off a streaming service's page.
///
/// Names only: these services serve their audio encrypted, so what arrives is
/// what a pasted Spotify link gives — songs to be matched to a source that
/// does have audio when their download starts.
class PageList {
  const PageList({
    required this.kind,
    required this.origin,
    required this.title,
    required this.url,
    required this.tracks,
    this.author,
    this.artworkUrl,
    this.isCollection = true,
  });

  final LinkKind kind;
  final PlaylistOrigin origin;
  final String title;
  final String url;
  final String? author;
  final String? artworkUrl;

  /// A playlist or an album, as opposed to one track.
  final bool isCollection;
  final List<SourceTrack> tracks;

  /// The services read this way. The name is the provider id tracks keep.
  static const Map<String, (LinkKind, PlaylistOrigin)> services = {
    'spotify': (LinkKind.spotifyPlaylist, PlaylistOrigin.spotify),
    'yandexmusic': (LinkKind.yandexMusic, PlaylistOrigin.yandexMusic),
    'zvuk': (LinkKind.zvuk, PlaylistOrigin.zvuk),
  };

  /// Reads what the extension sent, or throws a [ValidationFailure].
  static PageList parse(Map<String, Object?> json) {
    final service = _text(json['service']);
    final known = services[service];
    if (service == null || known == null) {
      throw const ValidationFailure(
          field: 'The service', problem: 'is not one XPlay knows');
    }
    final seen = <String>{};
    final entries = json['tracks'];
    final tracks = [
      if (entries is List)
        for (final entry in entries)
          if (entry is Map)
            if (_track(service, entry.cast<String, Object?>()) case final track?)
              if (seen.add(track.ref.id)) track,
    ];
    if (tracks.isEmpty) {
      throw const ValidationFailure(
          field: 'The page', problem: 'has no songs on it');
    }
    return PageList(
      kind: known.$1,
      origin: known.$2,
      title: _text(json['title']) ?? tracks.first.title,
      url: _text(json['url']) ?? '',
      author: _text(json['author']),
      artworkUrl: _text(json['artworkUrl']),
      isCollection: json['isCollection'] != false,
      tracks: tracks,
    );
  }

  static SourceTrack? _track(String service, Map<String, Object?> json) {
    final id = _text(json['id']);
    final title = _text(json['title']);
    if (id == null || title == null) return null;
    final artists = [
      if (json['artists'] case final List<Object?> list)
        for (final artist in list) ?_text(artist),
    ];
    // An edition some services keep apart from the title: "Live", "Remix".
    final version = _text(json['version']);
    final parsed = TitleParser.parse(title);
    // The artist is stated separately, so " - " in a title is just a title.
    final split = parsed.artist != 'Unknown artist';
    return SourceTrack(
      ref: SourceRef(provider: service, id: id, url: _text(json['url'])),
      title: split ? title : parsed.title,
      artist: artists.isEmpty ? 'Unknown artist' : artists.first,
      featuring: {
        ...artists.skip(1),
        if (!split) ...parsed.featuring,
      }.toList(),
      album: _text(json['album']),
      duration: Duration(
        milliseconds: (json['durationMs'] as num?)?.round() ?? 0,
      ),
      artworkUrl: _text(json['artworkUrl']),
      addedAt: spotifyDate(json['addedAt']),
      variant: TitleParser.detectVariant(
        version == null ? title : '$title ($version)',
      ),
    );
  }

  static String? _text(Object? value) {
    final text = switch (value) {
      final String string => string.trim(),
      final num number => '$number',
      _ => '',
    };
    return text.isEmpty ? null : text;
  }
}
