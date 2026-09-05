@Tags(['manual'])
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:sqlite3/sqlite3.dart';
import 'package:xplay/sources/youtube_session.dart';
import 'package:xplay/sources/youtube_source.dart';
import 'package:xplay_core/xplay_core.dart';

/// Asks YouTube, right now, which of its clients is being held to a megabyte.
///
/// [YoutubeSource] serves a signed-in install through `TVHTML5` and an
/// anonymous one through `ANDROID_VR`, and the two are handed different stream
/// URLs. The budget is applied to the URL, so "is this address refused" is
/// really "is this *client* refused", and nothing measured that until now: the
/// signed-in manifest is tried first and the anonymous attempt sits behind it
/// as a fallback for the manifest *failing*, not for its URLs turning out to
/// be capped.
///
/// For each video this asks both clients for the same overrunning range and
/// reads the body rather than the status line, and reports whether the video
/// offers HLS — the route the resolver falls back to when everything direct is
/// capped, and which turns out not to exist for most of this queue.
///
///   flutter test test/manual/budget_probe_test.dart --run-skipped \
///     --dart-define=cookies=D:\XPlay\cookies.txt \
///     --dart-define=library=C:\path\to\library.db
///
/// Or a single video with `--dart-define=video=<id>`.
void main() {
  const cookies = String.fromEnvironment('cookies');
  const library = String.fromEnvironment('library');
  const single = String.fromEnvironment('video');
  const limit = int.fromEnvironment('limit', defaultValue: 8);

  test('signed in versus anonymous, on the videos that are stalling',
      () async {
    final videos = single.isNotEmpty
        ? <(String, String)>[(single, single)]
        : _stalled(library, limit);
    if (videos.isEmpty) {
      _print('pass --dart-define=video=<id> or --dart-define=library=<path>');
      return;
    }

    final signedIn = YoutubeSource(
      sessions: cookies.isEmpty ? null : YoutubeSessionStore(cookies),
    );
    final anonymous = YoutubeSource();
    addTearDown(signedIn.close);
    addTearDown(anonymous.close);
    final client = http.Client();
    addTearDown(client.close);

    var signedInCapped = 0;
    var anonymousCapped = 0;
    var withPlaylist = 0;

    for (final (id, label) in videos) {
      final ref = SourceRef(provider: 'youtube', id: id);
      _print('\n==== $label  ($id)');

      final viaSession = await _measure(signedIn, client, ref);
      final viaAnon = await _measure(anonymous, client, ref);
      final playlist = await _playlistCount(anonymous, ref);

      if (viaSession.capped) signedInCapped++;
      if (viaAnon.capped) anonymousCapped++;
      if (playlist > 0) withPlaylist++;

      _print('  signed in (TVHTML5):   $viaSession');
      _print('  anonymous (ANDROID_VR): $viaAnon');
      _print('  HLS renditions:         $playlist');
    }

    _print('\n================ ${videos.length} videos');
    _print('  capped signed in:  $signedInCapped');
    _print('  capped anonymous:  $anonymousCapped');
    _print('  offering HLS:      $withPlaylist');
  }, timeout: const Timeout(Duration(minutes: 20)));

  _premise();
}

