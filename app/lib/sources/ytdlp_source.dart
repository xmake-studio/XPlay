import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import 'source_models.dart';
import 'title_parser.dart';
import 'track_source.dart';

/// One site reached through yt-dlp.
///
/// yt-dlp is one program with about eighteen hundred extractors in it, and
/// they all speak the same JSON. So the adapter is written once and a site is
/// a handful of strings: what to call it, and what to put in front of a search
/// query. Adding Mixcloud or Audiomack after this is four lines, not a file.
class YtDlpSite {
  const YtDlpSite({
    required this.key,
    required this.displayName,
    required this.searchPrefix,
    this.searchable = true,
  });

  /// Stored in [SourceRef.provider], so it must never change once a library
  /// has downloads recorded against it.
  final String key;

  final String displayName;

  /// yt-dlp's own search scheme, without the count — `bcsearch`, `scsearch`,
  /// `ytsearch`. The count and the query are appended.
  final String searchPrefix;

  /// False for a site whose extractor reads links but cannot search.
  ///
  /// Such a source still earns its place: it resolves and downloads anything
  /// the user pastes, and the matcher simply never asks it a question.
  final bool searchable;

  /// YouTube, read by yt-dlp instead of by XPlay's own extractor.
  ///
  /// A second route to the same catalogue, registered last and only when
  /// yt-dlp is installed. Its own key, not `youtube`: a ref has to say which
  /// implementation fetched it, or a library recorded against this one would
  /// break the day yt-dlp is uninstalled.
  ///
  /// What it is worth is honestly limited, and worth stating because the
  /// obvious hope for it is the wrong one. Measured against a real refusal:
  /// yt-dlp extracts the metadata and the format list perfectly well from an
  /// address YouTube has decided about, and then the media request itself
  /// answers `HTTP Error 403`. That is the same wall
  /// [SourceFailure.verificationRequired] describes — it is applied to the
  /// exit address, and no extractor on either side of it can talk its way
  /// past. So this does not rescue a blocked connection.
  ///
  /// What it does do is put a continuously maintained extractor behind the
  /// ordinary breakages — a signature change, a player update, a new client
  /// requirement — which are the failures that are somebody's to fix rather
  /// than the network's. When those happen, updating yt-dlp is the fix, and
  /// it does not wait for a release of XPlay.
  static const YtDlpSite youtube = YtDlpSite(
    key: 'ytdlp',
    displayName: 'YouTube (yt-dlp)',
    searchPrefix: 'ytsearch',
  );

  /// The Internet Archive. Live recordings, out-of-copyright releases and a
  /// great many uploaded compilations, in whatever format the uploader put
  /// there — often lossless.
  ///
  /// Not registered by default: its extractor has no search scheme, so it can
  /// only ever answer about links somebody pastes. Kept because that is still
  /// worth having and because it is what [searchable] is for.
  static const YtDlpSite archive = YtDlpSite(
    key: 'archive',
    displayName: 'Internet Archive',
    searchPrefix: '',
    searchable: false,
  );
}

/// Finds the yt-dlp executable and says why it could not be found.
///
/// Deliberately not bundled. yt-dlp's value is that it is updated within days
/// of a site changing, and a copy shipped inside XPlay would be as stale as
/// the release it went out with — which is the exact failure mode this whole
/// source exists to avoid. So it is located, not vendored, and a user who
/// never installs it simply has one fewer source.
class YtDlpBinary {
  const YtDlpBinary._(this.path);

  /// Absolute path, or the bare name when it was found on `PATH`.
  final String path;

  static const String _tag = 'yt-dlp';

  /// Whether this platform can run yt-dlp at all.
  ///
  /// Android cannot: yt-dlp is a Python program, and the standalone builds are
  /// desktop executables. A phone falls back to the sources that speak HTTP
  /// directly, which is every other one in the registry.
  static bool get supported =>
      Platform.isWindows || Platform.isLinux || Platform.isMacOS;

