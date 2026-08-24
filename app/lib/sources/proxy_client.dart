import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

/// Builds HTTP clients that reach a provider through a proxy.
///
/// ## Why this exists
///
/// YouTube's anti-bot system makes its decisions about an *address*, not about
/// a request. When it decides a network has not proved itself, every route into
/// the media is closed at once and no amount of client-side cleverness reopens
/// them: the clients that hand out whole-file URLs answer "sign in to confirm
/// you're not a bot" for every video, the one client that still answers hands
/// out URLs that serve their first megabyte and refuse the rest, and the web
/// player is left on a streaming protocol that never exposes a file at all. A
/// valid proof-of-origin token does not change any of it — that was measured,
/// not assumed.
///
/// What does change it is arriving from somewhere else. The same library, the
/// same build and the same requests download normally from another connection,
/// which makes the exit address the one variable that matters. This is the
/// setting that lets the user move it without moving the whole machine behind a
/// VPN: only the traffic for the affected provider is redirected, so playback,
/// sync, artwork and every other source keep using the ordinary connection.
///
/// ## Why `dart:io` rather than a proxy package
///
/// [HttpClient.findProxy] is built into the platform, works identically on
/// Windows and Android, and costs no dependency. The tradeoff is that it speaks
/// HTTP proxies only — there is no SOCKS support in the SDK. That is not much
/// of a limit in practice, because the tools people already run for this
/// (including the desktop VPN clients common where the block applies) publish a
/// local HTTP proxy port alongside their SOCKS one.
class ProxyConfig {
  const ProxyConfig({
    required this.host,
    required this.port,
    this.username,
    this.password,
  });

  final String host;
  final int port;
  final String? username;
  final String? password;

  bool get hasCredentials =>
      username != null && username!.isNotEmpty && password != null;

  /// Parses a user-typed proxy setting, or null if there is nothing usable.
  ///
  /// Deliberately forgiving about shape, because this is typed by hand from
  /// whatever a VPN client's settings screen displayed. All of
  /// `127.0.0.1:8080`, `http://127.0.0.1:8080` and
  /// `http://user:pass@host:8080` mean the same thing here.
  ///
  /// Returns null rather than throwing on nonsense: a malformed proxy must
  /// leave the app exactly where it would have been without one, the same way
  /// a bad cookies file does. [describe] is what tells the user their entry was
  /// not understood.
  static ProxyConfig? parse(String? raw) {
    final text = raw?.trim() ?? '';
    if (text.isEmpty) return null;

    // A scheme is optional, but Uri needs one to find the authority.
    final withScheme =
        text.contains('://') ? text : 'http://$text';

    final Uri uri;
    try {
      uri = Uri.parse(withScheme);
    } on FormatException {
      return null;
    }

    if (uri.host.isEmpty || !uri.hasPort) return null;

    final userInfo = uri.userInfo.split(':');
    return ProxyConfig(
      host: uri.host,
      port: uri.port,
      username: userInfo.isNotEmpty && userInfo.first.isNotEmpty
          ? Uri.decodeComponent(userInfo.first)
          : null,
      password: userInfo.length > 1
          ? Uri.decodeComponent(userInfo.sublist(1).join(':'))
          : null,
    );
  }

  /// How the settings screen names this proxy, with any password left out.
  String describe() =>
      hasCredentials ? '$username@$host:$port' : '$host:$port';

  /// The string [HttpClient.findProxy] wants.
  String get directive => 'PROXY $host:$port';

  @override
  String toString() => 'ProxyConfig(${describe()})';

  @override
  bool operator ==(Object other) =>
      other is ProxyConfig &&
      other.host == host &&
      other.port == port &&
      other.username == username &&
      other.password == password;

  @override
  int get hashCode => Object.hash(host, port, username, password);
}

/// An [http.Client] that reaches everything through [proxy], or an ordinary
/// one when [proxy] is null.
///
/// The null case returns a plain [http.Client] rather than a proxied client
/// with no proxy, so an install that has never configured one is byte for byte
/// on the path it was always on.
http.Client proxiedClient(ProxyConfig? proxy) {
  if (proxy == null) return http.Client();

  final io = HttpClient()..findProxy = (_) => proxy.directive;

  // Sent when the proxy asks. Dart answers the challenge rather than
  // volunteering the header, which is why the realm is empty: it matches
  // whatever realm the proxy names.
  if (proxy.hasCredentials) {
    io.addProxyCredentials(
      proxy.host,
      proxy.port,
      '',
      HttpClientBasicCredentials(proxy.username!, proxy.password!),
    );
  }

  return IOClient(io);
}
