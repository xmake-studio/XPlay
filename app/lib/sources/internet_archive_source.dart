import 'package:http/http.dart' as http;
import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import '../core/ids.dart';
import 'audio_fetch.dart';
import 'http_json.dart';
import 'source_models.dart';
import 'title_parser.dart';
import 'track_source.dart';

/// The Internet Archive: live recordings, netlabels, old records, and the
/// original lossless files.
///
/// A different kind of catalogue from the others. Almost nothing current is
/// here, but what is here is often nowhere else: the Live Music Archive's
/// taping-friendly concerts, whole netlabel back catalogues, digitised 78s and
/// cylinders, radio. And it is served as the uploader left it — very often
/// FLAC, with MP3 and Ogg made from it — with every file's exact size stated,
/// which makes it the one source here that can fill a library losslessly.
///
/// ## Items and files
///
/// The Archive's unit is an *item*: one upload, holding any number of files.
/// An album is one item and each song a file in it, alongside the MP3 and Ogg
/// copies the Archive derived from each original. A track here is therefore a
/// file, named by its item and path, and its streams are that original plus
/// every copy derived from it — so the quality setting chooses between FLAC
/// and MP3 exactly as it chooses between YouTube's itags.
///
/// ## Searching
///
/// Search finds items, and a song is a file, so each search opens the top few
/// items to see what is in them. That is slower than one request and is why
/// this source is off for automatic matching until turned on; pasting an item
/// link always works.
class InternetArchiveSource implements AudioSource {
  InternetArchiveSource({http.Client? httpClient, JsonHttp? json})
    : _injectedHttp = httpClient,
      _json =
          json ?? JsonHttp(serviceName: 'Internet Archive', client: httpClient);

  static const String _tag = 'archive';
  static const String _host = 'archive.org';

  final http.Client? _injectedHttp;
  http.Client? _ownHttp;
  final JsonHttp _json;

  http.Client get _http => _injectedHttp ?? (_ownHttp ??= http.Client());

  /// How many items one search opens.
  static const int _itemsPerSearch = 5;

  /// How long a fetched item listing is reused.
  ///
  /// Importing an album resolves several of its tracks to calibrate the size
  /// estimate, and each download resolves its own. Without this every one of
  /// them re-reads the same listing — which for a large concert item is the
  /// biggest response this source ever gets.
  static const Duration _cacheLife = Duration(minutes: 10);

  static const int _cacheSize = 32;

  final Map<String, ({DateTime at, _Item item})> _cache = {};

  @override
  String get key => 'archive';

  @override
  String get displayName => 'Internet Archive';

  // --------------------------------------------------------------- searching

  @override
  Future<List<SourceTrack>> search(String query, {int limit = 20}) async {
    final terms = _searchTerms(query);
    if (terms.isEmpty) return const [];

    final json = await _json.getObject(
      Uri.https(_host, '/advancedsearch.php', {
        'q': '($terms) AND mediatype:(audio)',
        'fl[]': ['identifier'],
        'rows': '$_itemsPerSearch',
        'page': '1',
        'output': 'json',
      }),
    );

    final docs = (json?['response'] as Map?)?['docs'];
    if (docs is! List) return const [];

    final identifiers = [
      for (final doc in docs)
        if (doc is Map && doc['identifier'] is String)
          doc['identifier']! as String,
    ];

    // Opened together: a search is waited on by a person or by the matcher,
    // and five listings one after another is five round trips of waiting.
    final items = await Future.wait([
      for (final identifier in identifiers) _itemOrNull(identifier),
    ]);

    final wanted = Ids.matchKey(
      query,
    ).split(' ').where((word) => word.length > 2).toSet();

    final results = <SourceTrack>[];
    for (final item in items) {
      if (item == null) continue;
      final tracks = item.tracks;
      for (final track in tracks) {
        // A large item — a two-hour concert, a box set — is mostly songs that
        // are not the one asked for. Short items are kept whole, since the
        // query may have named the album rather than the song.
        if (tracks.length > 3 && !_mentions(track, wanted)) continue;
        results.add(track.track);
      }
    }
    return results.take(limit).toList();
  }