  /// Resolves the binary, preferring [configured] over whatever is on `PATH`.
  ///
  /// Returns null when there is nothing to run. Never throws: yt-dlp being
  /// absent is the ordinary case for most installs, not an error.
  static Future<YtDlpBinary?> locate({String? configured}) async {
    if (!supported) return null;

    final candidates = [
      if (configured != null && configured.trim().isNotEmpty) configured.trim(),
      // Beside the app, which is where a user who downloaded the release
      // executable is most likely to have put it.
      _besideExecutable(),
      Platform.isWindows ? 'yt-dlp.exe' : 'yt-dlp',
    ];

    for (final candidate in candidates) {
      if (await _runs(candidate)) {
        log.info(_tag, 'using $candidate');
        return YtDlpBinary._(candidate);
      }
    }

    log.debug(_tag, 'not installed — its sources are unavailable');
    return null;
  }

  static String _besideExecutable() {
    final dir = File(Platform.resolvedExecutable).parent.path;
    return '$dir${Platform.pathSeparator}'
        '${Platform.isWindows ? 'yt-dlp.exe' : 'yt-dlp'}';
  }

  /// Whether [command] answers `--version`.
  ///
  /// A version check rather than a file-exists check: on `PATH` there is no
  /// path to test, and a file that exists but will not execute — the wrong
  /// architecture, a half-finished download — has to be found here rather than
  /// on the first track of an import.
  static Future<bool> _runs(String command) async {
    try {
      final result = await Process.run(command, const ['--version'])
          .timeout(const Duration(seconds: 20));
      return result.exitCode == 0;
    } on Object {
      return false;
    }
  }
}

/// A [TrackSource] backed by the yt-dlp command-line program.
///
/// ## Why a subprocess is worth it
///
/// Every other source in this app is a hand-written extractor, and the YouTube
/// one is two and a half thousand lines that have to be re-fought every time
/// Google changes something. yt-dlp is the same work, done continuously, by
/// people whose whole project it is — and one adapter against it buys the
/// entire list of sites it supports rather than one.
///
/// The costs are real and worth stating plainly:
///
///  * **A process per request.** A search, a resolve and a transfer are three
///    separate runs, and a single-file build spends a good fraction of a
///    second unpacking itself before it does anything. That is why this is a
///    fallback for bulk work rather than the thing behind the search box.
///  * **An external dependency.** Not bundled, on purpose — see [YtDlpBinary].
///  * **Desktop only.** See [YtDlpBinary.supported].
///
/// ## What it does not fix
///
/// Pointing this at YouTube does not make the bot check go away. It is the
/// same catalogue behind the same wall; what changes is who maintains the
/// answer to it, and how quickly a broken one is repaired. Every site in
/// [YtDlpSite] that is *not* YouTube is a different proposition: they do not
/// have a bot check to lose to in the first place.
class YtDlpSource implements TrackSource {
  YtDlpSource({
    required this.site,
    required YtDlpBinary binary,
    String? cookiesPath,
    String? proxy,
  })  : _binary = binary,
        _cookiesPath = cookiesPath,
        _proxy = proxy;

  final YtDlpSite site;
  final YtDlpBinary _binary;

  /// A Netscape `cookies.txt`, passed through to `--cookies`.
  final String? _cookiesPath;

  /// An HTTP proxy, passed through to `--proxy`.
  final String? _proxy;

  static const String _tag = 'yt-dlp';

  /// How long one extraction may take before it is treated as a timeout.
  ///
  /// Generous: yt-dlp retries internally, and a slow site is not a broken one.
  /// Bounded all the same, because a hung child process holds a download slot
  /// that nothing else can use.
  static const Duration _extractTimeout = Duration(seconds: 90);

  @override
  String get key => site.key;

  @override
  String get displayName => site.displayName;

  // --------------------------------------------------------------- searching

  @override
  Future<List<SourceTrack>> search(String query, {int limit = 20}) async {
    if (!site.searchable || query.trim().isEmpty) return const [];

    // Flat, so the search costs one extraction rather than [limit] of them.
    // The entries that come back are thinner for it — several extractors give
    // a title and a URL and nothing else — and that is the right trade: the
    // matcher scores what it is given, and the full record is fetched for the
    // one candidate that wins rather than for the nineteen that lose.
    final json = await _dumpJson([
      '--flat-playlist',
      '${site.searchPrefix}$limit:$query',
    ]);
    // Note the absence of `--no-playlist` here, and its presence everywhere
    // else: a search result *is* a playlist as far as yt-dlp is concerned, and
    // telling it to ignore playlists is telling it to ignore the answer.

    final entries = json?['entries'];
    if (entries is! List) return const [];

    return [
      for (final entry in entries)
        if (entry is Map) ?_toSourceTrack(entry.cast<String, Object?>()),
    ];
  }

