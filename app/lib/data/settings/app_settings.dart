import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/app_log.dart';
import '../../core/ids.dart';
import '../db/app_database.dart';

/// Which palette the app uses.
///
/// Mirrors Flutter's `ThemeMode` rather than reusing it so that this file, and
/// the settings row it drives, stay free of a Material import.
enum AppThemeMode {
  system('Match system'),
  light('Light'),
  dark('Dark');

  const AppThemeMode(this.label);

  final String label;

  static AppThemeMode fromName(String? name) => AppThemeMode.values.firstWhere(
        (mode) => mode.name == name,
        orElse: () => AppThemeMode.system,
      );
}

/// How hard the bulk download queue is allowed to pull.
///
/// Expressed as a multiple of the speed the track would play at, on the theory
/// that a transfer running at hundreds of times realtime is not a shape
/// playback ever produces and is therefore visible.
///
/// That theory was measured against the live service and did not hold, which is
/// why the default is now [unlimited]. What YouTube actually throttles is a
/// *range-less* read: one plain GET of a whole stream is served at roughly
/// twice playback rate (0.03 MB/s observed), while the same file pulled in
/// ranged windows comes down at 2–4 MB/s. XPlay already walks ranged windows,
/// so it is already past the only byte-rate limit there is, and holding the
/// result back to 6× realtime cost 20–40× throughput to defend against nothing.
/// Twelve and sixteen track runs at full speed drew no refusal of any kind.
///
/// The real refusal — `LOGIN_REQUIRED`, "sign in to confirm you're not a bot" —
/// is not earned by speed. It is earned by opening many parallel ranges against
/// one stream URL, which burned the visitor id every time it was tried, and it
/// is answered by minting a new visitor id rather than by slowing down. See
/// [YoutubeSource] for that half.
///
/// The scale is kept, and the settings entry with it, because all of the above
/// is one address on one evening. If a long run does start collecting refusals,
/// turning this back up is the dial to reach for first.
enum BulkPace {
  patient('Patient', 3),
  balanced('Balanced', 6),
  fast('Fast', 12),

  /// No pacing, and the default: the measurements above found nothing for the
  /// throttle to protect.
  unlimited('Full speed', 0);

  const BulkPace(this.label, this.multiplier);

  final String label;

  /// Times realtime. Zero means unpaced.
  final double multiplier;

  String get describe => multiplier == 0
      ? 'Downloads as fast as the connection allows'
      : '${multiplier.toInt()}× playback speed for imports';

  static BulkPace fromName(String? name) => BulkPace.values.firstWhere(
        (pace) => pace.name == name,
        orElse: () => BulkPace.unlimited,
      );
}

/// Everything the app remembers between launches.
///
/// One immutable object rather than scattered keys: the whole thing is read
/// once at startup and written as a single JSON row, so a save can never leave
/// half the settings updated.
@immutable
class AppSettings {
  const AppSettings({
    required this.deviceId,
    this.volume = 0.7,
    this.volumeRangeDb = 60,
    this.repeat = RepeatMode.all,
    this.shuffle = ShuffleMode.off,
    this.equalizer,
    this.tempo = TempoSettings.normal,
    this.reverb = ReverbSettings.off,
    this.downloadQuality = AudioQuality.high,
    this.maxConcurrentDownloads = 6,
    this.mediaRootOverride,
    this.autoFetchLyrics = true,
    this.autoFetchArtwork = true,
    this.verboseLogging = false,
    this.librarySort = TrackSort.recentlyAdded,
    this.themeMode = AppThemeMode.system,
    this.followSystemAccent = true,
    this.autoUpdate = true,
    this.syncServerUrl,
    this.syncUsername,
    this.syncToken,
    this.allowInsecureSync = false,
    this.lanSyncEnabled = true,
    this.deviceName = 'XPlay',
    this.spotifyClientId,
    this.spotifyClientSecret,
    this.spotifyRefreshToken,
    this.youtubeCookiesPath,
    this.youtubeProxy,
    this.ytDlpPath,
    this.browserBridgeEnabled = true,
    this.browserBridgePort = 47713,
    this.browserBridgeToken,
    this.bulkPace = BulkPace.unlimited,
    this.learnedSpacing = const {},
    this.railWidth = 216,
    this.normalizeLoudness = false,
    this.disabledSources = defaultDisabledSources,
  });

