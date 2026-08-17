import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:xplay/downloads/file_downloader.dart';
import 'package:xplay/playback/audio_engine.dart';
import 'package:xplay/playback/audio_probe.dart';
import 'package:xplay/sources/source_models.dart';
import 'package:xplay/sources/track_source.dart';
import 'package:xplay_core/xplay_core.dart';

/// A programmable stand-in for the audio provider.
///
/// Every method is backed by a hook so a test can say "this video is
/// unavailable", "this one times out twice then works", or "this one streams
/// these exact bytes" without any network involved.
class FakeAudioSource implements AudioSource {
  FakeAudioSource({this.key = 'youtube'});

  @override
  final String key;

  @override
  String get displayName => 'Fake';

  /// Streams offered per source id (base id, without the `#start` suffix).
  final Map<String, List<StreamCandidate>> streams = {};

  /// Failures to throw from [resolveStreams], per base id. Thrown every time.
  final Map<String, XPlayFailure> resolveFailures = {};

  /// Failures thrown from [resolveStreams] once each, in order, then no more.
  ///
  /// For exercising a failure that clears on its own — a rate limit that
  /// expires, a service that comes back — where the permanent map would just
  /// exhaust the retries.
  final Map<String, List<XPlayFailure>> resolveFailureQueue = {};

  /// Failures to throw from [download] once the bytes start flowing.
  final Map<String, XPlayFailure> downloadFailures = {};

  /// Ids that fail the given number of times before succeeding, used to
  /// exercise the retry path.
  final Map<String, int> transientFailures = {};

  /// Search results returned for any query, in order.
  List<SourceTrack> searchResults = const [];

  /// Thrown from [search] instead of answering, for the source that is
  /// refusing to talk to us.
  XPlayFailure? searchFailure;

  /// Failures thrown from [search] once each, in order, then no more.
  ///
  /// A search is asked several queries in a row, and a source refusing only
  /// the first of them — the specific one, carrying the artist's name — is the
  /// ordinary shape of a YouTube refusal rather than an exotic one.
  final List<XPlayFailure> searchFailureQueue = [];

  /// Details returned by [details], keyed by base id.
  final Map<String, SourceTrack> detailsById = {};

  final List<String> resolveCalls = [];
  final List<String> downloadCalls = [];
  final List<String> searchCalls = [];

  /// Bytes handed to the downloader for each chunk of a transfer.
  List<List<int>> chunks = [
    List<int>.filled(512, 1),
    List<int>.filled(512, 2),
  ];

  /// Awaited before the first chunk, so a test can hold a transfer open.
  Completer<void>? gate;

  /// Paused between chunks, so a transfer lasts long enough to report progress.
  ///
  /// [FileDownloader] only calls back every 250 ms, so a transfer that finishes
  /// in one turn of the event loop reports exactly once — at the end, where
  /// everything is consistent by construction. Anything about what the queue
  /// looks like *during* a transfer needs the ticks in between.
  Duration chunkDelay = Duration.zero;

  bool closed = false;

  @override
  Future<List<SourceTrack>> search(String query, {int limit = 20}) async {
    searchCalls.add(query);
    if (searchFailureQueue.isNotEmpty) throw searchFailureQueue.removeAt(0);
    final failure = searchFailure;
    if (failure != null) throw failure;
    return searchResults.take(limit).toList();
  }

  @override
  Future<SourceTrack> details(SourceRef ref) async {
    final found = detailsById[ref.baseId];
    if (found != null) return found;
    throw SourceFailure.unavailable(title: ref.baseId);
  }

  @override
  Future<List<StreamCandidate>> resolveStreams(SourceRef ref) async {
    resolveCalls.add(ref.baseId);
    await _maybeFail(ref.baseId);
    final queued = resolveFailureQueue[ref.baseId];
    if (queued != null && queued.isNotEmpty) throw queued.removeAt(0);
    final failure = resolveFailures[ref.baseId];
    if (failure != null) throw failure;
    return streams[ref.baseId] ?? const [];
  }

  @override
  Stream<List<int>> download(SourceRef ref, StreamCandidate stream) async* {
    downloadCalls.add(ref.baseId);
    final held = gate;
    if (held != null) await held.future;
    final failure = downloadFailures[ref.baseId];
    if (failure != null) throw failure;
    for (final chunk in chunks) {
      if (chunkDelay > Duration.zero) await Future<void>.delayed(chunkDelay);
      yield chunk;
    }
  }