  @override
  Future<SourceTrack> details(SourceRef ref) async {
    final json = await _dumpJson(['--no-playlist', _targetFor(ref)]);
    final track = json == null ? null : _toSourceTrack(json);
    if (track == null) throw SourceFailure.unavailable(title: ref.id);
    return track;
  }

  // --------------------------------------------------------------- streaming

  @override
  Future<List<StreamCandidate>> resolveStreams(SourceRef ref) async {
    final json = await _dumpJson(['--no-playlist', _targetFor(ref)]);
    if (json == null) throw SourceFailure.unavailable(title: ref.id);

    final title = json['title'] as String? ?? ref.id;
    final formats = json['formats'];
    if (formats is! List) throw SourceFailure.noAudioStream(title: title);

    final candidates = <StreamCandidate>[];
    for (final entry in formats) {
      if (entry is! Map) continue;
      final format = entry.cast<String, Object?>();
      final candidate = _toCandidate(format);
      if (candidate != null) candidates.add(candidate);
    }

    // A site that offers a single unlabelled stream — Bandcamp's `mp3-128` is
    // one — reports it as a format with no `vcodec` field at all, which the
    // audio-only test above cannot see. Falling back to "whatever it named as
    // the best" is what keeps those working, and it is safe here because the
    // transfer asks yt-dlp for the format by id rather than fetching a URL
    // itself: if the choice were wrong, yt-dlp would extract the audio anyway.
    if (candidates.isEmpty) {
      final best = json['format_id'];
      if (best is String && best.isNotEmpty) {
        candidates.add(
          StreamCandidate(
            url: _targetFor(ref),
            codec: AudioCodec.fromName(json['acodec'] as String?),
            bitrateKbps: (json['abr'] as num?)?.round() ?? 128,
            sizeBytes: 0,
            container: json['ext'] as String? ?? 'mp3',
            isSizeExact: false,
            providerTag: best,
          ),
        );
      }
    }

    if (candidates.isEmpty) throw SourceFailure.noAudioStream(title: title);
    return candidates;
  }

  StreamCandidate? _toCandidate(Map<String, Object?> format) {
    final id = format['format_id'] as String?;
    final acodec = format['acodec'] as String?;
    final vcodec = format['vcodec'] as String?;
    if (id == null || acodec == null || acodec == 'none') return null;
    // Audio only. A muxed stream would work, but it would spend the video's
    // bytes to arrive at the same audio.
    if (vcodec != null && vcodec != 'none') return null;

    final exact = (format['filesize'] as num?)?.toInt();
    final approximate = (format['filesize_approx'] as num?)?.toInt();
    final bitrate = (format['abr'] as num?)?.round() ??
        (format['tbr'] as num?)?.round() ??
        128;

    return StreamCandidate(
      // Not a URL anything here will GET: the transfer re-runs yt-dlp and asks
      // for this format by id. Kept because the interface carries one and a
      // diagnostic that names the real address is worth having.
      url: format['url'] as String? ?? '',
      codec: AudioCodec.fromName(acodec),
      bitrateKbps: bitrate,
      sizeBytes: exact ?? approximate ?? 0,
      container: format['ext'] as String? ?? 'bin',
      sampleRate: (format['asr'] as num?)?.toInt() ?? 48000,
      channels: (format['audio_channels'] as num?)?.toInt() ?? 2,
      isSizeExact: exact != null,
      // What the transfer passes to `-f`, and the reason a candidate that has
      // been sitting in the queue for an hour is still usable: the URL in it
      // has expired by then, and this has not.
      providerTag: id,
    );
  }