  /// Stable per-install identifier used by the sync server.
  final String deviceId;
  final String deviceName;

  /// Slider position in 0..1, not amplitude. [VolumeCurve] maps it.
  final double volume;

  /// How steep the volume curve is, in decibels of travel.
  final double volumeRangeDb;

  final RepeatMode repeat;
  final ShuffleMode shuffle;

  /// Null means "never configured", which is treated as flat and disabled.
  final EqualizerSettings? equalizer;
  final TempoSettings tempo;
  final ReverbSettings reverb;

  final AudioQuality downloadQuality;
  final int maxConcurrentDownloads;

  /// Custom library location, or null for the platform default.
  final String? mediaRootOverride;

  final bool autoFetchLyrics;
  final bool autoFetchArtwork;

  /// Whether the log keeps debug lines as well as the rest.
  ///
  /// Off by default because debug is noisy and the ring buffer is finite. It
  /// is here at all because the questions that need it are the ones a release
  /// build cannot otherwise answer — which route a download took, what a
  /// playback session's proof of origin looked like — and asking a user to
  /// install a debug build to find out is not a diagnostic path.
  final bool verboseLogging;
  final TrackSort librarySort;

  /// Light, dark, or whatever the OS is set to. Defaults to following the OS.
  final AppThemeMode themeMode;

  /// Whether the accent is the one picked in Windows rather than XPlay's.
  final bool followSystemAccent;

  /// Whether new releases are looked for and downloaded without being asked.
  final bool autoUpdate;

  final String? syncServerUrl;
  final String? syncUsername;

  /// Bearer token from the last successful login. Not a password.
  final String? syncToken;

  /// Opt-in to sending credentials over plain http, for trusted LANs.
  final bool allowInsecureSync;

  /// Whether XPlay announces itself on the local network and exchanges library
  /// changes directly with other running XPlay instances.
  ///
  /// On by default: the exchange is metadata-only, restricted to private
  /// addresses, and only ever happens between devices that announced each
  /// other. The toggle is for the one situation where that is not wanted —
  /// a shared or untrusted network.
  final bool lanSyncEnabled;

  /// Spotify app credentials from the user's own developer dashboard.
  ///
  /// Client Credentials flow only: this reads public playlist contents and
  /// never signs in to, or touches, the user's Spotify account.
  final String? spotifyClientId;
  final String? spotifyClientSecret;

  /// Long-lived token for the account the user connected, from the PKCE sign-in
  /// that reads Liked Songs.
  ///
  /// Not a password and not the client secret: it grants exactly the one scope
  /// that was consented to — reading the library — and the user can revoke it
  /// from their Spotify account page at any time.
  final String? spotifyRefreshToken;

  /// Path to a Netscape-format `cookies.txt` holding a YouTube sign-in.
  ///
  /// A path rather than the cookies themselves: the file is re-read at startup
  /// and whenever it is changed, so refreshing the session is a re-export
  /// rather than a re-import, and the credentials never sit in the settings
  /// row waiting to be synced somewhere they should not go.
  final String? youtubeCookiesPath;

  /// An HTTP proxy to reach YouTube through, or null to use the ordinary
  /// connection.
  ///
  /// Only YouTube's traffic moves. The refusal this exists for is a decision
  /// about the exit address rather than about the app, so sending playback,
  /// sync and the other sources the same way would pay a detour for nothing
  /// and put more of the user's activity through a third party than the
  /// problem calls for.
  ///
  /// Stored as typed rather than parsed, so a mistyped entry is still on the
  /// screen to be corrected. See [ProxyConfig.parse] for what is accepted.
  final String? youtubeProxy;

