import 'package:xplay_core/xplay_core.dart';

import '../data/settings/app_settings.dart';
import 'audius_source.dart';
import 'bandcamp_source.dart';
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
import 'ytdlp_source.dart';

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
      // Order is preference, and it is deliberately "most likely to have the
      // song" first rather than "most reliable" first — the matcher asks them
      // all at once and a tie goes to the earlier one, so a source that is
      // resting or refusing costs the others nothing.
      //
      // What the three of them are for is coverage of different quarters of a
      // real library. SoundCloud has the remixes, edits and phonk that YouTube
      // handles worst. Audius has electronic music and DJ sets. Bandcamp has
      // the independent label releases none of the others carry — whole
      // albums, metal, ambient, everything that was never put on a streaming
      // service. The last two also have no bot check of any kind, which is the
      // property that matters when the first two start refusing.
      //
      // Bandcamp is last of the three because its search states no length, so
      // its candidates are scored on name alone and should lose a tie to one
      // that could be checked against a duration. See [BandcampSource].
      fallbacks: [SoundcloudSource(), AudiusSource(), BandcampSource()],
      // Registered behind all of them, and only if yt-dlp is installed. See
      // [discoverYtDlp].
      ytDlpPath: settings.ytDlpPath,
      ytDlpCookiesPath: settings.youtubeCookiesPath,
      ytDlpProxy: settings.youtubeProxy,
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
    List<TrackSource> fallbacks = const [],
    String? ytDlpPath,
    String? ytDlpCookiesPath,
    String? ytDlpProxy,
    YoutubeSessionStore? youtubeSessions,
    SabrSessionStore? playbackSessions,
  })  : _fallbacks = [...fallbacks],
        _ytDlpPath = ytDlpPath,
        _ytDlpCookiesPath = ytDlpCookiesPath,
        _ytDlpProxy = ytDlpProxy,
        youtubeSessions = youtubeSessions ?? YoutubeSessionStore(),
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
  ///
  /// Growable, because one of them cannot be built synchronously: the yt-dlp
  /// sources exist only if there is a yt-dlp on this machine, and finding out
  /// means running it. See [discoverYtDlp].
  List<TrackSource> get fallbacks => List.unmodifiable(_fallbacks);
  final List<TrackSource> _fallbacks;

  /// A yt-dlp the user pointed at by hand, or null to look on `PATH`.
  final String? _ytDlpPath;

  /// Handed to yt-dlp when it is asked about YouTube: the same signed-in
  /// session and the same proxy the built-in extractor uses.
  ///
  /// Shared rather than configured twice, because they are settings about
  /// *YouTube* and not about either implementation of it — a user who has
  /// exported cookies and set a proxy has already answered this question.
  final String? _ytDlpCookiesPath;
  final String? _ytDlpProxy;

  /// Track lists only. Spotify never serves audio, by design.
  final CollectionSource spotify;

  final LyricsSource lyrics;
  final MetadataSource metadata;

  /// The source used to actually fetch audio.
  ///
  /// Spotify deliberately is not here: it provides track lists, never audio.
  TrackSource get audioSource => audio;

  /// Every source that can serve audio, best first.
  List<TrackSource> get audioSources => [audio, ..._fallbacks];

  /// Adds the yt-dlp-backed sources, if yt-dlp is installed.
  ///
  /// Separate from the constructor and deliberately not awaited into startup:
  /// locating the binary means running it, which costs a fraction of a second
  /// on a cold single-file build, and the app must not spend that before its
  /// first frame for a source most installs will not have. Until it resolves,
  /// the registry simply has one fewer fallback — which is exactly the state
  /// of a machine with no yt-dlp, so nothing has to handle a third case.
  ///
  /// Safe to call twice: the second call finds the source already registered
  /// and does nothing.
  ///
  /// [path] and [force] are what the settings screen uses. A yt-dlp the user
  /// has just pointed at, or just installed, has to be picked up without
  /// restarting — and this registry is not rebuilt when that setting changes,
  /// so the new path is handed in rather than read off the copy taken at
  /// construction. Whatever was registered before is dropped first, which is
  /// also how "look again" correctly ends with no source when the binary has
  /// been removed.
  Future<void> discoverYtDlp({String? path, bool force = false}) async {
    if (!force && _fallbacks.any((source) => source is YtDlpSource)) return;

    final binary = await YtDlpBinary.locate(configured: path ?? _ytDlpPath);

    _fallbacks.removeWhere((source) {
      if (source is! YtDlpSource) return false;
      source.close();
      return true;
    });
    if (binary == null) return;

    // A second route to YouTube, last in the order. Every other site yt-dlp
    // knows is one const away — see [YtDlpSite] — and the reason to add them
    // one at a time is that each one is a subprocess per search, so a registry
    // full of them turns one match into a dozen process launches.
    _fallbacks.add(
      YtDlpSource(
        site: YtDlpSite.youtube,
        binary: binary,
        cookiesPath: _ytDlpCookiesPath,
        proxy: _ytDlpProxy,
      ),
    );
  }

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
    for (final source in _fallbacks) {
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
