@Tags(['manual'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/core/app_log.dart';
import 'package:xplay/sources/proxy_client.dart';
import 'package:xplay/sources/youtube_source.dart';
import 'package:xplay_core/xplay_core.dart';

/// A CONNECT proxy that tunnels straight through, so the only thing it changes
/// is the route. Records what it was asked to reach, which is how the test
/// knows the download really went this way rather than round it.
Future<({ServerSocket server, List<String> seen})> tunnel() async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final seen = <String>[];

  server.listen((client) {
    final header = <int>[];
    Socket? upstream;
    var connecting = false;
    final queued = <int>[];

    client.listen(
      (chunk) async {
        if (upstream != null) {
          upstream!.add(chunk);
          return;
        }
        // Bytes that arrive while the upstream socket is still opening.
        if (connecting) {
          queued.addAll(chunk);
          return;
        }

        header.addAll(chunk);
        final text = String.fromCharCodes(header);
        final end = text.indexOf('\r\n\r\n');
        if (end < 0) return;

        final parts = text.split('\r\n').first.split(' ');
        if (parts.length < 2 || parts.first != 'CONNECT') {
          client.destroy();
          return;
        }
        seen.add(parts[1]);
        final colon = parts[1].lastIndexOf(':');
        connecting = true;

        try {
          // Destroyed via the handlers below and when the client goes away.
          // ignore: close_sinks
          final up = await Socket.connect(
            parts[1].substring(0, colon),
            int.parse(parts[1].substring(colon + 1)),
          );
          up.listen(client.add,
              onDone: () => client.destroy(),
              onError: (_) => client.destroy());
          client.add(ascii.encode('HTTP/1.1 200 Connection Established\r\n\r\n'));
          // Anything the client sent after the CONNECT header, plus whatever
          // queued while the socket was opening, still has to reach upstream.
          final rest = header.sublist(end + 4);
          if (rest.isNotEmpty) up.add(rest);
          if (queued.isNotEmpty) up.add(queued);
          upstream = up;
        } on Object {
          client.destroy();
        }
      },
      onDone: () => upstream?.destroy(),
      onError: (_) => upstream?.destroy(),
    );
  });

  return (server: server, seen: seen);
}

void main() {
  test('a download really goes through the configured proxy', () async {
    log.minimumLevel = LogLevel.info;
    final t = await tunnel();
    addTearDown(() => t.server.close());

    final source = YoutubeSource(
      proxy: ProxyConfig(host: t.server.address.address, port: t.server.port),
    );
    addTearDown(source.close);

    const id = 'dQw4w9WgXcQ';
    final ref = SourceRef(
      provider: 'youtube',
      id: id,
      url: 'https://www.youtube.com/watch?v=$id',
    );

    final streams = await source.resolveStreams(ref);
    expect(streams, isNotEmpty);
    streams.sort((a, b) => a.bitrateKbps.compareTo(b.bitrateKbps));
    final pick = streams.first;

    var bytes = 0;
    await for (final chunk in source.download(ref, pick)) {
      bytes += chunk.length;
    }

    // ignore: avoid_print
    print('downloaded $bytes of ${pick.sizeBytes} bytes');
    // ignore: avoid_print
    print('proxy tunnelled: ${t.seen.toSet()}');

    expect(bytes, pick.sizeBytes);
    expect(t.seen.any((h) => h.startsWith('www.youtube.com')), isTrue);
    expect(t.seen.any((h) => h.contains('googlevideo.com')), isTrue);
  }, timeout: const Timeout(Duration(minutes: 4)));
}