  static bool _mentions(_FileTrack track, Set<String> words) {
    if (words.isEmpty) return true;
    final title = Ids.matchKey(track.track.title).split(' ').toSet();
    return words.any(title.contains);
  }

  /// The query with the characters Lucene gives meaning to taken out.
  ///
  /// A song title is free text, and "AC/DC", "Don't Stop (Remix)" or
  /// "Artist: Title" would otherwise arrive as syntax — at best an error, at
  /// worst a search for something else.
  static String _searchTerms(String query) => query
      .replaceAll(RegExp(r'[:"()\[\]{}^~*?\\/+\-!&|]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  @override
  Future<SourceTrack> details(SourceRef ref) async {
    final (identifier, file) = _split(ref);
    final item = await _item(identifier);
    final track = item.trackFor(file);
    if (track == null) {
      throw SourceFailure.unavailable(title: ref.url ?? ref.id);
    }
    return track.track;
  }

  // -------------------------------------------------------------- streaming

  @override
  Future<List<StreamCandidate>> resolveStreams(SourceRef ref) async {
    final (identifier, file) = _split(ref);
    final item = await _item(identifier);
    final track = item.trackFor(file);
    if (track == null) {
      throw SourceFailure.unavailable(title: ref.url ?? ref.id);
    }

    final seconds = track.track.duration.inMilliseconds / 1000;
    final candidates = <StreamCandidate>[];
    for (final copy in track.copies) {
      final format = _Format.of(copy.format);
      if (format == null) continue;
      final kbps = copy.size > 0 && seconds > 0
          ? (copy.size * 8 / seconds / 1000).round()
          : format.nominalKbps;
      candidates.add(
        StreamCandidate(
          url: _downloadUrl(identifier, copy.name).toString(),
          codec: format.codec,
          bitrateKbps: kbps,
          sizeBytes: copy.size > 0 ? copy.size : (seconds * kbps * 125).round(),
          container: format.container,
          // The Archive states every file's size, to the byte, in the same
          // listing that names it.
          isSizeExact: copy.size > 0,
          providerTag: copy.format,
        ),
      );
    }

    if (candidates.isEmpty) {
      throw SourceFailure.noAudioStream(title: track.track.title);
    }
    return candidates;
  }

  @override
  Stream<List<int>> download(SourceRef ref, StreamCandidate stream) async* {
    final Stream<List<int>> body;
    try {
      body = await AudioFetch.open(
        _http,
        Uri.parse(stream.url),
        service: displayName,
      );
    } on NetworkFailure catch (failure) {
      // Taken down, or restricted since it was listed. The Archive answers
      // both with a refusal and means "not from here".
      if (failure.code == 'network.server.403' ||
          failure.code == 'network.server.404' ||
          failure.code == 'network.server.451') {
        throw SourceFailure.unavailable(title: ref.url ?? ref.id);
      }
      rethrow;
    }
    yield* body;
  }

  static Uri _downloadUrl(String identifier, String file) => Uri(
    scheme: 'https',
    host: _host,
    pathSegments: ['download', identifier, ...file.split('/')],
  );

  // ------------------------------------------------------------- collections

  @override
  bool handles(String url) => parseLink(url) != null;

  @override
  Future<SourceCollection> collection(String url) async {
    final link = parseLink(url);
    if (link == null) throw ImportFailure.unrecognisedLink(input: url);

    final item = await _item(link.identifier);
    if (item.isCollection) {
      throw NotFoundFailure(
        what: 'audio directly in that Internet Archive collection',
        hint:
            'That link is a whole collection of uploads. Open one of them '
            'and paste its link instead.',
      );
    }

    var tracks = [for (final track in item.tracks) track.track];
    // A link to one file in the item imports that file.
    if (link.file != null) {
      final one = item.trackFor(link.file!);
      if (one != null) tracks = [one.track];
    }
    if (tracks.isEmpty) {
      throw NotFoundFailure(
        what: 'any audio in that Internet Archive item',
        hint: 'Some items are listed but only lent to signed-in readers.',
      );
    }

    log.info(_tag, '${link.identifier}: ${tracks.length} tracks');
    return SourceCollection(
      title: item.title ?? link.identifier,
      author: item.creator,
      description: item.description,
      artworkUrl: item.artworkUrl,
      sourceUrl: url,
      tracks: tracks,
      origin: PlaylistOrigin.archive,
    );
  }

  /// The item, and optionally the file, a pasted Archive address names.
  static ({String identifier, String? file})? parseLink(String input) {
    var text = input.trim();
    if (!text.contains('archive.org')) return null;
    if (!text.startsWith('http')) text = 'https://$text';
    final uri = Uri.tryParse(text);
    if (uri == null) return null;

    final host = uri.host.toLowerCase();
    if (host != _host && host != 'www.$_host') return null;

    final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (segments.length < 2) return null;
    if (segments[0] != 'details' && segments[0] != 'download') return null;
    final identifier = segments[1];
    if (!RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(identifier)) return null;

    final file = segments.length > 2 ? segments.skip(2).join('/') : null;
    return (identifier: identifier, file: file);
  }

  // ---------------------------------------------------------------- reading

  /// Refs are `identifier/path`, with a `#` in a file name written `%23` so
  /// the ref's own `#start` convention cannot mistake it for a clip offset.
  static (String, String) _split(SourceRef ref) {
    final raw = ref.baseId;
    final slash = raw.indexOf('/');
    if (slash <= 0) throw SourceFailure.unavailable(title: ref.id);
    return (
      raw.substring(0, slash),
      raw.substring(slash + 1).replaceAll('%23', '#'),
    );
  }

  static SourceRef refFor(String identifier, String file) => SourceRef(
    provider: 'archive',
    id: '$identifier/${file.replaceAll('#', '%23')}',
    url: 'https://$_host/details/$identifier',
  );

  Future<_Item?> _itemOrNull(String identifier) async {
    try {
      return await _item(identifier);
    } on RateLimitFailure {
      rethrow;
    } on XPlayFailure catch (failure) {
      log.debug(_tag, 'could not open $identifier (${failure.code})');
      return null;
    }
  }

  Future<_Item> _item(String identifier) async {
    final cached = _cache[identifier];
    if (cached != null && DateTime.now().difference(cached.at) < _cacheLife) {
      return cached.item;
    }

    final json = await _json.getObject(
      Uri.https(_host, '/metadata/$identifier'),
    );
    // A missing item answers `{}` rather than 404.
    if (json == null || json['metadata'] is! Map) {
      throw SourceFailure.unavailable(title: identifier);
    }
    if (json['is_dark'] == true) {
      throw SourceFailure.unavailable(title: identifier);
    }

    final item = _Item.parse(identifier, json);
    if (_cache.length >= _cacheSize) _cache.remove(_cache.keys.first);
    _cache[identifier] = (at: DateTime.now(), item: item);
    return item;
  }

  @override
  void close() {
    _json.close();
    _ownHttp?.close();
    _ownHttp = null;
    _cache.clear();
  }
}

/// A format the Archive lists, as XPlay stores it.
class _Format {
  const _Format(this.codec, this.container, this.nominalKbps);

  final AudioCodec codec;
  final String container;
  final int nominalKbps;

  /// Null for anything that is not audio XPlay can play: spectrograms,
  /// checksums, torrents, and the Archive's own waveform images.
  static _Format? of(String format) {
    final lower = format.toLowerCase();
    // Names that share a word with an audio format without being audio:
    // "Flac FingerPrint", "Ogg Video", "VBR M3U", "PNG Spectrogram".
    const notAudio = [
      'fingerprint',
      'checksum',
      'spectrogram',
      'video',
      'm3u',
      'image',
      'png',
      'jpeg',
      'torrent',
      'metadata',
      'text',
    ];
    if (notAudio.any(lower.contains)) return null;
    if (lower.contains('flac')) {
      return const _Format(AudioCodec.flac, 'flac', 900);
    }
    if (lower.contains('mp3')) return const _Format(AudioCodec.mp3, 'mp3', 192);
    if (lower.contains('ogg') || lower.contains('vorbis')) {
      return const _Format(AudioCodec.vorbis, 'ogg', 160);
    }
    if (lower.contains('opus')) {
      return const _Format(AudioCodec.opus, 'opus', 128);
    }
    if (lower.contains('apple lossless')) {
      return const _Format(AudioCodec.alac, 'm4a', 900);
    }
    if (lower == 'aac' || lower.contains('mpeg4 audio') || lower == 'm4a') {
      return const _Format(AudioCodec.aac, 'm4a', 192);
    }
    if (lower.contains('wave') || lower.contains('aiff')) {
      return const _Format(AudioCodec.wav, 'wav', 1411);
    }
    return null;
  }
}

/// One file in an item's listing.
class _File {
  const _File({
    required this.name,
    required this.format,
    required this.size,
    required this.json,
  });

  final String name;
  final String format;
  final int size;
  final Map<String, Object?> json;

  String? get original => json['original'] as String?;
  bool get isDerivative => json['source'] == 'derivative';
  String? field(String key) {
    final value = json[key];
    if (value is String && value.trim().isNotEmpty) return value.trim();
    return null;
  }
}

/// One song in an item: the original file, and every copy made from it.
class _FileTrack {
  const _FileTrack({required this.track, required this.copies});

  final SourceTrack track;
  final List<_File> copies;
}

/// One item's listing, read into tracks.
class _Item {
  const _Item({
    required this.tracks,
    required this.isCollection,
    this.title,
    this.creator,
    this.description,
    this.artworkUrl,
  });

  final List<_FileTrack> tracks;
  final bool isCollection;
  final String? title;
  final String? creator;
  final String? description;
  final String? artworkUrl;

  _FileTrack? trackFor(String file) {
    for (final track in tracks) {
      if (track.copies.any((copy) => copy.name == file)) return track;
    }
    return null;
  }

  static _Item parse(String identifier, Map<String, Object?> json) {
    final meta = (json['metadata']! as Map).cast<String, Object?>();
    String? text(Object? value) {
      if (value is String && value.trim().isNotEmpty) return value.trim();
      if (value is List && value.isNotEmpty) return text(value.first);
      return null;
    }

    final itemTitle = text(meta['title']);
    final creator = text(meta['creator']) ?? text(meta['artist']);
    final year = _yearIn(text(meta['year']) ?? text(meta['date']));
    final artwork = 'https://archive.org/services/img/$identifier';

    // Only playable audio, and nothing lent rather than published.
    final files = <String, _File>{};
    final listed = json['files'];
    if (listed is List) {
      for (final entry in listed) {
        if (entry is! Map) continue;
        final file = entry.cast<String, Object?>();
        final name = file['name'] as String?;
        final format = file['format'] as String? ?? '';
        if (name == null || _Format.of(format) == null) continue;
        if (file['private'] == 'true' || file['private'] == true) continue;
        files[name] = _File(
          name: name,
          format: format,
          size: int.tryParse('${file['size'] ?? ''}') ?? 0,
          json: file,
        );
      }
    }

    // Each copy filed under the original it was made from. Followed a few
    // steps, because a derivative can itself have been made from another.
    String rootOf(_File file) {
      var current = file;
      for (var step = 0; step < 3; step++) {
        final original = current.original;
        if (!current.isDerivative || original == null) break;
        final parent = files[original];
        if (parent == null) break;
        current = parent;
      }
      return current.name;
    }

    final groups = <String, List<_File>>{};
    for (final file in files.values) {
      (groups[rootOf(file)] ??= []).add(file);
    }

    final tracks = <({int? number, _FileTrack track})>[];
    for (final group in groups.entries) {
      final root = files[group.key]!;
      String? field(String key) {
        final own = root.field(key);
        if (own != null) return own;
        for (final copy in group.value) {
          final value = copy.field(key);
          if (value != null) return value;
        }
        return null;
      }

      // A file's own artist tag is the authority when it has one; failing
      // that, an "Artist - Song" title; failing that, whoever made the item.
      // A title is only split when the split is where the artist came from.
      final rawTitle = field('title') ?? _titleFromName(root.name);
      final parsed = TitleParser.parse(rawTitle);
      final titleNamesArtist = parsed.artist != 'Unknown artist';
      final fileArtist = field('artist') ?? field('creator');
      final String artist;
      final String title;
      if (fileArtist != null) {
        artist = fileArtist;
        title = titleNamesArtist ? rawTitle : parsed.title;
      } else if (titleNamesArtist) {
        artist = parsed.artist;
        title = parsed.title;
      } else {
        artist = creator ?? 'Unknown artist';
        title = parsed.title;
      }

      tracks.add((
        number: int.tryParse((field('track') ?? '').split('/').first.trim()),
        track: _FileTrack(
          track: SourceTrack(
            ref: InternetArchiveSource.refFor(identifier, root.name),
            title: title,
            artist: artist,
            featuring: parsed.featuring,
            album: field('album') ?? itemTitle,
            duration: _lengthOf(field('length')),
            artworkUrl: artwork,
            year: year,
            variant: parsed.variant,
            uploaderName: creator,
          ),
          // Best first is not required — the queue picks — but the original
          // leads so a caller that takes the first gets the source file.
          copies: [root, ...group.value.where((copy) => copy != root)],
        ),
      ));
    }

    // Track numbers where the uploader gave them, file names otherwise —
    // which on an album are nearly always numbered anyway.
    tracks.sort((a, b) {
      final byNumber = (a.number ?? 1 << 20).compareTo(b.number ?? 1 << 20);
      if (byNumber != 0) return byNumber;
      return a.track.copies.first.name.compareTo(b.track.copies.first.name);
    });

    return _Item(
      tracks: [for (final entry in tracks) entry.track],
      isCollection: meta['mediatype'] == 'collection',
      title: itemTitle,
      creator: creator,
      description: text(meta['description']),
      artworkUrl: artwork,
    );
  }

  /// A file name as a title: no folder, no extension, no leading number.
  static String _titleFromName(String name) {
    final base = name.split('/').last;
    final dot = base.lastIndexOf('.');
    final bare = dot > 0 ? base.substring(0, dot) : base;
    return bare
        .replaceFirst(
          RegExp(
            r'^\s*(?:[a-z]?\d{1,3}|d\d+t\d+)[\s._-]+',
            caseSensitive: false,
          ),
          '',
        )
        .replaceAll('_', ' ')
        .trim();
  }

  /// `length` is written either in seconds or as a clock.
  static Duration _lengthOf(String? raw) {
    if (raw == null) return Duration.zero;
    if (raw.contains(':')) {
      var seconds = 0.0;
      for (final part in raw.split(':')) {
        seconds = seconds * 60 + (double.tryParse(part) ?? 0);
      }
      return Duration(milliseconds: (seconds * 1000).round());
    }
    final seconds = double.tryParse(raw);
    return seconds == null
        ? Duration.zero
        : Duration(milliseconds: (seconds * 1000).round());
  }

  static int? _yearIn(String? text) {
    if (text == null) return null;
    final match = RegExp(r'\b(1[89]|20)\d{2}\b').firstMatch(text);
    return match == null ? null : int.parse(match.group(0)!);
  }
}