  @override
  Stream<List<int>> download(SourceRef ref, StreamCandidate stream) async* {
    final format = stream.providerTag;
    final process = await Process.start(_binary.path, [
      ..._commonArgs,
      '--no-playlist',
      '-f',
      format == null || format.isEmpty ? 'bestaudio/best' : format,
      // Straight to stdout, in one piece. `--no-part` keeps yt-dlp from
      // wanting a scratch file it has nowhere to put, and `--no-progress`
      // keeps its progress bar out of the bytes we are about to read.
      '-o',
      '-',
      '--no-part',
      '--no-progress',
      _targetFor(ref),
    ]);

    // Collected rather than ignored: when the transfer fails this is the only
    // account of why, and yt-dlp writes a legible one.
    final errors = StringBuffer();
    final draining = process.stderr
        .transform(utf8.decoder)
        .listen(errors.write, cancelOnError: false);

    // Whether the caller read this stream to its end. A cancelled download —
    // the user pressed stop, or the queue was paused — unwinds through the
    // `finally` below without the child ever being told, and a yt-dlp left
    // running holds a socket and keeps writing into a pipe nobody is reading.
    var drained = false;
    try {
      yield* process.stdout;
      drained = true;
    } finally {
      unawaited(draining.cancel());
      if (!drained) process.kill();
    }

    final code = await process.exitCode;
    if (code != 0) throw _failureFor(errors.toString(), title: ref.id);
  }

  // ------------------------------------------------------------------ running

  /// Arguments every invocation gets.
  List<String> get _commonArgs => [
        // XPlay decides how this program behaves, not a config file somebody's
        // shell dropped in a home directory. Without this a stray
        // `--extract-audio` or `--output` in `~/.config/yt-dlp` silently
        // rewrites what the download does.
        '--ignore-config',
        '--no-warnings',
        '--socket-timeout',
        '20',
        '--retries',
        '2',
        if (_cookiesPath != null && _cookiesPath.trim().isNotEmpty) ...[
          '--cookies',
          _cookiesPath.trim(),
        ],
        if (_proxy != null && _proxy.trim().isNotEmpty) ...[
          '--proxy',
          _proxy.trim(),
        ],
      ];