  /// Where yt-dlp lives, or null to look for it on `PATH` and beside the app.
  ///
  /// Not bundled and not installed by XPlay: the whole reason to reach for
  /// yt-dlp is that it is updated within days of a site changing, and a copy
  /// shipped inside a release would be as stale as that release. So it is a
  /// path to something the user keeps up to date themselves, and the sources
  /// behind it are simply absent when there is nothing to point at.
  final String? ytDlpPath;

  /// Whether the loopback endpoint the browser extension hands audio to is
  /// listening.
  ///
  /// On by default, because an open port on loopback that answers nothing
  /// without the token is a smaller cost than a feature nobody discovers. It
  /// is a switch rather than a constant so a user who does not use the
  /// extension can close the socket entirely.
  final bool browserBridgeEnabled;

  /// Port the bridge listens on. Must match what the extension is pointed at.
  ///
  /// The default is high, fixed and unremarkable: fixed so the extension has
  /// something to try first, high so it collides with nothing that matters,
  /// changeable because something else may already have it.
  final int browserBridgePort;

  /// Shared secret the extension sends with every bridge request.
  ///
  /// Generated on first use and shown in settings for the user to paste in
  /// once. Null means the bridge has never been paired, and it then refuses
  /// everything: a port that accepts uploads from anything on the machine is
  /// not a feature.
  final String? browserBridgeToken;

  final BulkPace bulkPace;

  /// Request spacing the rate governor has learned, in milliseconds per
  /// provider.
  ///
  /// Kept across launches because it was learned by being refused, and
  /// starting from nothing every time means rediscovering today's limit the
  /// same expensive way.
  final Map<String, int> learnedSpacing;

  /// Where the user has dragged the boundary between the playlists rail and the
  /// tracks beside it.
  ///
  /// Local, like the theme: this is how *this* screen is arranged, and it has
  /// no business travelling to a phone whose window is a different shape.
  /// Clamped on read rather than trusted, so a settings row written by a build
  /// with different bounds cannot produce a rail wider than the window.
  final double railWidth;

  /// Whether playback evens out how loud tracks are against each other.
  ///
  /// Off by default: it is a filter in the chain, and a library that was
  /// downloaded from one source at one quality is already fairly consistent.
  /// See `DspFilters.loudnessStage` for what it does and where it does not
  /// work — the Android backend has no filter that can.
  final bool normalizeLoudness;

  /// Audio sources the user has switched off for searching, by key.
  ///
  /// Searching is all this switches: the matcher, the search box, the versions
  /// browser and the source picker stop asking a source that is off, while a
  /// link pasted from it still imports and a track already matched to it
  /// still downloads. Stored as what is *off* so a source added in a later
  /// version starts out on.
  final Set<String> disabledSources;

  /// Off until asked for: the Internet Archive answers a search by opening
  /// several uploads to look inside them, which is slow to wait on for every
  /// track of a large import and rarely finds a current song. Its links work
  /// regardless.
  static const Set<String> defaultDisabledSources = {'archive'};

  bool get hasYoutubeSession =>
      youtubeCookiesPath != null && youtubeCookiesPath!.trim().isNotEmpty;

  /// Whether an account has been connected, which is what Liked Songs needs.
  ///
  /// Only the client id matters besides: PKCE deliberately does not use the
  /// secret, so reading your own library needs less configuration than reading
  /// a public playlist does.
  bool get hasSpotifyAccount =>
      (spotifyClientId?.isNotEmpty ?? false) &&
      (spotifyRefreshToken?.isNotEmpty ?? false);

  bool get hasSpotifyCredentials =>
      (spotifyClientId?.isNotEmpty ?? false) &&
      (spotifyClientSecret?.isNotEmpty ?? false);

  EqualizerSettings get equalizerOrFlat => equalizer ?? EqualizerSettings.flat;

  VolumeCurve get volumeCurve => VolumeCurve(dynamicRangeDb: volumeRangeDb);

  bool get hasSyncServer =>
      syncServerUrl != null && syncServerUrl!.trim().isNotEmpty;

  bool get isSignedIn => hasSyncServer && (syncToken?.isNotEmpty ?? false);