  Future<void> _maybeFail(String baseId) async {
    final remaining = transientFailures[baseId];
    if (remaining == null || remaining <= 0) return;
    transientFailures[baseId] = remaining - 1;
    throw NetworkFailure.timeout(what: 'The download');
  }

  @override
  bool handles(String url) => !url.contains('spotify');

  @override
  Future<SourceCollection> collection(String url) async => SourceCollection(
        title: 'Fake collection',
        tracks: searchResults,
        origin: PlaylistOrigin.youtube,
        sourceUrl: url,
      );

  @override
  void close() => closed = true;
}

/// A collection-only provider, standing in for Spotify.
class FakeCollectionSource implements CollectionSource {
  FakeCollectionSource({this.prefix = 'spotify'});

  final String prefix;
  SourceCollection? result;
  XPlayFailure? failure;
  bool closed = false;

  @override
  bool handles(String url) => url.contains(prefix);

  @override
  Future<SourceCollection> collection(String url) async {
    final problem = failure;
    if (problem != null) throw problem;
    return result ??
        SourceCollection(
          title: 'Fake playlist',
          tracks: const [],
          origin: PlaylistOrigin.spotify,
          sourceUrl: url,
        );
  }

  @override
  void close() => closed = true;
}

class FakeLyricsSource implements LyricsSource {
  Lyrics? result;
  Object? throws;
  int findCalls = 0;
  bool closed = false;

  @override
  String get displayName => 'Fake lyrics';

  @override
  Future<Lyrics?> find({
    required String trackId,
    required String title,
    required String artist,
    required Duration duration,
    String? album,
  }) async {
    findCalls++;
    final problem = throws;
    if (problem != null) throw problem;
    final found = result;
    if (found == null) return null;
    return Lyrics(
      trackId: trackId,
      source: found.source,
      fetchedAt: found.fetchedAt,
      plainText: found.plainText,
      lines: found.lines,
    );
  }

  @override
  Future<List<LyricsMatch>> searchByText(String text, {int limit = 20}) async =>
      const [];

  @override
  void close() => closed = true;
}

class FakeMetadataSource implements MetadataSource {
  TrackMetadata? result;
  Object? throws;
  int lookupCalls = 0;
  bool closed = false;

  @override
  String get displayName => 'Fake metadata';

  @override
  Future<TrackMetadata?> lookup({
    required String title,
    required String artist,
    Duration? duration,
  }) async {
    lookupCalls++;
    final problem = throws;
    if (problem != null) throw problem;
    return result;
  }

  @override
  void close() => closed = true;
}

/// Writes nothing to disk; records what it was asked to transfer.
class FakeFileDownloader implements FileDownloader {
  final List<String> saved = [];

  /// Set to make every transfer fail after the bytes are consumed.
  XPlayFailure? failure;

  @override
  Future<int> save({
    required Stream<List<int>> bytes,
    required String partialPath,
    required void Function(DownloadProgress progress) onProgress,
    CancellationToken? cancellation,
    int expectedBytes = 0,
  }) async {
    var written = 0;
    await for (final chunk in bytes) {
      cancellation?.throwIfCancelled();
      written += chunk.length;
      onProgress(
        DownloadProgress(
          bytesDone: written,
          bytesTotal: expectedBytes,
          bytesPerSecond: 1000,
        ),
      );
    }
    final problem = failure;
    if (problem != null) throw problem;
    saved.add(partialPath);
    return written;
  }
}

/// Serves cover images to the download queue.
///
/// Artwork is fetched with an ordinary GET rather than through [JsonHttp], so
/// this is the seam that lets a test assert the bytes really landed on disk.
class FakeArtworkServer {
  /// URLs that were asked for, in order.
  final List<String> requested = [];

  /// The bytes any request gets back. Empty stands for "no image here".
  List<int> bytes = List<int>.filled(64, 9);

  /// Status to answer with, for testing a cover that has gone missing.
  int status = 200;

  /// Which URLs refuse, for testing a fallback to a second address.
  bool Function(String url)? failFor;

  late final http.Client client = MockClient((request) async {
    final url = request.url.toString();
    requested.add(url);
    if (failFor?.call(url) ?? false) return http.Response('', 404);
    if (status != 200) return http.Response('', status);
    return http.Response.bytes(bytes, 200);
  });
}

/// Reports a fixed duration instead of opening a decoder.
class FakeAudioProbe implements AudioProbe {
  Duration duration = const Duration(minutes: 3, seconds: 20);
  final List<String> probed = [];
  bool disposed = false;

