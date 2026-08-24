import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/imports/browser_bridge.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';

/// End-to-end tests for the endpoint the browser extension hands audio to.
///
/// They talk to it the way the extension does — a real socket, real HTTP, real
/// bytes — against the real library, the real media store and a throwaway media
/// root. What a passing test means here is that a POST from a browser really
/// puts a playable file on disk under a row that names the video it came from.
void main() {
  late TestEnv env;
  late BrowserBridge bridge;
  late HttpClient client;
  const token = 'test-token-0123456789abcdef01234';

  setUp(() async {
    env = await newTestEnv();
    env.settings.update(
      (current) => current.copyWith(
        browserBridgeToken: token,
        // Port zero lets the OS pick a free one, so a suite running beside a
        // real XPlay never fights it for 47713.
        browserBridgePort: 0,
      ),
    );
    bridge = BrowserBridge(
      library: env.library,
      downloads: env.downloads,
      settings: env.settings,
    );
    await bridge.start();
    client = HttpClient();
  });

  tearDown(() async {
    client.close(force: true);
    bridge.dispose();
    await env.dispose();
  });

  Uri url(String path) => Uri.parse('http://127.0.0.1:${bridge.port}$path');

  Future<(int, Map<String, Object?>)> send(
    String method,
    String path, {
    Object? json,
    List<int>? bytes,
    String? withToken = token,
  }) async {
    final request = await client.openUrl(method, url(path));
    if (withToken != null) request.headers.set('x-xplay-token', withToken);
    if (json != null) {
      request.headers.contentType = ContentType.json;
      request.add(utf8.encode(jsonEncode(json)));
    }
    if (bytes != null) {
      request.headers.contentType = ContentType('audio', 'webm');
      request.add(bytes);
    }
    final response = await request.close();
    final text = await utf8.decoder.bind(response).join();
    final body = text.isEmpty
        ? <String, Object?>{}
        : jsonDecode(text) as Map<String, Object?>;
    return (response.statusCode, body);
  }

  /// The two calls the extension makes for one video, with [bytes] as audio.
  Future<Map<String, Object?>> handOver(
    Map<String, Object?> meta,
    List<int> bytes,
  ) async {
    final (_, offered) = await send('POST', '/offer', json: meta);
    final uploadId = offered['uploadId']! as String;
    final (_, committed) =
        await send('POST', '/audio/$uploadId', bytes: bytes);
    return committed;
  }

  group('pairing', () {
    test('says who it is before it is paired, and refuses everything else',
        () async {
      final (status, body) = await send('GET', '/hello', withToken: null);
      expect(status, 200);
      expect(body['app'], 'xplay');
      expect(body['protocol'], BrowserBridge.protocolVersion);
      expect(body['paired'], isFalse);

      final (offerStatus, offerBody) = await send(
        'POST',
        '/offer',
        json: {'videoId': 'dQw4w9WgXcQ'},
        withToken: null,
      );
      expect(offerStatus, 401);
      expect(offerBody['error'], 'unauthorized');
    });

    test('a wrong token is no better than none', () async {
      final (status, _) = await send(
        'POST',
        '/offer',
        json: {'videoId': 'dQw4w9WgXcQ'},
        // Same length as the real one, so the check cannot pass on shape.
        withToken: 'test-token-0123456789abcdef01235',
      );
      expect(status, 401);
    });

    test('reports itself paired once the token is right, and says which '
        'quality to fetch', () async {
      final (_, body) = await send('GET', '/hello');
      expect(body['paired'], isTrue);
      // The extension picks a stream before it has anything to offer, so the
      // preference has to reach it on this call or not at all.
      expect(body['quality'], AudioQuality.high.id);
      expect(body['preferredKbps'], AudioQuality.high.nominalKbps);
    });
  });

  group('handing a video over', () {
    test('creates a track that is downloaded and points back at the video',
        () async {
      final bytes = List<int>.filled(4096, 7);
      final committed = await handOver({
        'videoId': 'dQw4w9WgXcQ',
        'title': 'Lucas Laze - Breaking My Heart (Official Video)',
        'channel': 'Lucas Laze',
        'durationMs': 180000,
        'container': 'webm',
        'codec': 'opus',
        'bitrateKbps': 160,
      }, bytes);

      final track = env.library.track(committed['trackId']! as String)!;
      expect(track.title, 'Breaking My Heart');
      expect(track.artist, 'Lucas Laze');
      expect(track.isDownloaded, isTrue);
      expect(track.audio!.codec, AudioCodec.opus);
      expect(track.audio!.sizeBytes, bytes.length);

      // The point of the whole exercise: another device syncing this library
      // has to be able to fetch this song the ordinary way.
      expect(track.source!.provider, 'youtube');
      expect(track.source!.id, 'dQw4w9WgXcQ');
      expect(track.source!.url, contains('watch?v=dQw4w9WgXcQ'));

      final file = File(env.storage.absolutePath(track.audio!.relativePath));
      expect(file.existsSync(), isTrue);
      expect(file.lengthSync(), bytes.length);
      expect(file.path, endsWith('.webm'));
    });

    test('does not ask for the bytes of something already downloaded',
        () async {
      await handOver({
        'videoId': 'dQw4w9WgXcQ',
        'title': 'Song',
        'channel': 'Artist',
        'durationMs': 180000,
      }, List<int>.filled(1024, 1));

      final (_, second) = await send('POST', '/offer', json: {
        'videoId': 'dQw4w9WgXcQ',
        'title': 'Song',
        'channel': 'Artist',
      });
      expect(second['needsAudio'], isFalse);
      expect(second['uploadId'], isNull);
      expect(env.library.search(const LibraryQuery()).length, 1);
    });

    test('asks again when the user is replacing what is there', () async {
      await handOver({
        'videoId': 'dQw4w9WgXcQ',
        'title': 'Song',
        'channel': 'Artist',
        'durationMs': 180000,
      }, List<int>.filled(1024, 1));

      final (_, forced) = await send('POST', '/offer', json: {
        'videoId': 'dQw4w9WgXcQ',
        'title': 'Song',
        'channel': 'Artist',
        'force': true,
      });
      expect(forced['needsAudio'], isTrue);
    });

    test('fills in a track that was waiting for a source, rather than '
        'adding a second one', () async {
      // What a Spotify export leaves behind: a name, and nothing to fetch.
      final waiting = env.addTrack(
        title: 'Breaking My Heart',
        artist: 'Lucas Laze',
        source: SourceRef.pending('spotify-1'),
      );

      final committed = await handOver({
        'videoId': 'dQw4w9WgXcQ',
        'title': 'Breaking My Heart',
        'artist': 'Lucas Laze',
        'durationMs': 180000,
      }, List<int>.filled(2048, 3));

      expect(committed['trackId'], waiting.id);
      expect(env.library.search(const LibraryQuery()).length, 1);

      final filled = env.library.track(waiting.id)!;
      expect(filled.isDownloaded, isTrue);
      expect(filled.source!.provider, 'youtube');
      // And it answers to the video id from now on.
      expect(env.library.trackBySource(
        const SourceRef(provider: 'youtube', id: 'dQw4w9WgXcQ'),
      )?.id, waiting.id);
    });

    test('drops the queued download the browser just made unnecessary',
        () async {
      final track = env.addTrack(
        title: 'Breaking My Heart',
        artist: 'Lucas Laze',
        source: const SourceRef(provider: 'youtube', id: 'dQw4w9WgXcQ'),
      );
      env.downloads.pause();
      env.downloads.enqueue(track);
      expect(env.jobFor(track.id), isNotNull);

      await handOver({
        'videoId': 'dQw4w9WgXcQ',
        'title': 'Breaking My Heart',
        'artist': 'Lucas Laze',
        'durationMs': 180000,
      }, List<int>.filled(2048, 5));

      expect(env.jobFor(track.id), isNull);
      expect(env.library.track(track.id)!.isDownloaded, isTrue);
    });

    test('records the stream that actually served, not the one asked for',
        () async {
      // The extension offered Opus in WebM and had to settle for AAC in MP4,
      // which is exactly what the correction on the upload is for.
      final (_, offered) = await send('POST', '/offer', json: {
        'videoId': 'dQw4w9WgXcQ',
        'title': 'Song',
        'channel': 'Artist',
        'durationMs': 180000,
        'container': 'webm',
        'codec': 'opus',
        'bitrateKbps': 160,
      });
      final uploadId = offered['uploadId']! as String;
      final (_, committed) = await send(
        'POST',
        '/audio/$uploadId?container=m4a&codec=aac&bitrateKbps=128',
        bytes: List<int>.filled(4096, 2),
      );

      final track = env.library.track(committed['trackId']! as String)!;
      expect(track.audio!.codec, AudioCodec.aac);
      expect(track.audio!.bitrateKbps, 128);
      expect(track.audio!.relativePath, endsWith('.m4a'));
    });

    test('files a Topic channel under the artist it stands for', () async {
      final committed = await handOver({
        'videoId': 'abcdefghijk',
        'title': 'Breaking My Heart',
        'channel': 'Lucas Laze - Topic',
        'durationMs': 180000,
      }, List<int>.filled(512, 9));

      expect(
        env.library.track(committed['trackId']! as String)!.artist,
        'Lucas Laze',
      );
    });
  });

  group('refusals', () {
    test('an upload nobody offered is not written anywhere', () async {
      final (status, body) = await send(
        'POST',
        '/audio/never-offered',
        bytes: [1, 2, 3],
      );
      expect(status, 404);
      expect(body['error'], 'unknown-upload');
      expect(env.library.search(const LibraryQuery()), isEmpty);
    });

    test('an offer with no bytes behind it leaves no track and no file',
        () async {
      final (_, offered) = await send('POST', '/offer', json: {
        'videoId': 'dQw4w9WgXcQ',
        'title': 'Song',
        'channel': 'Artist',
      });
      final uploadId = offered['uploadId']! as String;

      final (status, body) =
          await send('POST', '/audio/$uploadId', bytes: const []);
      expect(status, 400);
      expect(body['error'], 'empty');
      expect(env.library.search(const LibraryQuery()), isEmpty);

      final partial = File(env.storage.partialPathFor('bridge-$uploadId'));
      expect(partial.existsSync(), isFalse);
    });

    test('an offer without a video id is refused', () async {
      final (status, body) = await send('POST', '/offer', json: {'title': 'x'});
      expect(status, 400);
      expect(body['error'], 'no-video-id');
    });

    test('a cancelled offer cannot be filled afterwards', () async {
      final (_, offered) = await send('POST', '/offer', json: {
        'videoId': 'dQw4w9WgXcQ',
        'title': 'Song',
      });
      final uploadId = offered['uploadId']! as String;

      final (cancelStatus, cancelBody) =
          await send('POST', '/cancel/$uploadId');
      expect(cancelStatus, 200);
      expect(cancelBody['cancelled'], isTrue);

      final (status, _) =
          await send('POST', '/audio/$uploadId', bytes: [1, 2, 3]);
      expect(status, 404);
    });
  });

  group('what the button asks', () {
    test('reports whether a video is already in the library', () async {
      final (_, absent) = await send('GET', '/library?videoId=dQw4w9WgXcQ');
      expect(absent['present'], isFalse);
      expect(absent['downloaded'], isFalse);

      await handOver({
        'videoId': 'dQw4w9WgXcQ',
        'title': 'Song',
        'channel': 'Artist',
        'durationMs': 180000,
      }, List<int>.filled(1024, 1));

      final (_, present) = await send('GET', '/library?videoId=dQw4w9WgXcQ');
      expect(present['present'], isTrue);
      expect(present['downloaded'], isTrue);
      expect(present['title'], 'Song');
    });

    test('answers a preflight so the extension can talk to it at all',
        () async {
      final request = await client.openUrl('OPTIONS', url('/offer'));
      request.headers.set('origin', 'https://www.youtube.com');
      final response = await request.close();
      await response.drain<void>();

      expect(response.statusCode, 204);
      expect(
        response.headers.value('access-control-allow-origin'),
        'https://www.youtube.com',
      );
      expect(
        response.headers.value('access-control-allow-headers'),
        contains('x-xplay-token'),
      );
    });

    test('does not invite a page that has no business here', () async {
      final request = await client.openUrl('OPTIONS', url('/offer'));
      request.headers.set('origin', 'https://example.com');
      final response = await request.close();
      await response.drain<void>();

      expect(response.headers.value('access-control-allow-origin'), isNull);
    });
  });
}
