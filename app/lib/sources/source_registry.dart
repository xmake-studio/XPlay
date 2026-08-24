import 'package:xplay_core/xplay_core.dart';

import '../data/settings/app_settings.dart';
import 'deezer_source.dart';
import 'lrclib_source.dart';
import 'proxy_client.dart';
import 'soundcloud_source.dart';
import 'spotify_source.dart';
import 'track_source.dart';
import 'youtube_attestation.dart';
import 'youtube_sabr.dart';
import 'youtube_session.dart';
import 'youtube_source.dart';

/// What kind of thing a pasted string refers to.
enum LinkKind {
  youtubeVideo('YouTube video'),
  youtubePlaylist('YouTube playlist'),
  spotifyPlaylist('Spotify playlist'),
  spotifyAlbum('Spotify album'),
  spotifyTrack('Spotify track'),
  searchQuery('Search'),
  unknown('Unrecognised');

  const LinkKind(this.label);

  final String label;

  bool get isCollection =>
      this == LinkKind.youtubePlaylist ||
      this == LinkKind.spotifyPlaylist ||
      this == LinkKind.spotifyAlbum;
}

/// Owns every source adapter and works out which one handles a given input.
///
/// Everything above this talks to the registry rather than to a specific
/// provider, so adding a source is a change to this file plus one new class.
class SourceRegistry {
  /// Builds the registry the app uses, reading anything configurable out of
  /// [settings].
  ///
  /// A factory rather than a redirecting constructor because loading the
  /// YouTube session produces two things — the session and why it is or is not
  /// usable — and the settings screen needs the second one to say anything
  /// useful about a file that did not work.
  factory SourceRegistry({required AppSettings settings}) {
    final sessions = YoutubeSessionStore(settings.youtubeCookiesPath);
    final proxy = ProxyConfig.parse(settings.youtubeProxy);

    // The browser engine that makes downloads work at all from an address
    // YouTube has decided about. Built here but not started: it costs nothing
    // until a download needs a session, and then it costs one page load.
    final attestation =
        attestationSupported ? YoutubeAttestation() : null;
    final playback = SabrSessionStore(mint: attestation?.sessionFor);

    return SourceRegistry.of(
      audio: YoutubeSource(
        sessions: sessions,
        proxy: proxy,
        sabrSessions: playback,
      ),
      playbackSessions: playback,
      fallbacks: [SoundcloudSource()],
      spotify: SpotifySource(
        clientId: settings.spotifyClientId,
        clientSecret: settings.spotifyClientSecret,
      ),
      lyrics: LrclibSource(),
      metadata: DeezerSource(),
      youtubeSessions: sessions,
    );
  }

  /// Builds a registry from explicit providers.
  ///
  /// The whole app reaches its providers through this object, so this is the
  /// seam that lets the download and import pipelines be tested end to end
  /// without touching the network.
  SourceRegistry.of({
    required this.audio,
    required this.spotify,
    required this.lyrics,
    required this.metadata,
    this.fallbacks = const [],
    YoutubeSessionStore? youtubeSessions,
    SabrSessionStore? playbackSessions,
  })  : youtubeSessions = youtubeSessions ?? YoutubeSessionStore(),
        playbackSessions = playbackSessions ?? SabrSessionStore();

  /// Playback sessions handed over by the browser extension.
  ///
  /// Held here rather than inside the YouTube adapter because two parts of the
  /// app share it and neither owns the other: the adapter reads it when a
  /// download starts, and the browser bridge writes it when a tab hands one
  /// over. See [SabrSessionStore].
  final SabrSessionStore playbackSessions;

  /// The signed-in YouTube session in use, and what became of the file it was
  /// read from.
  ///
  /// Exposed because the settings screen both reads the status and points it
  /// at a new file; see [YoutubeSessionStore] for why the swap happens here
  /// rather than by rebuilding the registry.
  final YoutubeSessionStore youtubeSessions;

  /// The provider that serves audio, and can also read its own playlists.
  final AudioSource audio;

  /// Where to look when [audio] cannot or will not answer.
  ///
  /// YouTube throttles hard — a large import is thousands of searches, and it
  /// starts refusing long before the queue drains — and it has no copy at all
  /// of a good deal of what people import. A second source turns both of those
  /// from a failed track into a slower one.
  final List<TrackSource> fallbacks;

  /// Track lists only. Spotify never serves audio, by design.
  final CollectionSource spotify;

  final LyricsSource lyrics;
  final MetadataSource metadata;

  /// The source used to actually fetch audio.
  ///
  /// Spotify deliberately is not here: it provides track lists, never audio.
  TrackSource get audioSource => audio;

  /// Every source that can serve audio, best first.
  List<TrackSource> get audioSources => [audio, ...fallbacks];

  /// The audio source registered under [provider], or null when the ref came
  /// from somewhere that does not serve audio — a Spotify id, or a track that
  /// still needs matching.
  TrackSource? audioSourceFor(String provider) {
    for (final source in audioSources) {
      if (source.key == provider) return source;
    }
    return null;
  }

  List<CollectionSource> get collectionSources => [audio, spotify];

  /// Classifies a pasted string without doing any network work.
  LinkKind classify(String input) {
    final trimmed = input.trim();
    if (trimmed.isEmpty) return LinkKind.unknown;

    if (trimmed.contains('spotify')) {
      if (trimmed.contains('/playlist/') || trimmed.contains(':playlist:')) {
        return LinkKind.spotifyPlaylist;
      }
      if (trimmed.contains('/album/') || trimmed.contains(':album:')) {
        return LinkKind.spotifyAlbum;
      }
      if (trimmed.contains('/track/') || trimmed.contains(':track:')) {
        return LinkKind.spotifyTrack;
      }
    }

    final looksLikeUrl =
        trimmed.startsWith('http') || trimmed.contains('youtu');

    if (looksLikeUrl || _looksLikeBareId(trimmed)) {
      // A URL can carry both a video id and a list id. Treat it as a playlist
      // only when there is no video id, so "watch this video, which happens to
      // be in a playlist" imports the one video the user is looking at.
      final videoId = YoutubeSource.videoIdOf(trimmed);
      if (videoId != null) return LinkKind.youtubeVideo;
      if (trimmed.contains('list=') || _looksLikeBarePlaylistId(trimmed)) {
        return LinkKind.youtubePlaylist;
      }
      if (looksLikeUrl) return LinkKind.unknown;
    }

    return LinkKind.searchQuery;
  }

  /// The collection source that handles [url], or null.
  CollectionSource? collectionSourceFor(String url) {
    for (final source in collectionSources) {
      if (source.handles(url)) return source;
    }
    return null;
  }

  /// Rebuilds providers whose configuration lives in settings.
  ///
  /// Called when the user saves new Spotify credentials so the change takes
  /// effect without restarting.
  SourceRegistry withSettings(AppSettings settings) {
    close();
    return SourceRegistry(settings: settings);
  }

  static bool _looksLikeBareId(String value) =>
      RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(value) ||
      _looksLikeBarePlaylistId(value);

  static bool _looksLikeBarePlaylistId(String value) =>
      RegExp(r'^(PL|UU|LL|OL|RD|FL)[A-Za-z0-9_-]{10,}$').hasMatch(value);

  void close() {
    audio.close();
    for (final source in fallbacks) {
      source.close();
    }
    spotify.close();
    lyrics.close();
    metadata.close();
  }
}

/// Thrown by [SourceRegistry] consumers when nothing can handle the input.
XPlayFailure unrecognisedInput(String input) =>
    ImportFailure.unrecognisedLink(input: input);
