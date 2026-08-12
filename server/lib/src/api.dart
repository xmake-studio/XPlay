import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:xplay_core/xplay_core.dart';

import 'store.dart';

/// Server version, reported to clients so a mismatch is obvious.
const String serverVersion = '0.1.0';

/// How long a session lasts before the device must sign in again.
const Duration tokenLifetime = Duration(days: 90);

/// Refuse a login after this many recent failures.
const int maxLoginFailures = 8;

/// Largest accepted upload. Blobs are meant for the occasional file that
/// exists nowhere else, not for syncing a music collection.
const int maxBlobBytes = 25 * 1024 * 1024;

/// Request context key holding the authenticated user.
const String _userContextKey = 'xplay.user';

/// Builds the HTTP API.
///
/// Every route that touches data sits behind [_requireAuth]. The only
/// endpoints reachable without a token are the health check and login, and
/// neither reveals anything about the library or which accounts exist.
Handler buildApi(Store store, {required bool verbose}) {
  final router = Router()
    ..get('/v1/health', (Request request) => _json({
          'status': 'ok',
          'version': serverVersion,
          'protocol': syncProtocolVersion,
        }),)
    ..post('/v1/auth/login', (Request request) => _login(store, request))
    ..post('/v1/auth/logout', _protected(store, (user, request) async {
      final token = _bearerToken(request);
      if (token != null) store.revokeToken(token);
      return _json({'ok': true});
    }),)
    ..get('/v1/me', _protected(store, (user, request) async {
      final counts = store.countsFor(user.id);
      return _json({
        'username': user.username,
        'quotaBytes': user.quotaBytes,
        'usedBytes': store.blobBytesUsed(user.id),
        'tracks': counts.tracks,
        'playlists': counts.playlists,
      });
    }),)
    ..post('/v1/sync', _protected(store, (user, request) => _sync(store, user, request)))
    ..put('/v1/blobs/<trackId>',
        _protected(store, (user, request) => _putBlob(store, user, request)),)
    ..get('/v1/blobs/<trackId>',
        _protected(store, (user, request) => _getBlob(store, user, request)),)
    ..delete('/v1/blobs/<trackId>', _protected(store, (user, request) async {
      store.deleteBlob(user.id, request.params['trackId']!);
      return _json({'ok': true});
    }),);

  var handler = const Pipeline()
      .addMiddleware(_errorHandler())
      .addMiddleware(_securityHeaders());

  if (verbose) handler = handler.addMiddleware(logRequests());

  return handler.addHandler(router.call);
}

// ------------------------------------------------------------------ routes

Future<Response> _login(Store store, Request request) async {
  final body = await _readJson(request);
  final username = body['username'] as String?;
  final password = body['password'] as String?;
  final deviceId = body['deviceId'] as String?;
  final protocol = body['protocol'] as String?;

  if (username == null ||
      password == null ||
      deviceId == null ||
      username.isEmpty ||
      password.isEmpty) {
    return _error(400, 'auth.bad_request', 'Username and password are required.');
  }

  if (protocol != null && protocol != syncProtocolVersion) {
    final failure = SyncFailure.versionMismatch(
      serverVersion: syncProtocolVersion,
      clientVersion: protocol,
    );
    return _failure(409, failure);
  }

  // Throttle before doing any work, so a locked-out attacker cannot even
  // consume CPU on password hashing.
  if (store.recentLoginFailures(username) >= maxLoginFailures) {
    return _error(
      429,
      'auth.too_many_attempts',
      'Too many failed sign-in attempts.',
      hint: 'Wait fifteen minutes and try again.',
    );
  }

  final user = store.authenticate(username, password);
  if (user == null) {
    store.recordLoginFailure(username);
    // Deliberately identical whether the account exists or not.
    return _failure(401, AuthFailure.badCredentials());
  }

  store.clearLoginFailures(username);

  final token = store.issueToken(
    userId: user.id,
    deviceId: deviceId,
    deviceName: body['deviceName'] as String? ?? 'Unknown device',
    lifetime: tokenLifetime,
  );

  return _json(
    LoginResponse(
      token: token,
      expiresAt: DateTime.now().toUtc().add(tokenLifetime),
      serverVersion: serverVersion,
      protocol: syncProtocolVersion,
      quotaBytes: user.quotaBytes,
      usedBytes: store.blobBytesUsed(user.id),
    ).toJson(),
  );
}

Future<Response> _sync(Store store, User user, Request request) async {
  final body = await _readJson(request);

  final SyncPush push;
  try {
    push = SyncPush.fromJson(body);
  } on Object {
    return _error(
      400,
      'sync.bad_payload',
      'The sync request could not be read.',
      hint: 'This usually means the app and server versions do not match.',
    );
  }

  // Apply the client's changes first so the response already reflects them.
  if (!push.isEmpty) store.applyPush(user.id, push);

  final cursor = int.tryParse(push.cursor ?? '0') ?? 0;
  final pull = store.readSince(user.id, cursor);

  return _json(pull.toJson());
}

