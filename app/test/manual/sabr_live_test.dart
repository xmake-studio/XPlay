@Tags(['manual'])
library;

// As with the other manual tests, what this prints is the result.
// ignore_for_file: avoid_print

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:xplay/sources/youtube_sabr.dart';
import 'package:xplay/sources/youtube_source.dart';
import 'package:xplay_core/xplay_core.dart';

/// Drives the SABR client against YouTube for real.
///
/// Needs a session captured from an attested browser, because the proof of
/// origin in it cannot be minted here. Point the test at one:
///
/// ```
/// set XPLAY_SABR_SESSION=C:\path\to\sabr_session.json
/// flutter test test/manual/sabr_live_test.dart --tags manual --run-skipped
/// ```
///
/// The file holds `videoId`, `playbackUrl`, `ustreamerConfig` and
/// `streamerContext`, the last two base64. A session goes stale after a few
/// hours; when it does, this test says so rather than looking like a bug in
/// the protocol.
void main() {
  final path = Platform.environment['XPLAY_SABR_SESSION'] ??
      r'C:\Users\xmake\AppData\Local\Temp\claude\D--XPlay'
          r'\aa81fbcb-e460-49b0-b15f-5a9be52d1075\scratchpad\probe'
          r'\sabr_session.json';

  late Map<String, Object?> raw;
  late SabrSession session;
  late String videoId;

  setUpAll(() {
    final file = File(path);
    if (!file.existsSync()) {
      throw StateError('no SABR session at $path — see the doc comment');
    }
    raw = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
    videoId = raw['videoId'] as String;
    session = SabrSession(
      playbackUrl: raw['playbackUrl'] as String,
      ustreamerConfig: base64Decode(raw['ustreamerConfig'] as String),
      streamerContext: base64Decode(raw['streamerContext'] as String),
    );
  });

  Future<SabrResponse> ask(
    http.Client client,
    SabrFormat format,
    int atMs,
  ) async {
    final body = buildSabrRequest(
      session: session,
      format: format,
      atMs: atMs,
    );
    final response = await client
        .post(
          Uri.parse(session.playbackUrl),
          headers: const {'Content-Type': 'application/x-protobuf'},
          body: body,
        )
        .timeout(const Duration(seconds: 60));
    return readSabrResponse(response.bodyBytes, itag: 251);
  }

  test('reaches past the megabyte every other route stops at', () async {
    final client = http.Client();
    addTearDown(client.close);

    // The first answer names the format properly, including the timestamp a
    // later request has to quote back.
    final opening = await ask(
      client,
      const SabrFormat(itag: 251, lastModified: 0),
      0,
    );
    expect(opening.error, isNull, reason: 'server declined: ${opening.error}');
    expect(opening.format, isNotNull, reason: 'no format in the first answer');
    print('format:   ${opening.format}');
    print('duration: ${opening.durationMs} ms');
    print('segment:  ${opening.segmentMs} ms');

    final format = opening.format!;
    final durationMs = opening.durationMs!;

    // A point far beyond the budget. Every other route answers 403 here.
    final deep = await ask(client, format, (durationMs * 0.9).round());
    expect(deep.chunks, isNotEmpty, reason: 'nothing served deep in the file');
    final furthest =
        deep.chunks.map((c) => c.start).reduce((a, b) => a > b ? a : b);
    print('at 90% of the runtime the server served byte $furthest');
    expect(
      furthest,
      greaterThan(1048576),
      reason: 'still inside the 1 MB budget, so the session is not lifting it',
    );
  }, timeout: const Timeout(Duration(minutes: 3)));

  // The one that matters: not the protocol in isolation, but the path the
  // download queue actually takes. A track in the queue reaches
  // [YoutubeSource.download] with a candidate chosen from the ordinary stream
  // list, and this asserts that a session in the store turns that same call
  // into a whole file rather than a megabyte and a refusal.
  test('the source downloads a long video whole when it holds a session',
      () async {
    final store = SabrSessionStore()..put(videoId, session);
    final source = YoutubeSource(sabrSessions: store);
    addTearDown(source.close);

    final ref = SourceRef(
      provider: 'youtube',
      id: videoId,
      url: 'https://www.youtube.com/watch?v=$videoId',
    );

    final streams = await source.resolveStreams(ref);
    final opus = streams.where((s) => s.providerTag == '251').toList();
    expect(opus, isNotEmpty, reason: 'no itag 251 offered for $videoId');
    final pick = opus.first;
    print('picked ${pick.codec.label} ${pick.bitrateKbps}kbps '
        '${pick.sizeBytes} bytes .${pick.container}');

    final watch = Stopwatch()..start();
    var received = 0;
    final head = <int>[];
    await for (final chunk in source.download(ref, pick)) {
      if (head.length < 4) head.addAll(chunk.take(4 - head.length));
      received += chunk.length;
    }
    watch.stop();

    final seconds = watch.elapsedMilliseconds / 1000;
    print('received $received of ${pick.sizeBytes} in '
        '${seconds.toStringAsFixed(1)}s '
        '(${(received / 1048576 / seconds).toStringAsFixed(2)} MB/s)');

    expect(head, orderedEquals(<int>[0x1A, 0x45, 0xDF, 0xA3]),
        reason: 'the stream did not start with a WebM header');
    expect(received, pick.sizeBytes);
  }, timeout: const Timeout(Duration(minutes: 15)));

  test('downloads a long video whole', () async {
    final client = http.Client();
    addTearDown(client.close);

    // The byte count comes from the ordinary stream list, which reports it
    // exactly; the SABR answers only carry the runtime.
    final source = YoutubeSource();
    addTearDown(source.close);
    final ref = SourceRef(
      provider: 'youtube',
      id: videoId,
      url: 'https://www.youtube.com/watch?v=$videoId',
    );
    final streams = await source.resolveStreams(ref);
    final opus = streams.where((s) => s.providerTag == '251').toList();
    expect(opus, isNotEmpty, reason: 'no itag 251 offered for $videoId');
    final totalBytes = opus.first.sizeBytes;
    print('target: $totalBytes bytes of Opus');

    final opening = await ask(
      client,
      const SabrFormat(itag: 251, lastModified: 0),
      0,
    );
    final format = opening.format!;
    final durationMs = opening.durationMs!;
    var segmentMs = opening.segmentMs ?? 16000;

    final assembler = SabrAssembler();
    final out = File(
        '${Directory.systemTemp.path}/xplay_sabr_$videoId.webm')
      ..createSync(recursive: true);
    final sink = out.openWrite();
    addTearDown(() => out.existsSync() ? out.deleteSync() : null);

    // The opening answer carries the initialisation segment — the WebM header
    // the file cannot start without — and the server sends it once per
    // session. Throwing that answer away and asking again gets everything
    // except byte zero, which leaves the assembler with nothing contiguous and
    // looks exactly like a download that never started.
    for (final chunk in opening.chunks) {
      for (final ready in assembler.add(chunk)) {
        sink.add(ready);
      }
    }
    print('opening answer seeded ${assembler.contiguous} bytes');

    var requests = 0;
    var attempt = 0;
    final watch = Stopwatch()..start();

    // Where the walk is on the timeline. Kept from the segments themselves
    // rather than worked out from bytes, which drifts; see [_MediaHeader].
    var servedUntilMs = opening.servedUntilMs ?? 0;

    while (assembler.contiguous < totalBytes && requests < 600) {
      final seek = attempt == 0
          ? servedUntilMs
          : sabrSeekFor(
              have: assembler.contiguous,
              totalBytes: totalBytes,
              durationMs: durationMs,
              segmentMs: segmentMs,
              attempt: attempt,
            );
      final answer = await ask(client, format, seek);
      requests++;
      if (answer.segmentMs != null) segmentMs = answer.segmentMs!;
      if (answer.servedUntilMs != null &&
          answer.servedUntilMs! > servedUntilMs) {
        servedUntilMs = answer.servedUntilMs!;
      }

      final before = assembler.contiguous;
      for (final chunk in answer.chunks) {
        for (final ready in assembler.add(chunk)) {
          sink.add(ready);
        }
      }
      if (assembler.contiguous == before) {
        attempt++;
        final lo = answer.chunks.isEmpty
            ? -1
            : answer.chunks.map((c) => c.start).reduce((a, b) => a < b ? a : b);
        final hi = answer.chunks.isEmpty
            ? -1
            : answer.chunks.map((c) => c.end).reduce((a, b) => a > b ? a : b);
        print('  no progress: attempt=$attempt seek=$seek '
            'chunks=${answer.chunks.length} covered=$lo..$hi '
            'front=${assembler.contiguous} spans=${assembler.spans} '
            'error=${answer.error}');
        if (attempt > 8) {
          print('stopped making progress at ${assembler.contiguous}');
          break;
        }
      } else {
        attempt = 0;
      }

      if (requests % 25 == 0) {
        final pct = assembler.contiguous / totalBytes * 100;
        print('  $requests requests: ${assembler.contiguous} / $totalBytes '
            '(${pct.toStringAsFixed(1)}%)');
      }
    }

    await sink.flush();
    await sink.close();
    watch.stop();

    final seconds = watch.elapsedMilliseconds / 1000;
    final mb = assembler.contiguous / 1048576;
    print('got ${assembler.contiguous} of $totalBytes bytes in $requests '
        'requests, ${seconds.toStringAsFixed(1)}s '
        '(${(mb / seconds).toStringAsFixed(2)} MB/s)');

    // The file has to start with a WebM header, or the reassembly put the
    // pieces in the wrong order and the length is the only thing that is right.
    final head = out.openSync()..setPositionSync(0);
    final magic = head.readSync(4);
    head.closeSync();
    expect(magic, orderedEquals(<int>[0x1A, 0x45, 0xDF, 0xA3]),
        reason: 'not a WebM header, so the stream was assembled wrongly');

    expect(assembler.contiguous, totalBytes);
  }, timeout: const Timeout(Duration(minutes: 15)));
}
