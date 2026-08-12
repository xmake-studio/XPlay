import 'dart:convert';
import 'dart:typed_data';

import 'package:shelf/shelf.dart';
import 'package:test/test.dart';
import 'package:xplay_core/xplay_core.dart';
import 'package:xplay_server/src/api.dart';
import 'package:xplay_server/src/passwords.dart';
import 'package:xplay_server/src/store.dart';

Track _track(
  String id, {
  String title = 'Song',
  int playCount = 0,
  DateTime? updatedAt,
  bool deleted = false,
}) =>
    Track(
      id: id,
      title: title,
      artist: 'Artist',
      duration: const Duration(minutes: 3),
      addedAt: DateTime.utc(2026),
      updatedAt: updatedAt ?? DateTime.utc(2026, 6),
      playCount: playCount,
      deleted: deleted,
    );

void main() {
  late Store store;
  late Handler api;

  setUp(() {
    // ':memory:' gives each test a clean database with no files to clean up.
    store = Store.open(':memory:');
    store.createUser('alice', password: 'correct-horse', quotaBytes: 1024 * 1024);
    api = buildApi(store, verbose: false);
  });

  tearDown(() => store.close());

  Future<Response> post(
    String path,
    Map<String, Object?> body, {
    String? token,
  }) =>
      Future.value(
        api(
          Request(
            'POST',
            Uri.parse('http://localhost$path'),
            body: jsonEncode(body),
            headers: {
              'content-type': 'application/json',
              if (token != null) 'authorization': 'Bearer $token',
            },
          ),
        ),
      ).then((value) => value);

  Future<Response> get(String path, {String? token}) async => api(
        Request(
          'GET',
          Uri.parse('http://localhost$path'),
          headers: {if (token != null) 'authorization': 'Bearer $token'},
        ),
      );

  Future<Map<String, Object?>> jsonOf(Response response) async =>
      (jsonDecode(await response.readAsString()) as Map).cast<String, Object?>();

  Future<String> signIn() async {
    final response = await post('/v1/auth/login', {
      'username': 'alice',
      'password': 'correct-horse',
      'deviceId': 'device-1',
      'deviceName': 'Test',
      'protocol': syncProtocolVersion,
    });
    expect(response.statusCode, 200);
    return (await jsonOf(response))['token']! as String;
  }

  group('passwords', () {
    test('a correct password verifies', () {
      final stored = Passwords.hash('hunter2hunter2', iterations: 1000);
      expect(Passwords.verify('hunter2hunter2', stored), isTrue);
    });

    test('a wrong password does not', () {
      final stored = Passwords.hash('hunter2hunter2', iterations: 1000);
      expect(Passwords.verify('hunter3hunter3', stored), isFalse);
    });

    test('each hash uses a fresh salt', () {
      expect(
        Passwords.hash('same', iterations: 1000),
        isNot(Passwords.hash('same', iterations: 1000)),
      );
    });

    test('a malformed record reads as a wrong password, not an error', () {
      expect(Passwords.verify('anything', 'garbage'), isFalse);
      expect(Passwords.verify('anything', r'pbkdf2$notanumber$a$b'), isFalse);
      expect(Passwords.verify('anything', ''), isFalse);
    });

    test('tokens are stored hashed, never in the clear', () {
      final token = Passwords.newToken();
      expect(Passwords.hashToken(token), isNot(token));
      expect(Passwords.hashToken(token), hasLength(64));
    });
  });

  group('authentication', () {
    test('health needs no token and leaks nothing', () async {
      final response = await get('/v1/health');
      expect(response.statusCode, 200);
      final body = await jsonOf(response);
      expect(body['status'], 'ok');
      expect(body.containsKey('users'), isFalse);
    });

    test('valid credentials return a token', () async {
      final token = await signIn();
      expect(token, isNotEmpty);
    });

    test('a wrong password is rejected', () async {
      final response = await post('/v1/auth/login', {
        'username': 'alice',
        'password': 'wrong',
        'deviceId': 'device-1',
      });
      expect(response.statusCode, 401);
    });

    test('an unknown user is rejected identically to a wrong password',
        () async {
      final unknown = await post('/v1/auth/login', {
        'username': 'nobody',
        'password': 'wrong',
        'deviceId': 'device-1',
      });
      final wrongPassword = await post('/v1/auth/login', {
        'username': 'alice',
        'password': 'wrong',
        'deviceId': 'device-1',
      });

      expect(unknown.statusCode, wrongPassword.statusCode);
      expect(
        await unknown.readAsString(),
        await wrongPassword.readAsString(),
        reason: 'responses must not reveal whether an account exists',
      );
    });

    test('a protocol mismatch is reported clearly', () async {
      final response = await post('/v1/auth/login', {
        'username': 'alice',
        'password': 'correct-horse',
        'deviceId': 'device-1',
        'protocol': '999',
      });
      expect(response.statusCode, 409);
      final error = (await jsonOf(response))['error']! as Map;
      expect(error['code'], 'sync.version_mismatch');
    });

    test('repeated failures lock the account out', () async {
      for (var i = 0; i < maxLoginFailures; i++) {
        await post('/v1/auth/login', {
          'username': 'alice',
          'password': 'wrong',
          'deviceId': 'device-1',
        });
      }
      final response = await post('/v1/auth/login', {
        'username': 'alice',
        'password': 'correct-horse',
        'deviceId': 'device-1',
      });
      expect(response.statusCode, 429);
    });

    test('changing the password revokes every session', () async {
      final token = await signIn();
      expect((await get('/v1/me', token: token)).statusCode, 200);

      store.setPassword('alice', 'a-new-password');
      expect((await get('/v1/me', token: token)).statusCode, 401);
    });
  });

  group('authorisation', () {
    test('no endpoint with data is reachable without a token', () async {
      expect((await get('/v1/me')).statusCode, 401);
      expect((await post('/v1/sync', {'deviceId': 'd'})).statusCode, 401);
      expect((await get('/v1/blobs/track-1')).statusCode, 401);
    });

    test('a made-up token is rejected', () async {
      expect(
        (await get('/v1/me', token: 'not-a-real-token')).statusCode,
        401,
      );
    });

    test('one user cannot see another user\'s library', () async {
      store.createUser('bob', password: 'bobs-password');
      final aliceToken = await signIn();

      await post(
        '/v1/sync',
        SyncPush(
          deviceId: 'device-1',
          cursor: null,
          tracks: [_track('alice-track')],
        ).toJson(),
        token: aliceToken,
      );

      final bobLogin = await post('/v1/auth/login', {
        'username': 'bob',
        'password': 'bobs-password',
        'deviceId': 'device-2',
      });
      final bobToken = (await jsonOf(bobLogin))['token']! as String;

      final bobSync = await post(
        '/v1/sync',
        const SyncPush(deviceId: 'device-2', cursor: null).toJson(),
        token: bobToken,
      );
      final pull = SyncPull.fromJson(await jsonOf(bobSync));
      expect(pull.tracks, isEmpty);
    });
  });

  group('sync', () {
    test('a pushed track comes back on the next pull', () async {
      final token = await signIn();

      final pushed = await post(
        '/v1/sync',
        SyncPush(
          deviceId: 'device-1',
          cursor: null,
          tracks: [_track('t1', title: 'First')],
        ).toJson(),
        token: token,
      );
      expect(pushed.statusCode, 200);

      final pull = SyncPull.fromJson(await jsonOf(pushed));
      expect(pull.tracks, hasLength(1));
      expect(pull.tracks.single.title, 'First');
    });

    test('the cursor only returns what changed since', () async {
      final token = await signIn();

      final first = SyncPull.fromJson(
        await jsonOf(
          await post(
            '/v1/sync',
            SyncPush(
              deviceId: 'device-1',
              cursor: null,
              tracks: [_track('t1')],
            ).toJson(),
            token: token,
          ),
        ),
      );

      // Nothing new since that cursor.
      final second = SyncPull.fromJson(
        await jsonOf(
          await post(
            '/v1/sync',
            SyncPush(deviceId: 'device-1', cursor: first.cursor).toJson(),
            token: token,
          ),
        ),
      );
      expect(second.tracks, isEmpty);

      // A second device's change does show up.
      await post(
        '/v1/sync',
        SyncPush(
          deviceId: 'device-2',
          cursor: null,
          tracks: [_track('t2')],
        ).toJson(),
        token: token,
      );

      final third = SyncPull.fromJson(
        await jsonOf(
          await post(
            '/v1/sync',
            SyncPush(deviceId: 'device-1', cursor: first.cursor).toJson(),
            token: token,
          ),
        ),
      );
      expect(third.tracks.map((t) => t.id), ['t2']);
    });

    test('conflicts resolve by last write, and play counts add up', () async {
      final token = await signIn();

      await post(
        '/v1/sync',
        SyncPush(
          deviceId: 'device-1',
          cursor: null,
          tracks: [
            _track('t1', title: 'Old', playCount: 7, updatedAt: DateTime.utc(2026)),
          ],
        ).toJson(),
        token: token,
      );

      final response = await post(
        '/v1/sync',
        SyncPush(
          deviceId: 'device-2',
          cursor: null,
          tracks: [
            _track(
              't1',
              title: 'New',
              playCount: 3,
              updatedAt: DateTime.utc(2026, 12),
            ),
          ],
        ).toJson(),
        token: token,
      );

      final merged = SyncPull.fromJson(await jsonOf(response))
          .tracks
          .firstWhere((t) => t.id == 't1');
      expect(merged.title, 'New', reason: 'newer write should win');
      expect(merged.playCount, 7, reason: 'play counts take the maximum');
    });

    test('a delete propagates as a tombstone', () async {
      final token = await signIn();
      await post(
        '/v1/sync',
        SyncPush(
          deviceId: 'device-1',
          cursor: null,
          tracks: [_track('t1')],
        ).toJson(),
        token: token,
      );

      final response = await post(
        '/v1/sync',
        SyncPush(
          deviceId: 'device-1',
          cursor: null,
          tracks: [
            _track('t1', deleted: true, updatedAt: DateTime.utc(2027)),
          ],
        ).toJson(),
        token: token,
      );

      final track = SyncPull.fromJson(await jsonOf(response))
          .tracks
          .firstWhere((t) => t.id == 't1');
      expect(track.deleted, isTrue);
    });

    test('playlists sync too', () async {
      final token = await signIn();
      final playlist = Playlist(
        id: 'p1',
        name: 'Late night',
        trackIds: const ['t1', 't2'],
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
      );

      final response = await post(
        '/v1/sync',
        SyncPush(
          deviceId: 'device-1',
          cursor: null,
          playlists: [playlist],
        ).toJson(),
        token: token,
      );

      final pull = SyncPull.fromJson(await jsonOf(response));
      expect(pull.playlists.single.name, 'Late night');
      expect(pull.playlists.single.trackIds, ['t1', 't2']);
    });
  });

  group('blob storage', () {
    test('respects the quota', () {
      final user = store.userByName('alice')!;
      expect(
        () => store.putBlob(
          userId: user.id,
          trackId: 't1',
          data: Uint8List(2 * 1024 * 1024),
          contentType: 'audio/mpeg',
          quotaBytes: user.quotaBytes,
        ),
        throwsA(isA<SyncFailure>()),
      );
    });

    test('stores and returns a file within quota', () {
      final user = store.userByName('alice')!;
      store.putBlob(
        userId: user.id,
        trackId: 't1',
        data: Uint8List(1024),
        contentType: 'audio/mpeg',
        quotaBytes: user.quotaBytes,
      );
      final blob = store.getBlob(user.id, 't1');
      expect(blob, isNotNull);
      expect(blob!.data, hasLength(1024));
      expect(store.blobBytesUsed(user.id), 1024);
    });

    test('uploads are refused when no quota is set', () async {
      store.createUser('carol', password: 'carols-password');
      final login = await post('/v1/auth/login', {
        'username': 'carol',
        'password': 'carols-password',
        'deviceId': 'device-3',
      });
      final token = (await jsonOf(login))['token']! as String;

      final response = await api(
        Request(
          'PUT',
          Uri.parse('http://localhost/v1/blobs/t1'),
          body: [1, 2, 3],
          headers: {'authorization': 'Bearer $token'},
        ),
      );
      expect(response.statusCode, 403);
    });
  });
}
