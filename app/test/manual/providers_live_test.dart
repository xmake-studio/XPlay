@Tags(['manual'])
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/domain/download_job.dart';
import 'package:xplay/sources/deezer_source.dart';
import 'package:xplay/sources/lrclib_source.dart';
import 'package:xplay/sources/spotify_source.dart';
import 'package:xplay/sources/youtube_source.dart';
import 'package:xplay_core/xplay_core.dart';

import '../support/env.dart';

/// Live checks against every service XPlay talks to.
///
/// Excluded from the normal run: they need a connection and they depend on
/// third parties staying up, so a failure here is a report about the outside
/// world, not necessarily about this code.
///
///   flutter test test/manual --run-skipped
///
/// Spotify needs credentials, which are personal. Set them to include it:
///   XPLAY_SPOTIFY_ID / XPLAY_SPOTIFY_SECRET
/// Why the Spotify checks sat out, when they do.
const String _spotifyNote =
    'Spotify needs your own app credentials: set XPLAY_SPOTIFY_ID and '
    'XPLAY_SPOTIFY_SECRET.';

void main() {
  const timeout = Timeout(Duration(minutes: 3));

  group('YouTube', () {
    late YoutubeSource source;

    setUp(() => source = YoutubeSource());
    tearDown(() => source.close());

    test('search returns usable results', () async {
      final results = await source.search('daft punk around the world');

      expect(results, isNotEmpty);
      final first = results.first;
      expect(first.title.trim(), isNotEmpty);
      expect(first.artist.trim(), isNotEmpty);
      expect(first.duration, greaterThan(Duration.zero));
      expect(first.ref.provider, 'youtube');
      // ignore: avoid_print
      print('  top hit: ${first.artist} - ${first.title} (${first.duration})');
    }, timeout: timeout);

    test('details carry the description chapters are read from', () async {
      const ref = SourceRef(provider: 'youtube', id: 'dQw4w9WgXcQ');
      final details = await source.details(ref);

      expect(details.title.trim(), isNotEmpty);
      expect(details.duration, greaterThan(Duration.zero));
      expect(details.artworkUrl, isNotNull);
    }, timeout: timeout);

    test('an unavailable video fails with a message worth reading', () async {
      // A well-formed id that does not resolve to anything.
      const ref = SourceRef(provider: 'youtube', id: 'aaaaaaaaaaa');

      await expectLater(
        source.resolveStreams(ref),
        throwsA(
          isA<XPlayFailure>()
              .having((f) => f.message, 'message', isNotEmpty)
              .having((f) => f.hint, 'hint', isNotNull),
        ),
      );
    }, timeout: timeout);
  });

  group('a real download, end to end', () {
    test('a YouTube track lands on disk and joins the library', () async {
      // Real provider, real bytes, real file store — only the audio backend
      // is absent, and downloads never touch it.
      final env = await newTestEnv(
        retryDelay: const Duration(seconds: 1),
        liveAudio: YoutubeSource(),
      );

      final track = env.addTrack(
        title: 'Live download probe',
        artist: 'XPlay tests',
        source: const SourceRef(provider: 'youtube', id: 'dQw4w9WgXcQ'),
      );

      env.downloads.enqueue(track, quality: AudioQuality.compact);
      await env.waitFor(
        () =>
            env.stateOf(track.id) == DownloadState.completed ||
            env.stateOf(track.id) == DownloadState.failed,
        describe: 'the download to finish',
        timeout: const Duration(minutes: 2),
      );

      final job = env.jobFor(track.id)!;
      expect(
        job.state,
        DownloadState.completed,
        reason: 'download failed: ${job.failure?.message}',
      );

      final stored = env.library.track(track.id)!;
      final audio = stored.audio!;
      final file = File(env.storage.absolutePath(audio.relativePath));

      expect(file.existsSync(), isTrue);
      expect(file.lengthSync(), audio.sizeBytes);
      expect(audio.sizeBytes, greaterThan(100 * 1024));
      expect(audio.codec.isPlayable, isTrue);
      expect(env.library.audioPath(stored), isNotNull);

      // ignore: avoid_print
      print('  stored ${audio.relativePath} '
          '(${audio.codec.label} ${audio.bitrateKbps} kbps, '
          '${(audio.sizeBytes / 1048576).toStringAsFixed(2)} MB)');
    }, timeout: const Timeout(Duration(minutes: 5)));
  });

  group('Deezer', () {
    test('finds cover art and an album for a well-known track', () async {
      final deezer = DeezerSource();
      addTearDown(deezer.close);

      final metadata = await deezer.lookup(
        title: 'Around the World',
        artist: 'Daft Punk',
        duration: const Duration(minutes: 7, seconds: 9),
      );

      expect(metadata, isNotNull, reason: 'Deezer knows this one');
      expect(metadata!.artworkUrl, isNotNull);
      expect(metadata.album, isNotNull);
      // ignore: avoid_print
      print('  ${metadata.album} (${metadata.year}) '
          'genres=${metadata.genres}');
    }, timeout: timeout);

    test('a song that does not exist returns nothing, quietly', () async {
      final deezer = DeezerSource();
      addTearDown(deezer.close);

      expect(
        await deezer.lookup(
          title: 'Zzzq Nonexistent Track Xyzzy',
          artist: 'Nobody At All Qqq',
        ),
        isNull,
      );
    }, timeout: timeout);
  });

  group('LRCLIB', () {
    test('returns synced lyrics for a well-known track', () async {
      final lrclib = LrclibSource();
      addTearDown(lrclib.close);

      final lyrics = await lrclib.find(
        trackId: 'probe',
        title: 'Nightcall',
        artist: 'Kavinsky',
        duration: const Duration(minutes: 4, seconds: 18),
      );

      expect(lyrics, isNotNull, reason: 'LRCLIB has this one');
      expect(lyrics!.isEmpty, isFalse);
      // ignore: avoid_print
      print('  ${lyrics.isSynced ? 'synced' : 'plain'}, '
          '${lyrics.lines.length} lines');
    }, timeout: timeout);

    test('searching by a remembered line finds the song', () async {
      final lrclib = LrclibSource();
      addTearDown(lrclib.close);

      final matches = await lrclib.searchByText('never gonna give you up');
      expect(matches, isNotEmpty);
      // ignore: avoid_print
      print('  ${matches.length} matches, first: '
          '${matches.first.artist} - ${matches.first.title}');
    }, timeout: timeout);
  });

  group('Spotify', () {
    final clientId = Platform.environment['XPLAY_SPOTIFY_ID'];
    final clientSecret = Platform.environment['XPLAY_SPOTIFY_SECRET'];
    final configured =
        (clientId?.isNotEmpty ?? false) && (clientSecret?.isNotEmpty ?? false);

    test('reads a public playlist', () async {
      if (!configured) {
        markTestSkipped(_spotifyNote);
        return;
      }
      final spotify = SpotifySource(
        clientId: clientId,
        clientSecret: clientSecret,
      );
      addTearDown(spotify.close);

      final collection = await spotify.collection(
        'https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M',
      );

      expect(collection.tracks, isNotEmpty);
      expect(collection.tracks.first.ref.provider, 'spotify');
      expect(collection.tracks.first.duration, greaterThan(Duration.zero));
      // ignore: avoid_print
      print('  "${collection.title}": ${collection.length} tracks');
    },
        timeout: timeout);

    test('a Spotify track can be matched to real audio', () async {
      if (!configured) {
        markTestSkipped(_spotifyNote);
        return;
      }
      final spotify = SpotifySource(
        clientId: clientId,
        clientSecret: clientSecret,
      );
      addTearDown(spotify.close);
      final youtube = YoutubeSource();
      addTearDown(youtube.close);

      final collection = await spotify.collection(
        'https://open.spotify.com/track/0DiWol3AO6WpXZgp0goxAV',
      );
      final wanted = collection.tracks.single;

      final results = await youtube.search('${wanted.artist} ${wanted.title}');
      expect(results, isNotEmpty);
      // ignore: avoid_print
      print('  "${wanted.artist} - ${wanted.title}" -> '
          '"${results.first.artist} - ${results.first.title}"');
    },
        timeout: timeout);
  });
}