  AppSettings copyWith({
    double? volume,
    double? volumeRangeDb,
    RepeatMode? repeat,
    ShuffleMode? shuffle,
    EqualizerSettings? equalizer,
    TempoSettings? tempo,
    ReverbSettings? reverb,
    AudioQuality? downloadQuality,
    int? maxConcurrentDownloads,
    Object? mediaRootOverride = _unset,
    bool? autoFetchLyrics,
    bool? autoFetchArtwork,
    bool? verboseLogging,
    TrackSort? librarySort,
    AppThemeMode? themeMode,
    bool? followSystemAccent,
    bool? autoUpdate,
    Object? syncServerUrl = _unset,
    Object? syncUsername = _unset,
    Object? syncToken = _unset,
    bool? allowInsecureSync,
    bool? lanSyncEnabled,
    String? deviceId,
    String? deviceName,
    Object? spotifyClientId = _unset,
    Object? spotifyClientSecret = _unset,
    Object? spotifyRefreshToken = _unset,
    Object? youtubeCookiesPath = _unset,
    Object? youtubeProxy = _unset,
    Object? ytDlpPath = _unset,
    bool? browserBridgeEnabled,
    int? browserBridgePort,
    Object? browserBridgeToken = _unset,
    BulkPace? bulkPace,
    Map<String, int>? learnedSpacing,
    double? railWidth,
    bool? normalizeLoudness,
    Set<String>? disabledSources,
  }) =>
      AppSettings(
        deviceId: deviceId ?? this.deviceId,
        deviceName: deviceName ?? this.deviceName,
        volume: volume ?? this.volume,
        volumeRangeDb: volumeRangeDb ?? this.volumeRangeDb,
        repeat: repeat ?? this.repeat,
        shuffle: shuffle ?? this.shuffle,
        equalizer: equalizer ?? this.equalizer,
        tempo: tempo ?? this.tempo,
        reverb: reverb ?? this.reverb,
        downloadQuality: downloadQuality ?? this.downloadQuality,
        maxConcurrentDownloads:
            maxConcurrentDownloads ?? this.maxConcurrentDownloads,
        mediaRootOverride: mediaRootOverride == _unset
            ? this.mediaRootOverride
            : mediaRootOverride as String?,
        autoFetchLyrics: autoFetchLyrics ?? this.autoFetchLyrics,
        autoFetchArtwork: autoFetchArtwork ?? this.autoFetchArtwork,
        verboseLogging: verboseLogging ?? this.verboseLogging,
        librarySort: librarySort ?? this.librarySort,
        themeMode: themeMode ?? this.themeMode,
        followSystemAccent: followSystemAccent ?? this.followSystemAccent,
        autoUpdate: autoUpdate ?? this.autoUpdate,
        syncServerUrl: syncServerUrl == _unset
            ? this.syncServerUrl
            : syncServerUrl as String?,
        syncUsername:
            syncUsername == _unset ? this.syncUsername : syncUsername as String?,
        syncToken: syncToken == _unset ? this.syncToken : syncToken as String?,
        allowInsecureSync: allowInsecureSync ?? this.allowInsecureSync,
        lanSyncEnabled: lanSyncEnabled ?? this.lanSyncEnabled,
        spotifyClientId: spotifyClientId == _unset
            ? this.spotifyClientId
            : spotifyClientId as String?,
        spotifyClientSecret: spotifyClientSecret == _unset
            ? this.spotifyClientSecret
            : spotifyClientSecret as String?,
        spotifyRefreshToken: spotifyRefreshToken == _unset
            ? this.spotifyRefreshToken
            : spotifyRefreshToken as String?,
        youtubeCookiesPath: youtubeCookiesPath == _unset
            ? this.youtubeCookiesPath
            : youtubeCookiesPath as String?,
        youtubeProxy: youtubeProxy == _unset
            ? this.youtubeProxy
            : youtubeProxy as String?,
        ytDlpPath:
            ytDlpPath == _unset ? this.ytDlpPath : ytDlpPath as String?,
        browserBridgeEnabled: browserBridgeEnabled ?? this.browserBridgeEnabled,
        browserBridgePort: browserBridgePort ?? this.browserBridgePort,
        browserBridgeToken: browserBridgeToken == _unset
            ? this.browserBridgeToken
            : browserBridgeToken as String?,
        bulkPace: bulkPace ?? this.bulkPace,
        learnedSpacing: learnedSpacing ?? this.learnedSpacing,
        railWidth: railWidth ?? this.railWidth,
        normalizeLoudness: normalizeLoudness ?? this.normalizeLoudness,
        disabledSources: disabledSources ?? this.disabledSources,
      );

