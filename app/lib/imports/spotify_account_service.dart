import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import '../data/settings/settings_controller.dart';
import '../sources/spotify_account.dart';

/// The connected Spotify account, and the tokens that keep it connected.
///
/// Exists so nothing else has to think about tokens: sign in once, and asking
/// for Liked Songs works from then on, including after a restart. The refresh
/// token is kept with the other settings; access tokens last an hour and are
/// held in memory only, because writing one to disk buys nothing.
///
/// Reading a *public* playlist does not come through here at all — that is
/// [SpotifySource] and its Client Credentials flow, which never involves an
/// account. This is only for the parts of a library that are the user's own.
class SpotifyAccountService {
  SpotifyAccountService({
    required SettingsController settings,
    SpotifyAccount? account,
  })  : _settings = settings,
        _account = account ?? SpotifyAccount();

  final SettingsController _settings;
  final SpotifyAccount _account;

  static const String _tag = 'spotify-account';

  SpotifyTokens? _tokens;

  /// The redirect URI the user has to register on their developer dashboard.
  String get redirectUri => SpotifyAccount.redirectUri;

  bool get isConnected => _settings.value.hasSpotifyAccount;

  /// Whether there is enough configuration to attempt a sign-in.
  ///
  /// Only the client id: PKCE does not use the secret, so connecting an
  /// account asks for less than reading a public playlist does.
  bool get canConnect => _settings.value.spotifyClientId?.isNotEmpty ?? false;

  /// Signs in and remembers the account.
  ///
  /// [onUrl] receives the consent URL, which the UI shows so the user can open
  /// it by hand if no browser could be launched for them.
  Future<void> connect({void Function(String url)? onUrl}) async {
    final clientId = _settings.value.spotifyClientId?.trim();
    if (clientId == null || clientId.isEmpty) {
      throw ImportFailure.credentialsMissing(service: 'Spotify');
    }

    final tokens = await _account.connect(clientId: clientId, onUrl: onUrl);
    _tokens = tokens;
    _store(tokens.refreshToken);
    log.info(_tag, 'account connected');
  }

  /// Forgets the account. The consent itself is revoked on Spotify's own
  /// account page, which is the only place that can be done honestly.
  void disconnect() {
    _tokens = null;
    _store(null);
    log.info(_tag, 'account disconnected');
  }

  /// Every liked song, newest first, each with the date it was liked.
  Future<List<SpotifySavedTrack>> likedSongs({
    void Function(int done, int total)? onProgress,
  }) async =>
      _account.savedTracks(
        accessToken: await _accessToken(),
        onProgress: onProgress,
      );

  /// A usable access token, refreshed if the one in hand has expired.
  Future<String> _accessToken() async {
    final current = _tokens;
    if (current != null && current.isFresh) return current.accessToken;

    final clientId = _settings.value.spotifyClientId?.trim();
    final refreshToken = _settings.value.spotifyRefreshToken;
    if (clientId == null || clientId.isEmpty || refreshToken == null) {
      throw ImportFailure.credentialsMissing(service: 'Spotify');
    }

    final refreshed = await _account.refresh(
      clientId: clientId,
      refreshToken: refreshToken,
    );
    _tokens = refreshed;
    // Spotify rotates the refresh token only sometimes; when it does not, the
    // one already stored stays valid and must not be overwritten with null.
    if (refreshed.refreshToken != null) _store(refreshed.refreshToken);
    return refreshed.accessToken;
  }

  void _store(String? refreshToken) {
    _settings
      ..update((current) => current.copyWith(spotifyRefreshToken: refreshToken))
      ..flush();
  }
}