Future<Response> _putBlob(Store store, User user, Request request) async {
  if (user.quotaBytes <= 0) {
    return _error(
      403,
      'sync.uploads_disabled',
      'File uploads are not enabled for this account.',
      hint: 'Ask the server owner to set a storage quota.',
    );
  }

  final trackId = request.params['trackId']!;
  final bytes = await _readBody(request, limit: maxBlobBytes);
  if (bytes == null) {
    return _error(
      413,
      'sync.too_large',
      'That file is larger than the ${maxBlobBytes ~/ (1024 * 1024)} MB '
          'upload limit.',
    );
  }

  try {
    store.putBlob(
      userId: user.id,
      trackId: trackId,
      data: bytes,
      contentType:
          request.headers['content-type'] ?? 'application/octet-stream',
      quotaBytes: user.quotaBytes,
    );
  } on XPlayFailure catch (failure) {
    return _failure(507, failure);
  }

  return _json({
    'ok': true,
    'usedBytes': store.blobBytesUsed(user.id),
    'quotaBytes': user.quotaBytes,
  });
}

Future<Response> _getBlob(Store store, User user, Request request) async {
  final blob = store.getBlob(user.id, request.params['trackId']!);
  if (blob == null) {
    return _error(404, 'not_found', 'No file is stored for that track.');
  }
  return Response.ok(
    blob.data,
    headers: {
      'content-type': blob.contentType,
      'content-length': '${blob.data.length}',
    },
  );
}

// -------------------------------------------------------------- middleware

/// Wraps a handler so it only runs for an authenticated user.
///
/// Returning a plain 401 for both "no token" and "unknown token" is
/// deliberate: distinguishing them tells an attacker whether a token they hold
/// was ever valid.
Handler _protected(
  Store store,
  Future<Response> Function(User user, Request request) handler,
) {
  return (Request request) async {
    final token = _bearerToken(request);
    if (token == null) {
      return _failure(401, AuthFailure.sessionExpired());
    }
    final user = store.userForToken(token);
    if (user == null) {
      return _failure(401, AuthFailure.sessionExpired());
    }
    return handler(
      user,
      request.change(context: {_userContextKey: user}),
    );
  };
}

String? _bearerToken(Request request) {
  final header = request.headers['authorization'];
  if (header == null) return null;
  const prefix = 'Bearer ';
  if (!header.startsWith(prefix)) return null;
  final token = header.substring(prefix.length).trim();
  return token.isEmpty ? null : token;
}

/// Turns any uncaught error into a JSON response.
///
/// Crucially it never echoes the exception: a stack trace in a response body
/// is an information leak, and the user cannot act on it anyway.
Middleware _errorHandler() => (Handler inner) {
      return (Request request) async {
        try {
          return await inner(request);
        } on XPlayFailure catch (failure) {
          return _failure(400, failure);
        } catch (error, stackTrace) {
          // ignore: avoid_print
          print('Unhandled error on ${request.requestedUri}: $error\n$stackTrace');
          return _error(
            500,
            'server.error',
            'The server ran into a problem handling that request.',
          );
        }
      };
    };

Middleware _securityHeaders() => (Handler inner) {
      return (Request request) async {
        final response = await inner(request);
        return response.change(headers: {
          'x-content-type-options': 'nosniff',
          'referrer-policy': 'no-referrer',
          // This is a data API; nothing should ever frame or script it.
          'content-security-policy': "default-src 'none'",
          'cache-control': 'no-store',
        },);
      };
    };

// ------------------------------------------------------------------ helpers

Future<Map<String, Object?>> _readJson(Request request) async {
  final body = await request.readAsString();
  if (body.isEmpty) return const {};
  final decoded = jsonDecode(body);
  if (decoded is! Map) return const {};
  return decoded.cast<String, Object?>();
}

/// Reads a binary body, refusing anything over [limit].
Future<Uint8List?> _readBody(Request request, {required int limit}) async {
  final declared = int.tryParse(request.headers['content-length'] ?? '');
  if (declared != null && declared > limit) return null;

  final builder = BytesBuilder(copy: false);
  await for (final chunk in request.read()) {
    builder.add(chunk);
    // Enforce the cap during streaming too: content-length can lie.
    if (builder.length > limit) return null;
  }
  return builder.takeBytes();
}

Response _json(Map<String, Object?> body, {int status = 200}) => Response(
      status,
      body: jsonEncode(body),
      headers: {'content-type': 'application/json; charset=utf-8'},
    );

Response _error(
  int status,
  String code,
  String message, {
  String? hint,
}) =>
    _json(
      {
        'error': {
          'code': code,
          'message': message,
          if (hint != null) 'hint': hint,
        },
      },
      status: status,
    );

/// Renders an [XPlayFailure] in the shape the client already knows how to
/// display, so a server-side problem reads exactly like a local one.
Response _failure(int status, XPlayFailure failure) => _error(
      status,
      failure.code,
      failure.message,
      hint: failure.hint,
    );