  Map<String, Object?> toJson() => {
        'deviceId': deviceId,
        'deviceName': deviceName,
        'volume': volume,
        'volumeRangeDb': volumeRangeDb,
        'repeat': repeat.name,
        'shuffle': shuffle.name,
        if (equalizer != null) 'equalizer': equalizer!.toJson(),
        'tempo': tempo.toJson(),
        'reverb': reverb.toJson(),
        'downloadQuality': downloadQuality.id,
        'maxConcurrentDownloads': maxConcurrentDownloads,
        if (mediaRootOverride != null) 'mediaRootOverride': mediaRootOverride,
        'autoFetchLyrics': autoFetchLyrics,
        'autoFetchArtwork': autoFetchArtwork,
        'verboseLogging': verboseLogging,
        'librarySort': librarySort.name,
        'themeMode': themeMode.name,
        'followSystemAccent': followSystemAccent,
        'autoUpdate': autoUpdate,
        if (syncServerUrl != null) 'syncServerUrl': syncServerUrl,
        if (syncUsername != null) 'syncUsername': syncUsername,
        if (syncToken != null) 'syncToken': syncToken,
        'allowInsecureSync': allowInsecureSync,
        'lanSyncEnabled': lanSyncEnabled,
        if (spotifyClientId != null) 'spotifyClientId': spotifyClientId,
        if (spotifyClientSecret != null)
          'spotifyClientSecret': spotifyClientSecret,
        if (spotifyRefreshToken != null)
          'spotifyRefreshToken': spotifyRefreshToken,
        if (youtubeCookiesPath != null)
          'youtubeCookiesPath': youtubeCookiesPath,
        if (youtubeProxy != null) 'youtubeProxy': youtubeProxy,
        if (ytDlpPath != null) 'ytDlpPath': ytDlpPath,
        'browserBridgeEnabled': browserBridgeEnabled,
        'browserBridgePort': browserBridgePort,
        if (browserBridgeToken != null)
          'browserBridgeToken': browserBridgeToken,
        'bulkPace': bulkPace.name,
        if (learnedSpacing.isNotEmpty) 'learnedSpacing': learnedSpacing,
        'railWidth': railWidth,
        'normalizeLoudness': normalizeLoudness,
        'disabledSources': [...disabledSources]..sort(),
      };

