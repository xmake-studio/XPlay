import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import 'http_json.dart';

/// Reading a plain audio file, and a plain web page, the way every source that
/// serves ordinary files needs to.
///
/// YouTube and SoundCloud each have their own transfer code because each has
/// its own trap — throttled ranges on one, a stalling segment CDN on the other.
/// Bandcamp, Audius and the Internet Archive have none of that: the audio is
/// one file behind one URL. What they share is everything around the bytes,
/// and that is what lives here, so the three of them map a refusal, a stall
/// and a dropped connection to the same failures the queue already knows how
/// to treat.
abstract final class AudioFetch {
  static const String _tag = 'fetch';

  /// How long the headers may take.
  static const Duration _connectTimeout = Duration(seconds: 30);

  /// How long the body may go quiet before the transfer is called stalled.
  ///
  /// A timeout on `send` alone covers the handshake and nothing after it, so a
  /// server that accepts the request and then stops sending would hold a
  /// download slot for as long as the app runs. See the same bound in
  /// `SoundcloudSource._progressive`.
  static const Duration _idleTimeout = Duration(seconds: 20);

  /// Streams the body of a GET of [url].
  ///
  /// The same as [open] followed by its body, for a caller with nothing to do
  /// about a refusal but pass it on.
  static Stream<List<int>> stream(
    http.Client client,
    Uri url, {
    required String service,
    Map<String, String> headers = const {},
  }) async* {
    yield* await open(client, url, service: service, headers: headers);
  }

  /// Sends a GET of [url] and, once it has been accepted, returns its body.
  ///
  /// Split from reading the body on purpose. A refusal arrives here, as an
  /// ordinary thrown failure, before a single byte has been handed on — which
  /// is the one moment a caller can still react by asking somewhere else, or
  /// with a fresh link, without having to take back what it already passed
  /// downstream.
  ///
  /// Throws [RateLimitFailure] on 429, [NetworkFailure.server] on any other
  /// status of 400 or above — whose code carries the status, so a caller that
  /// knows what a 403 means for its provider can act on it — and
  /// [NetworkFailure.timeout] or [NetworkFailure.offline] for a connection
  /// that never answered. Failures in the body arrive as the same kinds.
  static Future<Stream<List<int>>> open(
    http.Client client,
    Uri url, {
    required String service,
    Map<String, String> headers = const {},
  }) async {
    final request = http.Request('GET', url)
      ..headers['User-Agent'] = JsonHttp.userAgent
      ..headers.addAll(headers);

    final http.StreamedResponse response;
    try {
      response = await client.send(request).timeout(_connectTimeout);
    } on TimeoutException catch (error, stackTrace) {
      throw NetworkFailure.timeout(
        what: service,
        cause: error,
        stackTrace: stackTrace,
      );
    } on SocketException catch (error, stackTrace) {
      throw NetworkFailure.offline(cause: error, stackTrace: stackTrace);
    } on http.ClientException catch (error, stackTrace) {
      throw NetworkFailure.timeout(
        what: service,
        cause: error,
        stackTrace: stackTrace,
      );
    }

    if (response.statusCode == 429) {
      await _discard(response);
      final retryAfter = int.tryParse(response.headers['retry-after'] ?? '');
      throw RateLimitFailure(
        service: service,
        retryAfter: retryAfter == null ? null : Duration(seconds: retryAfter),
      );
    }
    if (response.statusCode >= 400) {
      await _discard(response);
      throw NetworkFailure.server(
        service: service,
        statusCode: response.statusCode,
      );
    }

    // A page served where audio was expected — a captive portal, a consent
    // wall, an error rendered with a 200 — would otherwise be saved as the
    // track and only discovered when it refused to play.
    final type = response.headers['content-type'] ?? '';
    if (type.startsWith('text/html')) {
      await _discard(response);
      throw SourceFailure.extractorBroken(
        source: service,
        cause: 'a web page was served instead of audio',
      );
    }

    return response.stream
        .timeout(
          _idleTimeout,
          onTimeout: (sink) => sink.addError(
            NetworkFailure.timeout(what: 'the $service transfer'),
          ),
        )
        .transform(
          StreamTransformer<List<int>, List<int>>.fromHandlers(
            handleError: (error, stackTrace, sink) =>
                sink.addError(switch (error) {
                  XPlayFailure() => error,
                  SocketException() => NetworkFailure.offline(
                    cause: error,
                    stackTrace: stackTrace,
                  ),
                  _ => NetworkFailure.timeout(
                    what: 'the $service transfer',
                    cause: error,
                    stackTrace: stackTrace,
                  ),
                }, stackTrace),
          ),
        );
  }