  /// Runs yt-dlp and decodes the single JSON object it prints.
  Future<Map<String, Object?>?> _dumpJson(List<String> args) async {
    final ProcessResult result;
    try {
      result = await Process.run(
        _binary.path,
        [..._commonArgs, '--dump-single-json', ...args],
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      ).timeout(_extractTimeout);
    } on TimeoutException catch (error, stackTrace) {
      throw NetworkFailure.timeout(
        what: displayName,
        cause: error,
        stackTrace: stackTrace,
      );
    } on ProcessException catch (error, stackTrace) {
      // The binary was there when it was located and is not there now — it was
      // moved, or an antivirus took it. Reported as the extractor being broken
      // rather than as the site refusing, because nothing about the site is
      // wrong.
      throw SourceFailure.extractorBroken(
        source: displayName,
        cause: error,
        stackTrace: stackTrace,
      );
    }

    if (result.exitCode != 0) {
      throw _failureFor('${result.stderr}', title: args.last);
    }

    final out = '${result.stdout}'.trim();
    if (out.isEmpty) return null;

    try {
      final decoded = jsonDecode(out);
      return decoded is Map ? decoded.cast<String, Object?>() : null;
    } on FormatException catch (error, stackTrace) {
      throw SourceFailure.extractorBroken(
        source: displayName,
        cause: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// What yt-dlp is asked about, for a ref this library already holds.
  ///
  /// The stored URL first: it is what the extractor was given when the track
  /// was found, and it is what will still resolve. The bare id is a fallback
  /// for a row written before a URL was recorded, and works for the extractors
  /// that accept one.
  String _targetFor(SourceRef ref) {
    final url = ref.url;
    if (url != null && url.isNotEmpty) return url;
    return ref.baseId;
  }

  /// Turns yt-dlp's own diagnostics into a failure the rest of the app knows.
  ///
  /// String matching, which is normally the wrong tool and is the right one
  /// here: yt-dlp has no error codes, its messages are stable across releases
  /// because users grep for them, and the alternative is reporting every
  /// distinct problem as the same unexplained refusal.
  XPlayFailure _failureFor(String stderr, {required String title}) {
    final text = stderr.toLowerCase();
    log.debug(_tag, 'failed: ${stderr.trim()}');

    // Matched on the whole phrase rather than on the word "bot", which also
    // appears in "robots.txt" and in half the user agents yt-dlp prints when
    // it is being verbose.
    if (text.contains('sign in to confirm') ||
        text.contains('not a bot') ||
        text.contains('confirm your age')) {
      return SourceFailure.signInRequired(title: title);
    }
    if (text.contains('http error 429') || text.contains('too many requests')) {
      return RateLimitFailure(service: displayName);
    }
    // Metadata extracted, media refused. This is the shape a refused *address*
    // produces, and it is measurably what yt-dlp hits on a blocked connection:
    // the webpage and the player API answer, the format list comes back in
    // full, and the media URL then returns 403 for every video. Reported as
    // the failure that names the real cause and offers the only thing that
    // helps, which is a different exit address.
    if (text.contains('403') || text.contains('forbidden')) {
      return SourceFailure.verificationRequired(title: title);
    }
    if (text.contains('is not available in your country') ||
        text.contains('geo restricted') ||
        text.contains('blocked it in your country')) {
      return SourceFailure.regionBlocked(title: title);
    }
    if (text.contains('age') && text.contains('restricted')) {
      return SourceFailure.ageRestricted(title: title);
    }
    if (text.contains('unable to download webpage') ||
        text.contains('failed to resolve') ||
        text.contains('connection') ||
        text.contains('timed out')) {
      return NetworkFailure.timeout(what: displayName);
    }
    if (text.contains('unsupported url') ||
        text.contains('no video formats') ||
        text.contains('requested format is not available')) {
      return SourceFailure.noAudioStream(title: title);
    }
    if (text.contains('video unavailable') ||
        text.contains('not found') ||
        text.contains('404') ||
        text.contains('has been removed') ||
        text.contains('is private')) {
      return SourceFailure.unavailable(title: title);
    }

    // Anything else is yt-dlp meeting something it did not expect, which for
    // this app means the extractor for that site has stopped working. That is
    // retryable — an updated yt-dlp fixes it without XPlay changing at all.
    return SourceFailure.extractorBroken(source: displayName);
  }

  // ------------------------------------------------------------------ parsing

  SourceTrack? _toSourceTrack(Map<String, Object?> json) {
    final id = json['id'];
    final rawTitle = (json['title'] as String?)?.trim();
    if (id == null || rawTitle == null || rawTitle.isEmpty) return null;

    // Flat search entries and full extractions name the page differently.
    final url = (json['webpage_url'] ?? json['url'] ?? json['original_url'])
        as String?;

    final uploader = (json['uploader'] ??
        json['channel'] ??
        json['artist'] ??
        json['creator']) as String?;

    // yt-dlp reports a length in seconds, and reports none at all for a flat
    // entry on several sites. Zero is carried through as zero rather than
    // guessed at: the matcher treats an unknown length as unknown, and a
    // number invented here would be treated as fact.
    final duration = Duration(
      seconds: (json['duration'] as num?)?.round() ?? 0,
    );

    // Some extractors state the artist and track outright — Bandcamp does, and
    // it is far better than anything parsed out of a title. Where they do not,
    // the title is read the same way a video title is.
    final parsed = TitleParser.parse(rawTitle, uploader: uploader);
    final statedArtist = json['artist'] as String?;
    final statedTitle = json['track'] as String?;

    return SourceTrack(
      ref: SourceRef(provider: key, id: '$id', url: url),
      title: statedTitle?.trim().isNotEmpty == true
          ? statedTitle!.trim()
          : parsed.title,
      artist: statedArtist?.trim().isNotEmpty == true
          ? statedArtist!.trim()
          : parsed.artist,
      featuring: parsed.featuring,
      duration: duration,
      album: json['album'] as String?,
      artworkUrl: json['thumbnail'] as String?,
      description: json['description'] as String?,
      year: _yearOf(json),
      variant: parsed.variant,
      uploaderName: uploader,
      viewCount: (json['view_count'] as num?)?.toInt(),
    );
  }

  static int? _yearOf(Map<String, Object?> json) {
    final year = json['release_year'];
    if (year is num) return year.toInt();
    for (final field in const ['release_date', 'upload_date']) {
      final raw = json[field];
      if (raw is String && raw.length >= 4) {
        final parsed = int.tryParse(raw.substring(0, 4));
        if (parsed != null) return parsed;
      }
    }
    return null;
  }

  @override
  void close() {}
}