/// Does the probe's premise hold on a video nothing has touched yet?
///
/// This is the trigger the whole routing bug turns on. The probe asks for a
/// range past the ceiling and reads only the status line; if a video with
/// budget still in it answers 206 there and *then* truncates during a real
/// sustained read, the resolver records the format as whole, the download
/// takes the ranged reader, and the transfer stops at a megabyte — with
/// nothing written down, so every retry repeats it.
///
///   flutter test test/manual/budget_probe_test.dart --run-skipped \
///     --plain-name "the probe" --dart-define=video=UNTOUCHED_ID
void _premise() {
  const video = String.fromEnvironment('video');
  const cookies = String.fromEnvironment('cookies');

  test("the probe's premise, on a video with budget left", () async {
    if (video.isEmpty) {
      _print('pass --dart-define=video=<an id the app has not tried>');
      return;
    }
    final source = YoutubeSource(
      sessions: cookies.isEmpty ? null : YoutubeSessionStore(cookies),
    );
    addTearDown(source.close);
    final client = http.Client();
    addTearDown(client.close);

    final ref = SourceRef(provider: 'youtube', id: video);
    final streams = await source.resolveStreams(ref);
    final large = streams.firstWhere(
      (candidate) => candidate.sizeBytes > _cap,
      orElse: () => streams.first,
    );
    _print('tag=${large.providerTag} total ${_mb(large.sizeBytes)}');

    // 1. What the resolver asks, and what it concludes. Its probe is the best
    //    Opus stream, which is not always the format the picker takes.
    final verdict = await source.underBudget(video, streams);
    _print('resolver says under budget: $verdict '
        '(${verdict ? 'keeps the direct candidates' : 'HLS / session'})');

    // 1b. The gate the download itself uses, asked about the format actually
    //     chosen. This is the decision that picks the route, and it re-probes
    //     precisely because the resolver's canary may have been another
    //     format — the budget does not fall on all of them evenly.
    final direct = await source.servesWholeFile(video, large);
    _print('download would read tag=${large.providerTag} directly: $direct '
        '(${direct ? 'ranged reader' : 'playback session'})');

    // 2. What a real transfer of the same stream does. Read in a megabyte
    //    window, the way the ranged reader does it.
    final reading = await _measure(source, client, ref);
    _print('a real read: $reading');

    if (direct && reading.capped) {
      _print('\n>>> THE TRIGGER: the download would have taken the ranged '
          'reader, and the ranged reader is refused.');
    } else if (!direct) {
      _print('\n>>> routed to the playback session, which is the working '
          'answer for an address being refused.');
    } else {
      _print('\n>>> healthy both ways; this video is genuinely not capped.');
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}

String _mb(int bytes) => '${(bytes / _cap).toStringAsFixed(2)} MB';

/// What one client's stream URL actually delivers for [ref].
Future<_Reading> _measure(
  YoutubeSource source,
  http.Client client,
  SourceRef ref,
) async {
  final List<StreamCandidate> streams;
  try {
    streams = await source.resolveStreams(ref);
  } on XPlayFailure catch (failure) {
    return _Reading.unreachable(failure.code);
  }
  if (streams.isEmpty) return _Reading.unreachable('no candidates');

  // The candidate large enough for the budget to bite, and the one the picker
  // would actually take where possible.
  final large = streams.firstWhere(
    (candidate) => candidate.sizeBytes > _cap,
    orElse: () => streams.first,
  );
  // An HLS rendition is read as segments, not ranges; asking it for a byte
  // range measures nothing.
  if (large.providerTag?.startsWith('hls:') ?? false) {
    return _Reading.playlist(large.providerTag!);
  }

  const probeEnd = _cap + 256 * 1024 - 1;
  try {
    final request = http.Request('GET', Uri.parse(large.url))
      ..headers['Range'] = 'bytes=0-$probeEnd'
      ..headers['User-Agent'] = _headsetUserAgent;
    final response = await client.send(request).timeout(_timeout);
    var delivered = 0;
    await for (final chunk in response.stream) {
      delivered += chunk.length;
    }
    return _Reading(
      tag: large.providerTag ?? '?',
      status: response.statusCode,
      delivered: delivered,
      asked: probeEnd + 1,
    );
  } on Object catch (error) {
    return _Reading.unreachable('$error'.split('\n').first);
  }
}

Future<int> _playlistCount(YoutubeSource source, SourceRef ref) async {
  try {
    return (await source.playlistCandidates(ref)).length;
  } on Object {
    return -1;
  }
}

/// Videos the queue is currently stopping halfway through.
List<(String, String)> _stalled(String path, int limit) {
  if (path.isEmpty) return const [];
  final db = sqlite3.open(path, mode: OpenMode.readOnly);
  final rows = db.select('''
    SELECT t.source_id, t.artist, t.title
    FROM downloads d JOIN tracks t ON t.id = d.track_id
    WHERE t.source_provider = 'youtube' AND d.error_code = 'network.timeout'
    LIMIT $limit
  ''');
  final out = [
    for (final row in rows)
      (row['source_id'] as String, '${row['artist']} - ${row['title']}'),
  ];
  db.close();
  return out;
}

const int _cap = 1024 * 1024;
const Duration _timeout = Duration(seconds: 60);
const String _headsetUserAgent =
    'com.google.android.apps.youtube.vr.oculus/1.61.48 '
    '(Linux; U; Android 12; GB) gzip';

/// One client's answer for one video.
class _Reading {
  const _Reading({
    required this.tag,
    required this.status,
    required this.delivered,
    required this.asked,
  })  : reason = null,
        isPlaylist = false;

  const _Reading.unreachable(this.reason)
      : tag = '-',
        status = 0,
        delivered = 0,
        asked = 0,
        isPlaylist = false;

  const _Reading.playlist(this.tag)
      : reason = null,
        status = 0,
        delivered = 0,
        asked = 0,
        isPlaylist = true;

  final String tag;
  final int status;
  final int delivered;
  final int asked;
  final String? reason;

  /// The resolver already steered this client to segments, which is the
  /// working answer rather than a reading about the budget.
  final bool isPlaylist;

  /// Whether the whole requested range arrived. A 403 before any byte and a
  /// 206 that stops delivering are the same refusal wearing different clothes,
  /// which is the entire point of reading the body.
  bool get capped => reason == null && !isPlaylist && delivered < asked;

  @override
  String toString() {
    if (reason != null) return 'unreachable ($reason)';
    if (isPlaylist) return 'resolved to HLS ($tag) — not capped';
    final mb = (delivered / _cap).toStringAsFixed(2);
    return capped
        ? 'CAPPED  tag=$tag http=$status delivered ${mb}MB of '
            '${(asked / _cap).toStringAsFixed(2)}MB'
        : 'whole range delivered  tag=$tag http=$status (${mb}MB)';
  }
}

// ignore: avoid_print
void _print(String line) => print(line);