  @override
  Future<Duration> durationOf(String path) async {
    probed.add(path);
    return duration;
  }

  @override
  void dispose() => disposed = true;
}

/// An [AudioEngine] that records calls and lets a test drive its status.
class FakeAudioEngine implements AudioEngine {
  final ValueNotifier<EngineStatus> _status =
      ValueNotifier<EngineStatus>(const EngineStatus());
  final StreamController<void> _completions =
      StreamController<void>.broadcast();
  final StreamController<XPlayFailure> _errors =
      StreamController<XPlayFailure>.broadcast();

  final List<String> loaded = [];

  /// The offset each [load] was asked to begin at.
  ///
  /// Recorded separately from [seeks] because the difference between the two
  /// is a real bug and not an implementation detail: libmpv drops a seek
  /// issued between opening a file and playing it, so a clip that arrives as
  /// a seek starts from the beginning of the file instead.
  final List<Duration> startedAt = [];

  final List<Duration> seeks = [];
  final List<double> amplitudes = [];
  final List<
      ({
        EqualizerSettings equalizer,
        TempoSettings tempo,
        ReverbSettings reverb
      })> dsp = [];

  int playCalls = 0;
  int pauseCalls = 0;
  int stopCalls = 0;

  /// Thrown by the next [load]. Cleared once used.
  XPlayFailure? loadFailure;

  /// Loads to hold open, keyed by a fragment of the path.
  ///
  /// The player's job is to keep one track change from overtaking another, and
  /// that cannot be tested against a backend whose `load` finishes in the same
  /// microtask it was called in. Holding *one* file open lets a test make a
  /// slow load and a fast one race in a fixed order.
  final Map<String, Completer<void>> loadGates = {};

  @override
  ValueListenable<EngineStatus> get status => _status;

  @override
  Stream<void> get completions => _completions.stream;

  @override
  Stream<XPlayFailure> get errors => _errors.stream;

  @override
  Future<void> initialize() async {}

  @override
  Future<void> load(
    String absolutePath, {
    Duration startAt = Duration.zero,
    String title = 'this track',
  }) async {
    for (final entry in loadGates.entries) {
      if (absolutePath.contains(entry.key)) {
        await entry.value.future;
        break;
      }
    }
    final failure = loadFailure;
    if (failure != null) {
      loadFailure = null;
      throw failure;
    }
    loaded.add(absolutePath);
    startedAt.add(startAt);
    _status.value = EngineStatus(
      state: EngineState.ready,
      position: startAt,
      duration: const Duration(minutes: 3),
    );
  }

  @override
  Future<void> play() async {
    playCalls++;
    _status.value = _status.value.copyWith(state: EngineState.playing);
  }

  @override
  Future<void> pause() async {
    pauseCalls++;
    _status.value = _status.value.copyWith(state: EngineState.paused);
  }

  @override
  Future<void> stop() async {
    stopCalls++;
    _status.value = const EngineStatus();
  }

  @override
  Future<void> seek(Duration position) async {
    seeks.add(position);
    _status.value = _status.value.copyWith(position: position);
  }

  @override
  Future<void> setAmplitude(double amplitude) async =>
      amplitudes.add(amplitude);

  @override
  bool supportsReverb = true;

  @override
  Future<void> setTempo(TempoSettings tempo) async => dsp.add((
        equalizer: EqualizerSettings.flat,
        tempo: tempo,
        reverb: ReverbSettings.off,
      ));

  @override
  Future<void> setDsp({
    required EqualizerSettings equalizer,
    required TempoSettings tempo,
    ReverbSettings reverb = ReverbSettings.off,
    bool normalizeLoudness = false,
  }) async =>
      dsp.add((equalizer: equalizer, tempo: tempo, reverb: reverb));

  // ---- test drivers -------------------------------------------------------

  /// Moves the playhead as if the backend reported a new position.
  void emitPosition(Duration position) {
    _status.value = _status.value.copyWith(
      position: position,
      state: EngineState.playing,
    );
  }

  void emitDuration(Duration duration) {
    _status.value = _status.value.copyWith(duration: duration);
  }

  /// Fires the natural end-of-track event.
  void emitCompletion() {
    _status.value = _status.value.copyWith(state: EngineState.completed);
    _completions.add(null);
  }

  void emitError(XPlayFailure failure) => _errors.add(failure);

  @override
  Future<void> dispose() async {
    await _completions.close();
    await _errors.close();
    _status.dispose();
  }
}
