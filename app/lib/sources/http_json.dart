import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';

/// Thin JSON client shared by the metadata and lyrics providers.
///
/// Exists so every provider reports network problems the same way, with the
/// service's name in the message. Without it each provider grows its own
/// slightly different error handling and the user sees inconsistent wording.
class JsonHttp {
  JsonHttp({
    required this.serviceName,
    http.Client? client,
    this.forbiddenRetries = 0,
    this.retryPause = const Duration(milliseconds: 700),
  }) : _client = client ?? http.Client();

  /// How many more times a GET is sent after a 403, before the 403 is
  /// believed.
  ///
  /// Zero, except for a service whose CDN refuses ordinary requests at
  /// random. Deezer's does: its Akamai edge answers about one request in
  /// eight from one address with an "Access Denied" page that is gone on the
  /// next try, while the API itself reports its own refusals inside a 200.
  final int forbiddenRetries;

  /// Pause before a retry, multiplied by the attempt.
  final Duration retryPause;

  /// Used in error messages, e.g. "LRCLIB is temporarily limiting requests."
  final String serviceName;

  final http.Client _client;

  static const Duration _timeout = Duration(seconds: 15);

  /// Identifies XPlay to the services it queries. Several of them ask for a
  /// real user agent, and sending one is simply good manners.
  static const String userAgent =
      'XPlay/0.1 (https://github.com/xplay-app; personal music library)';

  /// GETs [url] and decodes a JSON object.
  ///
  /// Returns null on 404, because "not found" is a normal outcome for a
  /// metadata lookup rather than an error worth surfacing.
  Future<Map<String, Object?>?> getObject(
    Uri url, {
    Map<String, String> headers = const {},
  }) async {
    final body = await _get(url, headers);
    if (body == null) return null;
    final decoded = _decode(body);
    if (decoded is! Map) return null;
    return decoded.cast<String, Object?>();
  }

  /// GETs [url] and decodes a JSON array.
  Future<List<Object?>> getArray(
    Uri url, {
    Map<String, String> headers = const {},
  }) async {
    final body = await _get(url, headers);
    if (body == null) return const [];
    final decoded = _decode(body);
    if (decoded is! List) return const [];
    return decoded;
  }

  /// A GET, retried through the refusals [forbiddenRetries] allows for.
  Future<String?> _get(Uri url, Map<String, String> headers) async {
    for (var attempt = 1; ; attempt++) {
      try {
        return await _send(() => _client.get(url, headers: _headers(headers)));
      } on NetworkFailure catch (failure) {
        if (failure.code != 'network.server.403' ||
            attempt > forbiddenRetries) {
          rethrow;
        }
        log.debug('http', '$serviceName turned a request away, asking again');
        await Future<void>.delayed(retryPause * attempt);
      }
    }
  }

  /// POSTs a form-encoded body and decodes a JSON object.
  ///
  /// Used for OAuth token endpoints, which do not accept JSON bodies.
  Future<Map<String, Object?>?> postForm(
    Uri url,
    Map<String, String> fields, {
    Map<String, String> headers = const {},
  }) async {
    final body = await _send(
      () => _client.post(url, headers: _headers(headers), body: fields),
    );
    if (body == null) return null;
    final decoded = _decode(body);
    if (decoded is! Map) return null;
    return decoded.cast<String, Object?>();
  }

  /// POSTs a JSON body and decodes a JSON object.
  ///
  /// For the handful of search endpoints that take their query as a document
  /// rather than as parameters — Bandcamp's is one.
  Future<Map<String, Object?>?> postJson(
    Uri url,
    Object? payload, {
    Map<String, String> headers = const {},
  }) async {
    final body = await _send(
      () => _client.post(
        url,
        headers: _headers({'Content-Type': 'application/json', ...headers}),
        body: jsonEncode(payload),
      ),
    );
    if (body == null) return null;
    final decoded = _decode(body);
    if (decoded is! Map) return null;
    return decoded.cast<String, Object?>();
  }

  /// Parses a response body, translating "this is not JSON at all".
  ///
  /// Decoding used to happen outside the guarded send, so a captive portal or
  /// an error page served with a 200 threw a raw [FormatException] straight
  /// through a provider and out to the UI — which is exactly what the failure
  /// hierarchy exists to prevent.
  Object? _decode(String body) {
    try {
      return jsonDecode(body);
    } on FormatException catch (error, stackTrace) {
      log.error('http', '$serviceName returned unreadable JSON', error,
          stackTrace);
      throw SourceFailure.extractorBroken(
        source: serviceName,
        cause: error,
        stackTrace: stackTrace,
      );
    }
  }

  Map<String, String> _headers(Map<String, String> extra) => {
        'User-Agent': userAgent,
        'Accept': 'application/json',
        ...extra,
      };

  Future<String?> _send(Future<http.Response> Function() request) async {
    try {
      final response = await request().timeout(_timeout);

      if (response.statusCode == 404) return null;

      if (response.statusCode == 429) {
        final retryAfter = int.tryParse(response.headers['retry-after'] ?? '');
        throw RateLimitFailure(
          service: serviceName,
          retryAfter:
              retryAfter == null ? null : Duration(seconds: retryAfter),
        );
      }

      if (response.statusCode >= 400) {
        throw NetworkFailure.server(
          service: serviceName,
          statusCode: response.statusCode,
        );
      }

      return utf8.decode(response.bodyBytes);
    } on XPlayFailure {
      rethrow;
    } on SocketException catch (error, stackTrace) {
      throw NetworkFailure.offline(cause: error, stackTrace: stackTrace);
    } on http.ClientException catch (error, stackTrace) {
      throw NetworkFailure.timeout(
        what: serviceName,
        cause: error,
        stackTrace: stackTrace,
      );
    } on FormatException catch (error, stackTrace) {
      // A malformed body means the service changed or an interception page
      // was served; either way retrying will not help the user.
      log.error('http', '$serviceName returned unreadable JSON', error,
          stackTrace);
      throw SourceFailure.extractorBroken(
        source: serviceName,
        cause: error,
        stackTrace: stackTrace,
      );
    } catch (error, stackTrace) {
      if (error.toString().contains('TimeoutException')) {
        throw NetworkFailure.timeout(
          what: serviceName,
          cause: error,
          stackTrace: stackTrace,
        );
      }
      throw UnexpectedFailure(
        context: 'contact $serviceName',
        cause: error,
        stackTrace: stackTrace,
      );
    }
  }

  void close() => _client.close();
}
