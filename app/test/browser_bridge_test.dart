import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/downloads/file_downloader.dart';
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
      imports: env.imports,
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
    String? origin,
    Map<String, String>? query,
  }) async {
    var target = url(path);
    if (query != null) target = target.replace(queryParameters: query);
    final request = await client.openUrl(method, target);
    if (withToken != null) request.headers.set('x-xplay-token', withToken);
    if (origin != null) request.headers.set('origin', origin);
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

  group('a mix with a track list', () {
    const mixId = 'mixmixmix01';
    const description = 'Californian sunset, part one.\n\n'
        '00:00 Artist One - First Song\n'
        '03:10 Artist Two - Second Song\n'
        '07:45 Artist Three - Third Song (Extended Mix)\n'
        '12:00 Artist Four - Fourth Song\n';
    Map<String, Object?> mix({Object? chapters, String text = description}) => {
          'videoId': mixId,
          'title': 'Californian sunset - house mix n1',
          'channel': 'Volkovitsh',
          'durationMs': 15 * 60 * 1000,
          'description': text,
          if (chapters != null) 'chapters': chapters,
          'container': 'webm',
          'codec': 'opus',
          'bitrateKbps': 140,
        };

    List<Track> chaptersOf(String videoId) => [
          for (final seconds in [0, 190, 465, 720])
            if (env.library.trackBySource(
                  const SourceRef(provider: 'youtube', id: mixId)
                      .clipAt(Duration(seconds: seconds)),
                ) case final track?)
              track,
        ];

    test('is split into one track per song, all playing the one file',
        () async {
      final bytes = List<int>.filled(8192, 3);
      final committed = await handOver(mix(), bytes);
      expect(committed['split'], 4);

      final tracks = chaptersOf(mixId);
      expect(tracks, hasLength(4));
      expect(tracks.map((t) => t.title),
          ['First Song', 'Second Song', 'Third Song (Extended Mix)',
              'Fourth Song']);
      expect(tracks.first.artist, 'Artist One');
      expect(tracks.every((t) => t.isDownloaded), isTrue);
      expect(tracks.map((t) => t.audio!.relativePath).toSet(), hasLength(1),
          reason: 'one download, sliced');
      expect(tracks[1].audio!.clipStart, const Duration(seconds: 190));
      expect(tracks[1].audio!.clipEnd, const Duration(seconds: 465));
      expect(tracks.last.audio!.clipEnd, const Duration(minutes: 15));
      expect(
        File(env.storage.absolutePath(tracks.first.audio!.relativePath))
            .lengthSync(),
        bytes.length,
      );
      expect(env.library.trackBySource(
        const SourceRef(provider: 'youtube', id: mixId),
      )?.source?.id, isNot(mixId), reason: 'no row for the whole video');
      expect(
        env.library.playlists().where((p) => p.name == mix()['title']),
        hasLength(1),
      );

      // The button asks again on the next visit, and the mix is there.
      final (_, state) = await send('GET', '/library?videoId=$mixId');
      expect(state['downloaded'], isTrue);
    });

    test('falls back to YouTube\'s chapter markers when the description '
        'has no track list', () async {
      final committed = await handOver(
        mix(
          text: 'No timestamps here.',
          chapters: [
            {'title': 'Artist One - First Song', 'startMs': 0},
            {'title': 'Artist Two - Second Song', 'startMs': 190000},
            {'title': 'Artist Three - Third Song', 'startMs': 465000},
            {'title': 'Artist Four - Fourth Song', 'startMs': 720000},
          ],
        ),
        List<int>.filled(1024, 1),
      );
      expect(committed['split'], 4);
      expect(chaptersOf(mixId), hasLength(4));
    });

    test('a copy saved whole is split in place, without fetching it again',
        () async {
      // As the button used to leave it: the mix as one long track.
      final whole = await handOver(
        mix(text: 'No timestamps here.'),
        List<int>.filled(2048, 9),
      );
      final wholeTrack = env.library.track(whole['trackId']! as String)!;
      final file = env.storage.absolutePath(wholeTrack.audio!.relativePath);

      // Pressed again on a page that now reports the track list.
      final (_, offered) =
          await send('POST', '/offer', json: {...mix(), 'force': true});
      expect(offered['needsAudio'], isFalse);
      expect(offered['split'], 4);

      final tracks = chaptersOf(mixId);
      expect(tracks, hasLength(4));
      expect(tracks.first.audio!.relativePath, wholeTrack.audio!.relativePath);
      expect(File(file).existsSync(), isTrue,
          reason: 'the file outlives the row it was first saved under');
      expect(env.library.track(wholeTrack.id)?.deleted ?? true, isTrue,
          reason: 'the whole-video row is replaced by the songs');
    });
  });

  group('connecting without a pasted token', () {
    test('hands the token to its own extension straight away', () async {
      final (status, body) = await send(
        'POST',
        '/pair',
        json: {'browser': 'Google Chrome'},
        withToken: null,
        origin: 'chrome-extension://${BrowserBridge.extensionId}',
      );
      expect(status, 200);
      expect(body['token'], token);
    });

    test('turns a web page away', () async {
      final (status, body) = await send(
        'POST',
        '/pair',
        json: {},
        withToken: null,
        origin: 'https://www.youtube.com',
      );
      expect(status, 403);
      expect(body.containsKey('token'), isFalse);
    });

    test('asks the user about any other extension, and answers once allowed',
        () async {
      final (_, asked) = await send(
        'POST',
        '/pair',
        json: {'browser': 'Brave'},
        withToken: null,
        origin: 'chrome-extension://someotherextensionidxxxxxxxxxxxx',
      );
      expect(asked['pending'], isTrue);
      expect(asked.containsKey('token'), isFalse);
      final id = asked['requestId']! as String;

      final (_, waiting) = await send('GET', '/pair/$id', withToken: null);
      expect(waiting['pending'], isTrue);
      expect(bridge.pendingPairs.single.browser, 'Brave');

      bridge.answerPair(id, allow: true);
      final (_, allowed) = await send('GET', '/pair/$id', withToken: null);
      expect(allowed['token'], token);
      expect(bridge.pendingPairs, isEmpty);
    });

    test('a refused extension is told so and gets nothing', () async {
      final (_, asked) = await send(
        'POST',
        '/pair',
        json: {},
        withToken: null,
        origin: 'chrome-extension://someotherextensionidxxxxxxxxxxxx',
      );
      final id = asked['requestId']! as String;
      bridge.answerPair(id, allow: false);
      final (_, refused) = await send('GET', '/pair/$id', withToken: null);
      expect(refused['denied'], isTrue);
      expect(refused.containsKey('token'), isFalse);
    });
  });

  group('fetching for the download queue', () {
    late String partialPath;

    setUp(() {
      partialPath = env.storage.partialPathFor('job-under-test');
    });

    Future<StreamCandidate> ask({CancellationToken? cancel}) => bridge.fetch(
          videoId: 'dQw4w9WgXcQ',
          title: 'Song',
          partialPath: partialPath,
          token: cancel ?? CancellationToken(),
          onProgress: (_, __) {},
        );

    Future<String> listedJob() async {
      for (var i = 0; i < 20; i++) {
        final (_, listed) = await send('GET', '/jobs');
        final jobs = listed['jobs']! as List<Object?>;
        if (jobs.isNotEmpty) {
          final job = jobs.single! as Map<String, Object?>;
          expect(job['videoId'], 'dQw4w9WgXcQ');
          return job['id']! as String;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      fail('the video was never listed');
    }

    test('lists the video, takes the bytes into the partial file, and '
        'describes what arrived', () async {
      final fetched = ask();
      final id = await listedJob();
      expect(bridge.available, isTrue, reason: 'it has just been asked');

      await send('POST', '/jobs/$id/progress', json: {'done': 10, 'total': 20});
      // Taken: not offered to a second tab while this one works on it.
      final (_, again) = await send('GET', '/jobs');
      expect(again['jobs'], isEmpty);

      final audio = List<int>.generate(4096, (i) => i & 0xff);
      final (status, _) = await send(
        'POST',
        '/jobs/$id/audio',
        bytes: audio,
        query: {
          'container': 'webm',
          'codec': 'opus',
          'bitrateKbps': '135',
          'sampleRate': '48000',
          'channels': '2',
        },
      );
      expect(status, 200);

      final stream = await fetched;
      expect(stream.sizeBytes, audio.length);
      expect(stream.container, 'webm');
      expect(stream.codec, AudioCodec.opus);
      expect(stream.bitrateKbps, 135);
      expect(File(partialPath).readAsBytesSync(), audio);
    });

    test('passes on what the browser said when it could not', () async {
      final fetched = expectLater(
        ask(),
        throwsA(
          isA<SourceFailure>()
              .having((f) => f.code, 'code', 'source.browser_failed')
              .having((f) => f.message, 'message', contains('after 40%')),
        ),
      );
      final id = await listedJob();
      await send(
        'POST',
        '/jobs/$id/failed',
        json: {'message': 'YouTube stopped sending this video after 40%.'},
      );
      await fetched;
    });

    test('stops waiting when no browser is connected', () async {
      final quick = BrowserBridge(
        library: env.library,
        downloads: env.downloads,
        settings: env.settings,
        unclaimedPatience: const Duration(milliseconds: 200),
      );
      addTearDown(quick.dispose);
      await expectLater(
        quick.fetch(
          videoId: 'dQw4w9WgXcQ',
          title: 'Song',
          partialPath: partialPath,
          token: CancellationToken(),
          onProgress: (_, __) {},
        ),
        throwsA(
          isA<SourceFailure>()
              .having((f) => f.message, 'message', contains('not connected')),
        ),
      );
    });

    test('lets go when the download is cancelled', () async {
      final cancel = CancellationToken();
      final fetched =
          expectLater(ask(cancel: cancel), throwsA(isA<CancelledFailure>()));
      await listedJob();
      cancel.cancel();
      await fetched;
      final (_, listed) = await send('GET', '/jobs');
      expect(listed['jobs'], isEmpty);
    });
  });

  group('a search for the queue', () {
    Future<String> listedSearch() async {
      for (var i = 0; i < 20; i++) {
        final (_, listed) = await send('GET', '/searches');
        final searches = listed['searches']! as List<Object?>;
        if (searches.isNotEmpty) {
          final search = searches.single! as Map<String, Object?>;
          expect(search['query'], 'Artist Song');
          return search['id']! as String;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      fail('the search was never listed');
    }

    test('is offered only to an extension that asks for searches', () async {
      await send('GET', '/jobs');
      expect(bridge.available, isTrue);
      expect(bridge.searchAvailable, isFalse, reason: 'an older copy');
      await send('GET', '/searches');
      expect(bridge.searchAvailable, isTrue);
    });

    test('hands back what the browser found', () async {
      final found = bridge.searchYoutube('Artist Song');
      final id = await listedSearch();
      await send('POST', '/searches/$id', json: {
        'videos': [
          {'videoId': 'dQw4w9WgXcQ'},
        ],
      });
      expect((await found).single['videoId'], 'dQw4w9WgXcQ');
      final (_, listed) = await send('GET', '/searches');
      expect(listed['searches'], isEmpty);
    });

    test('fails with the reason the browser gave', () async {
      final found = expectLater(
        bridge.searchYoutube('Artist Song'),
        throwsA(isA<SourceFailure>()
            .having((f) => f.message, 'message', contains('no results page'))),
      );
      final id = await listedSearch();
      await send('POST', '/searches/$id', json: {'message': 'no results page'});
      await found;
    });
  });

  group('a list from a streaming service', () {
    Map<String, Object?> list(List<String> ids, {bool collection = true}) => {
          'service': 'spotify',
          'url': 'https://open.spotify.com/playlist/abc',
          'title': 'Road mix',
          'isCollection': collection,
          'tracks': [
            for (final id in ids)
              {
                'id': id,
                'title': 'Song $id (feat. Guest)',
                'artists': ['Main', 'Second'],
                'album': 'Album',
                'durationMs': 185000,
              },
          ],
        };

    test('becomes a playlist of songs to be found elsewhere', () async {
      final (status, body) =
          await send('POST', '/import', json: list(['a', 'b', 'a']));
      expect(status, 200);
      expect(body['added'], 2);
      final track = env.library.trackBySource(
          const SourceRef(provider: 'spotify', id: 'a'))!;
      expect(track.title, 'Song a');
      expect(track.artist, 'Main');
      expect(track.duration, const Duration(seconds: 185));
      final playlist =
          env.library.playlists().singleWhere((p) => p.name == 'Road mix');
      expect(playlist.trackIds, hasLength(2));
      expect(playlist.origin, PlaylistOrigin.spotify);
    });

    test('sent again only adds what is new to the same playlist', () async {
      await send('POST', '/import', json: list(['a', 'b']));
      final (_, body) =
          await send('POST', '/import', json: list(['a', 'b', 'c']));
      expect(body['added'], 1);
      final playlist =
          env.library.playlists().singleWhere((p) => p.name == 'Road mix');
      expect(playlist.trackIds, hasLength(3));
    });

    test('a single track makes no playlist', () async {
      await send('POST', '/import', json: list(['a'], collection: false));
      expect(env.library.playlists().where((p) => p.name == 'Road mix'),
          isEmpty);
      expect(env.tracks.all(), hasLength(1));
    });

    test('Liked Songs are starred, in the order of the page', () async {
      final (status, _) = await send('POST', '/import', json: {
        'liked': true,
        'tracks': [
          {'id': 'older', 'position': 2, 'title': 'Older', 'artists': ['A']},
          {'id': 'newer', 'position': 1, 'title': 'Newer', 'artists': ['B']},
        ],
      });
      expect(status, 200);
      expect(
        env.library.playlistTracks(Playlist.likedId).map((t) => t.title),
        ['Newer', 'Older'],
      );
    });

    test('Liked Songs already in the library are starred, not added again',
        () async {
      // One known by its Spotify id, one only by name, filed without its guest.
      await send('POST', '/import', json: list(['known'], collection: false));
      env.addTrack(id: 'by-name', title: 'Duet', artist: 'Main');
      final liked = {
        'liked': true,
        'tracks': [
          {'id': 'known', 'position': 1, 'title': 'Song known', 'artists': ['Main']},
          {'id': 'x', 'position': 2, 'title': 'Duet (feat. Guest)', 'artists': ['Main', 'Guest']},
          {'id': 'new', 'position': 3, 'title': 'New', 'artists': ['Main']},
        ],
      };
      final (_, first) = await send('POST', '/import', json: liked);
      expect(first['added'], 1);
      expect(env.tracks.all(), hasLength(3));
      expect(env.library.playlistTracks(Playlist.likedId), hasLength(3));
      final (_, second) = await send('POST', '/import', json: liked);
      expect(second['added'], 0);
      expect(env.tracks.all(), hasLength(3));
    });

    test('an unknown service, an empty page and another link are refused',
        () async {
      for (final bad in <Map<String, Object?>>[
        {...list(['a']), 'service': 'elsewhere'},
        list([]),
        {'url': 'https://example.com/album/1'},
      ]) {
        final (status, body) = await send('POST', '/import', json: bad);
        expect(status, 400);
        expect(body['message'], isNotEmpty);
      }
      expect(env.tracks.all(), isEmpty);
      final (status, _) = await send('POST', '/import',
          json: list(['a']), withToken: 'wrong');
      expect(status, 401);
    });
  });
}