  static Future<void> _discard(http.StreamedResponse response) async {
    try {
      await response.stream.drain<void>();
    } on Object {
      // Only being emptied so the connection can be reused.
    }
  }

  /// Reads [url] as text, or null when the page is not there.
  ///
  /// For the pages a source scrapes rather than the API it calls. Only a 404
  /// or a 410 is "not there": that is a statement about the page, and a
  /// caller may fairly conclude the track is gone. Anything else — a timeout,
  /// a server error, a refusal — is thrown as the same retryable failure an
  /// API call would raise, because concluding "gone" from a dropped
  /// connection is how a track gets written off, or moved to another source,
  /// over a moment's bad network.
  static Future<String?> text(
    http.Client client,
    Uri url, {
    required String service,
    Map<String, String> headers = const {},
  }) async {
    final http.Response response;
    try {
      response = await client
          .get(url, headers: {'User-Agent': _browserAgent, ...headers})
          .timeout(const Duration(seconds: 20));
    } on TimeoutException catch (error, stackTrace) {
      throw NetworkFailure.timeout(
        what: service,
        cause: error,
        stackTrace: stackTrace,
      );
    } on SocketException catch (error, stackTrace) {
      throw NetworkFailure.offline(cause: error, stackTrace: stackTrace);
    } on http.ClientException catch (error, stackTrace) {
      throw NetworkFailure.timeout(
        what: service,
        cause: error,
        stackTrace: stackTrace,
      );
    }

    if (response.statusCode == 429) {
      throw RateLimitFailure(service: service);
    }
    if (response.statusCode == 404 || response.statusCode == 410) {
      log.debug(_tag, '$url answered ${response.statusCode}');
      return null;
    }
    if (response.statusCode >= 400) {
      throw NetworkFailure.server(
        service: service,
        statusCode: response.statusCode,
      );
    }
    return utf8.decode(response.bodyBytes, allowMalformed: true);
  }

  /// A browser's user agent, for pages rather than APIs.
  ///
  /// Web pages are the one place an honest agent string costs something: some
  /// storefronts serve a stripped page, or a bot check, to anything that does
  /// not look like a browser. The JSON APIs are still sent XPlay's own.
  static const String _browserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/126.0 Safari/537.36';
}

/// Undoes the entity escaping a web page applies to text in an attribute.
///
/// Enough of HTML's escaping for JSON carried in a `data-` attribute, which is
/// where storefronts keep the facts a scraper wants: the five named entities
/// an attribute actually needs, and numeric references in both bases.
String unescapeHtml(String text) {
  if (!text.contains('&')) return text;
  return text.replaceAllMapped(
    RegExp(r'&(#x[0-9a-fA-F]+|#[0-9]+|quot|amp|lt|gt|apos|nbsp);'),
    (match) {
      final entity = match.group(1)!;
      switch (entity) {
        case 'quot':
          return '"';
        case 'amp':
          return '&';
        case 'lt':
          return '<';
        case 'gt':
          return '>';
        case 'apos':
          return "'";
        case 'nbsp':
          return ' ';
      }
      final code = entity.startsWith('#x')
          ? int.tryParse(entity.substring(2), radix: 16)
          : int.tryParse(entity.substring(1));
      if (code == null || code < 0 || code > 0x10FFFF) return match.group(0)!;
      return String.fromCharCode(code);
    },
  );
}
