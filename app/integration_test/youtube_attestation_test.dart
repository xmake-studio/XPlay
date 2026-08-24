// Runs the built-in browser engine for real, on a real platform.
//
//   flutter test integration_test/youtube_attestation_test.dart -d windows
//
// Not part of `flutter test`: it needs a device, a window and the network, and
// it takes a minute. It is the only test that proves the thing the whole
// download path now rests on — that the app can attest itself without a
// browser extension and without the user doing anything.
//
// ignore_for_file: avoid_print

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:xplay/sources/youtube_attestation.dart';
import 'package:xplay/sources/youtube_sabr.dart';
import 'package:xplay/sources/youtube_source.dart';
import 'package:xplay_core/xplay_core.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  // A seventy-minute upload whose every plain HTTP route is capped at a
  // megabyte from here. If this arrives whole, the ceiling is gone.
  const longVideo = 'h8nwTmCRD0E';

  late YoutubeAttestation attestation;

  setUpAll(() => attestation = YoutubeAttestation());
  tearDownAll(() => attestation.dispose());

  testWidgets('the engine mints a playback session on its own', (tester) async {
    final watch = Stopwatch()..start();
    final ready = await attestation.warmUp();
    watch.stop();
    print('warm-up took ${(watch.elapsedMilliseconds / 1000).toStringAsFixed(1)}s');
    expect(ready, isTrue, reason: 'the built-in engine produced no session');

    final session = await attestation.sessionFor(longVideo);
    expect(session, isNotNull, reason: 'no session for $longVideo');
    print('playback url:     ${session!.playbackUrl.substring(0, 60)}…');
    print('ustreamer config: ${session.ustreamerConfig.length} bytes');
    print('streamer context: ${session.streamerContext.length} bytes');
  }, timeout: const Timeout(Duration(minutes: 5)));

  testWidgets('what the playback server actually answers', (tester) async {
    final session = await attestation.sessionFor(longVideo);
    expect(session, isNotNull);

    // Written out so the same session can be picked apart outside the app.
    final dump = File('${Directory.systemTemp.path}/xplay_engine_session.json');
    dump.writeAsStringSync(jsonEncode({
      'videoId': longVideo,
      'playbackUrl': session!.playbackUrl,
      'ustreamerConfig': base64Encode(session.ustreamerConfig),
      'streamerContext': base64Encode(session.streamerContext),
      'visitorData': await attestation.readVisitorData(),
    }));
    print('session written to ${dump.path}');

    // What is inside the context the engine captured?
    for (final f in protoFields(session.streamerContext)) {
      print('  context field ${f.number}: '
          '${f.bytes?.length ?? f.varint} '
          '${f.wire == 2 ? "bytes" : "varint"}');
    }

    final response = await http.post(
      Uri.parse(session.playbackUrl),
      headers: const {'Content-Type': 'application/x-protobuf'},
      body: buildSabrRequest(
        session: session,
        format: const SabrFormat(itag: 251, lastModified: 0),
        atMs: 0,
      ),
    );
    print('playback answered HTTP ${response.statusCode}, '
        '${response.bodyBytes.length} bytes');
    for (final part in umpParts(response.bodyBytes)) {
      final text = String.fromCharCodes(
          part.payload.where((b) => b >= 32 && b < 127));
      print('  part ${part.type} size=${part.payload.length}'
          '${text.length > 6 ? "  $text" : ""}');
    }
  }, timeout: const Timeout(Duration(minutes: 5)));

  testWidgets('a long video downloads whole through the app', (tester) async {
    final session = await attestation.sessionFor(longVideo);
    expect(session, isNotNull);

    final store = SabrSessionStore()..put(longVideo, session!);
    final source = YoutubeSource(sabrSessions: store);
    addTearDown(source.close);

    final ref = SourceRef(
      provider: 'youtube',
      id: longVideo,
      url: 'https://www.youtube.com/watch?v=$longVideo',
    );

    final streams = await source.resolveStreams(ref);
    final opus = streams.where((s) => s.providerTag == '251').toList();
    expect(opus, isNotEmpty, reason: 'no itag 251 offered');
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
        reason: 'not a WebM header, so the pieces went together wrongly');
    expect(received, pick.sizeBytes);
  }, timeout: const Timeout(Duration(minutes: 20)));
}