  static AppSettings fromJson(Map<String, Object?> json) => AppSettings(
        deviceId: json['deviceId'] as String? ?? Ids.uuid(),
        deviceName: json['deviceName'] as String? ?? 'XPlay',
        volume: (json['volume'] as num?)?.toDouble().clamp(0.0, 1.0) ?? 0.7,
        volumeRangeDb:
            (json['volumeRangeDb'] as num?)?.toDouble().clamp(20.0, 100.0) ?? 60,
        repeat: RepeatMode.fromName(json['repeat'] as String?),
        shuffle: ShuffleMode.fromName(json['shuffle'] as String?),
        equalizer: json['equalizer'] == null
            ? null
            : EqualizerSettings.fromJson(
                (json['equalizer']! as Map).cast<String, Object?>(),
              ),
        tempo: json['tempo'] == null
            ? TempoSettings.normal
            : TempoSettings.fromJson(
                (json['tempo']! as Map).cast<String, Object?>(),
              ),
        reverb: json['reverb'] == null
            ? ReverbSettings.off
            : ReverbSettings.fromJson(
                (json['reverb']! as Map).cast<String, Object?>(),
              ),
        downloadQuality: AudioQuality.fromId(json['downloadQuality'] as String?),
        maxConcurrentDownloads:
            (json['maxConcurrentDownloads'] as num?)?.toInt().clamp(1, 8) ?? 6,
        mediaRootOverride: json['mediaRootOverride'] as String?,
        autoFetchLyrics: json['autoFetchLyrics'] as bool? ?? true,
        autoFetchArtwork: json['autoFetchArtwork'] as bool? ?? true,
        verboseLogging: json['verboseLogging'] as bool? ?? false,
        librarySort: TrackSort.fromName(json['librarySort'] as String?),
        themeMode: AppThemeMode.fromName(json['themeMode'] as String?),
        followSystemAccent: json['followSystemAccent'] as bool? ?? true,
        autoUpdate: json['autoUpdate'] as bool? ?? true,
        syncServerUrl: json['syncServerUrl'] as String?,
        syncUsername: json['syncUsername'] as String?,
        syncToken: json['syncToken'] as String?,
        allowInsecureSync: json['allowInsecureSync'] as bool? ?? false,
        lanSyncEnabled: json['lanSyncEnabled'] as bool? ?? true,
        spotifyClientId: json['spotifyClientId'] as String?,
        spotifyClientSecret: json['spotifyClientSecret'] as String?,
        spotifyRefreshToken: json['spotifyRefreshToken'] as String?,
        youtubeCookiesPath: json['youtubeCookiesPath'] as String?,
        youtubeProxy: json['youtubeProxy'] as String?,
        ytDlpPath: json['ytDlpPath'] as String?,
        browserBridgeEnabled: json['browserBridgeEnabled'] as bool? ?? true,
        browserBridgePort:
            (json['browserBridgePort'] as num?)?.toInt().clamp(1024, 65535) ??
                47713,
        browserBridgeToken: json['browserBridgeToken'] as String?,
        bulkPace: BulkPace.fromName(json['bulkPace'] as String?),
        learnedSpacing: switch (json['learnedSpacing']) {
          final Map<Object?, Object?> map => {
              for (final entry in map.entries)
                if (entry.key is String && entry.value is num)
                  entry.key! as String: (entry.value! as num).toInt(),
            },
          _ => const {},
        },
        railWidth:
            (json['railWidth'] as num?)?.toDouble().clamp(150.0, 460.0) ?? 216,
        normalizeLoudness: json['normalizeLoudness'] as bool? ?? false,
        disabledSources: switch (json['disabledSources']) {
          final List<Object?> keys => {
              for (final key in keys)
                if (key is String) key,
            },
          _ => defaultDisabledSources,
        },
      );

  /// Defaults for a fresh install.
  static AppSettings initial() => AppSettings(deviceId: Ids.uuid());
}

const Object _unset = Object();

/// Loads and saves [AppSettings] in the database.
class SettingsStore {
  SettingsStore(this._db);

  final AppDatabase _db;

  static const String _tag = 'settings';
  static const String _key = 'app';

  /// Reads settings, falling back to defaults if absent or unreadable.
  ///
  /// A corrupt settings row must never stop the app from starting: the user
  /// would lose access to their whole library over a preference.
  AppSettings load() {
    final rows =
        _db.raw.select('SELECT value FROM settings WHERE key = ?', [_key]);
    if (rows.isEmpty) {
      final fresh = AppSettings.initial();
      save(fresh);
      log.info(_tag, 'created default settings');
      return fresh;
    }

    try {
      final decoded = jsonDecode(rows.first.string('value'));
      return AppSettings.fromJson((decoded as Map).cast<String, Object?>());
    } catch (error, stackTrace) {
      log.error(_tag, 'settings unreadable, resetting to defaults', error,
          stackTrace);
      final fresh = AppSettings.initial();
      save(fresh);
      return fresh;
    }
  }

  void save(AppSettings settings) {
    _db.raw.execute(
      'INSERT INTO settings (key, value) VALUES (?, ?) '
      'ON CONFLICT (key) DO UPDATE SET value = excluded.value',
      [_key, jsonEncode(settings.toJson())],
    );
  }
}
