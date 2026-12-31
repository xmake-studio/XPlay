import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:xplay/data/db/lan_store.dart';
import 'package:xplay/sync/lan_discovery.dart';
import 'package:xplay/sync/lan_pairing.dart';
import 'package:xplay/sync/lan_protocol.dart';
import 'package:xplay/sync/lan_sync.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';

// Discovery normally lives on 50505; tests use a different port so a running
// XPlay instance on the same machine cannot collide with them. If this port
// is somehow taken anyway, instances fall back to an ephemeral socket and the
// tests still pass — they just exercise the degraded path.
const int _testDiscoveryPort = 50555;

LanDiscovery _loopbackDiscovery(TestEnv env, int Function() syncPort) =>
    LanDiscovery(
      settings: env.settings,
      syncPortProvider: syncPort,
      listenAddress: InternetAddress.loopbackIPv4,
      targetAddress: InternetAddress.loopbackIPv4,
      discoveryPort: _testDiscoveryPort,
    );

/// Makes two instances paired without going through the code exchange.
void _pairStores(TestEnv a, TestEnv b) {
  final secret = LanPairing.randomHex(32);
  for (final (env, other) in [(a, b), (b, a)]) {
    LanStore(env.database).savePairing(LanPairedDevice(
      deviceId: other.settings.value.deviceId,
      deviceName: other.settings.value.deviceName,
      secret: secret,
    ));
  }
}

/// Two XPlay instances wired together over loopback UDP.
///
/// The first one to start takes the discovery port; the second cannot bind it
/// (same machine, same port) and falls back to an ephemeral socket — exactly
/// the situation two windows of the app on one desktop find themselves in.
/// They still find each other, because the instance holding the port answers
/// probes with a unicast announcement.
class _Pair {
  _Pair(this.envA, this.envB, this.serviceA, this.serviceB);

  final TestEnv envA;
  final TestEnv envB;
  final LanSyncService serviceA;
  final LanSyncService serviceB;

  late final LanStore storeA = LanStore(envA.database);
  late final LanStore storeB = LanStore(envB.database);

  /// [withStorage] gives each instance a [MediaStore], so audio files can move
  /// between them. Left off by default: the metadata-only tests below then take
  /// exactly the old code path (no storage, no file endpoint activity).
  static Future<_Pair> create({
    bool withStorage = false,
    bool paired = true,
  }) async {
    final envA = await newTestEnv();
    final envB = await newTestEnv();
    envA.settings
        .update((s) => s.copyWith(deviceId: 'device-a', deviceName: 'Device A'));
    envB.settings
        .update((s) => s.copyWith(deviceId: 'device-b', deviceName: 'Device B'));
    if (paired) _pairStores(envA, envB);

    LanSyncService? a;
    LanSyncService? b;
    a = LanSyncService(
      database: envA.database,
      tracks: envA.tracks,
      playlists: envA.playlists,
      settings: envA.settings,
      storage: withStorage ? envA.storage : null,
      discovery: _loopbackDiscovery(envA, () => a?.port ?? 0),
    );
    b = LanSyncService(
      database: envB.database,
      tracks: envB.tracks,
      playlists: envB.playlists,
      settings: envB.settings,
      storage: withStorage ? envB.storage : null,
      discovery: _loopbackDiscovery(envB, () => b?.port ?? 0),
    );
    addTearDown(a.dispose);
    addTearDown(b.dispose);
    return _Pair(envA, envB, a, b);
  }

  /// Starts both instances (A first, so A deterministically holds the port)
  /// and waits until each has seen the other.
  Future<void> start() async {
    serviceA.start();
    await envA
        .waitFor(() => serviceA.isRunning, describe: 'A to come up');
    serviceB.start();
    await envB
        .waitFor(() => serviceB.isRunning, describe: 'B to come up');
    await envA.waitFor(
      () => serviceA.status.peers.any((p) => p.online && p.deviceId == 'device-b'),
      describe: 'A to find B',
    );
    await envB.waitFor(
      () => serviceB.status.peers.any((p) => p.online && p.deviceId == 'device-a'),
      describe: 'B to find A',
    );
  }
}

void main() {
  group('lan protocol', () {
    test('an announcement survives a JSON round trip', () {
      const announce = LanAnnounce(
        type: 'announce',
        deviceId: 'abc',
        deviceName: 'Desk',
        port: 41234,
      );
      final bytes = utf8.encode(jsonEncode(announce.toJson()));
      final parsed = LanAnnounce.tryParse(bytes);
      expect(parsed, isNotNull);
      expect(parsed!.type, 'announce');
      expect(parsed.deviceId, 'abc');
      expect(parsed.deviceName, 'Desk');
      expect(parsed.port, 41234);
    });

    test('foreign datagrams are not parsed as peers', () {
      expect(
        LanAnnounce.tryParse(utf8.encode(jsonEncode({'app': 'other'}))),
        isNull,
      );
      expect(
        LanAnnounce.tryParse(utf8.encode(jsonEncode({
          'app': 'xplay',
          'v': '1',
          'type': 'announce',
          'deviceId': 'x',
        }))),
        isNull,
      );
      expect(LanAnnounce.tryParse(utf8.encode('not json at all')), isNull);
      expect(LanAnnounce.tryParse(<int>[]), isNull);
      // Oversized datagrams are refused before parsing.
      expect(
        LanAnnounce.tryParse(List<int>.filled(lanMaxDatagramBytes + 1, 32)),
        isNull,
      );
    });

    test('only private network addresses are trusted', () {
      expect(isTrustedLANAddress('127.0.0.1'), isTrue);
      expect(isTrustedLANAddress('10.1.2.3'), isTrue);
      expect(isTrustedLANAddress('192.168.0.12'), isTrue);
      expect(isTrustedLANAddress('172.16.0.1'), isTrue);
      expect(isTrustedLANAddress('172.31.255.9'), isTrue);
      expect(isTrustedLANAddress('::1'), isTrue);
      expect(isTrustedLANAddress('fd00::abcd'), isTrue);

      expect(isTrustedLANAddress('8.8.8.8'), isFalse);
      expect(isTrustedLANAddress('172.15.0.1'), isFalse);
      expect(isTrustedLANAddress('172.32.0.1'), isFalse);
      expect(isTrustedLANAddress('169.254.10.1'), isFalse);
      expect(isTrustedLANAddress('fe80::1'), isFalse);
      expect(isTrustedLANAddress('2001:db8::1'), isFalse);
      expect(isTrustedLANAddress(''), isFalse);
      expect(isTrustedLANAddress('nonsense'), isFalse);
    });

    test('IPv6 hosts get bracketed for URLs', () {
      expect(lanHostForUrl('192.168.1.4'), '192.168.1.4');
      expect(lanHostForUrl('::1'), '[::1]');
      expect(lanHostForUrl('[::1]'), '[::1]');
    });

    test('directed broadcasts cover 192.168/16 interfaces only', () {
      expect(lanDirectedBroadcasts(['192.168.1.46']), ['192.168.1.255']);
      // Same /24 from two addresses: announced once.
      expect(
        lanDirectedBroadcasts(['192.168.1.46', '192.168.1.99']),
        ['192.168.1.255'],
      );
      // VPN adapters, virtual switches, public addresses and malformed input
      // are all left out — announcements must not leak into tunnels.
      expect(
        lanDirectedBroadcasts([
          '10.77.40.11',
          '172.23.160.1',
          '26.90.217.244',
          '8.8.8.8',
          'garbage',
          '',
        ]),
        isEmpty,
      );
      // One entry per /24, in input order.
      expect(
        lanDirectedBroadcasts(['192.168.5.7', '192.168.9.2', '192.168.5.200']),
        ['192.168.5.255', '192.168.9.255'],
      );
    });
  });

  group('lan discovery', () {
    test('instances find each other over loopback', () async {
      final envA = await newTestEnv();
      final envB = await newTestEnv();
      envA.settings
          .update((s) => s.copyWith(deviceId: 'device-a', deviceName: 'Alpha'));
      envB.settings
          .update((s) => s.copyWith(deviceId: 'device-b', deviceName: 'Beta'));

      final discoveryA = _loopbackDiscovery(envA, () => 41001);
      final discoveryB = _loopbackDiscovery(envB, () => 41002);
      addTearDown(discoveryA.dispose);
      addTearDown(discoveryB.dispose);

      expect(await discoveryA.start(), isTrue);
      expect(discoveryA.degraded, isFalse); // Holds the fixed port.
      expect(await discoveryB.start(), isTrue);
      expect(discoveryB.isRunning, isTrue);
      // Whether B holds the port or fell back to an ephemeral socket depends
      // on the platform (Windows lets a second socket bind the same port),
      // so the assertion is functional: both instances find each other, and
      // B learns about A through the probe handshake either way.
      await envA.waitFor(
        () => discoveryA.peers.any((p) => p.deviceId == 'device-b'),
        describe: 'Alpha to find Beta',
      );
      await envB.waitFor(
        () => discoveryB.peers.any((p) => p.deviceId == 'device-a'),
        describe: 'Beta to find Alpha',
      );

      final peer = discoveryB.peers.single;
      expect(peer.deviceName, 'Alpha');
      expect(peer.port, 41001);
      expect(peer.host, '127.0.0.1');
    });

    test('announcing before start is a no-op', () async {
      final env = await newTestEnv();
      final discovery = _loopbackDiscovery(env, () => 41001);
      addTearDown(discovery.dispose);

      discovery.announceNow(); // No socket yet; must not throw or bind.
      expect(discovery.isRunning, isFalse);
      expect(discovery.boundPort, isNull);
    });

    test('a goodbye drops the peer at once', () async {
      final envA = await newTestEnv();
      final envB = await newTestEnv();
      envA.settings
          .update((s) => s.copyWith(deviceId: 'device-a', deviceName: 'Alpha'));
      envB.settings
          .update((s) => s.copyWith(deviceId: 'device-b', deviceName: 'Beta'));

      final discoveryA = _loopbackDiscovery(envA, () => 41001);
      final discoveryB = _loopbackDiscovery(envB, () => 41002);
      addTearDown(discoveryA.dispose);
      addTearDown(discoveryB.dispose);

      expect(await discoveryA.start(), isTrue);
      expect(await discoveryB.start(), isTrue);
      await envA.waitFor(
        () => discoveryA.peers.any((p) => p.deviceId == 'device-b'),
        describe: 'Alpha to find Beta',
      );

      await discoveryB.stop(); // Sends a bye before closing.
      await envA.waitFor(
        () => discoveryA.peers.isEmpty,
        describe: 'Alpha to forget Beta',
      );
    });
  });

  group('lan pairing', () {
    test('unpaired devices see each other and exchange nothing', () async {
      final pair = await _Pair.create(paired: false, withStorage: true);
      final track = pair.envA.addTrack(id: 'private', downloaded: true);
      await pair.start();
      expect(await pair.serviceA.syncAllPeers(), isEmpty);
      expect(await pair.serviceB.syncAllPeers(), isEmpty);
      expect(await pair.serviceB.fetchAudioFromPeers(
          pair.envB.addTrack(id: track.id)), isFalse);
      expect(pair.envB.tracks.all().single.isDownloaded, isFalse);
      expect(pair.serviceA.status.peers.single.paired, isFalse);
      expect(pair.serviceA.status.peers.single.online, isTrue);
    });

    test('the right code pairs both, which then sync by themselves', () async {
      final pair = await _Pair.create(paired: false);
      pair.envA.addTrack(id: 'on-a');
      pair.envB.addTrack(id: 'on-b', artist: 'Other', title: 'Another');
      await pair.start();

      final attempt = await pair.serviceA.beginPairing('device-b');
      final offer = pair.serviceB.pairingOffer!;
      expect(offer.deviceName, 'Device A');
      expect(offer.code, matches(RegExp(r'^\d{6}$')));
      await pair.serviceA.finishPairing(attempt, offer.code);

      expect(pair.serviceB.pairingOffer, isNull);
      expect(pair.storeA.pairedDevices().single.secret,
          pair.storeB.pairedDevices().single.secret);
      // Nobody presses anything: both libraries fill, both ways.
      await pair.envA.waitFor(() => pair.envA.tracks.byId('on-b') != null,
          describe: 'B\'s track to reach A');
      await pair.envB.waitFor(() => pair.envB.tracks.byId('on-a') != null,
          describe: 'A\'s track to reach B');
      await pair.envB.waitFor(
        () => pair.serviceB.status.peers.single.lastSyncedAt != null,
        describe: 'B to run its own exchange',
      );
      expect(pair.serviceB.status.peers.single.lastError, isEmpty);
    });

    test('wrong codes pair nothing and burn the code after three', () async {
      final pair = await _Pair.create(paired: false);
      await pair.start();
      final attempt = await pair.serviceA.beginPairing('device-b');
      final code = pair.serviceB.pairingOffer!.code;
      final wrong = code == '000000' ? '000001' : '000000';
      for (var i = 0; i < LanPairing.maxAttempts; i++) {
        await expectLater(
          pair.serviceA.finishPairing(attempt, wrong),
          throwsA(isA<LanPairingException>().having((e) => e.canRetry,
              'canRetry', i < LanPairing.maxAttempts - 1)),
        );
      }
      expect(pair.serviceB.pairingOffer, isNull);
      // Neither the right code nor a new attempt works straight afterwards.
      await expectLater(pair.serviceA.finishPairing(attempt, code),
          throwsA(isA<LanPairingException>()));
      await expectLater(pair.serviceA.beginPairing('device-b'),
          throwsA(isA<LanPairingException>()));
      expect(pair.storeA.pairedDevices(), isEmpty);
      expect(pair.storeB.pairedDevices(), isEmpty);
    });

    test('either side can call the pairing off', () async {
      final pair = await _Pair.create(paired: false);
      await pair.start();
      final first = await pair.serviceA.beginPairing('device-b');
      await pair.serviceA.cancelPairing(first);
      expect(pair.serviceB.pairingOffer, isNull);

      final second = await pair.serviceA.beginPairing('device-b');
      final code = pair.serviceB.pairingOffer!.code;
      pair.serviceB.declinePairing();
      await expectLater(pair.serviceA.finishPairing(second, code),
          throwsA(isA<LanPairingException>()));
    });

    test('unpairing one side unpairs the other', () async {
      final pair = await _Pair.create();
      await pair.start();
      await pair.serviceA.syncAllPeers();
      await pair.serviceA.unpair('device-b');
      expect(pair.storeA.pairedDevices(), isEmpty);
      expect(pair.storeB.pairedDevices(), isEmpty);
      pair.envA.addTrack(id: 'afterwards');
      expect(await pair.serviceA.syncAllPeers(), isEmpty);
      expect(pair.envB.tracks.byId('afterwards'), isNull);
    });

    test('a device holding another secret is not given anything', () async {
      final pair = await _Pair.create();
      pair.storeB.savePairing(LanPairedDevice(
        deviceId: 'device-a',
        deviceName: 'Device A',
        secret: LanPairing.randomHex(32),
      ));
      // The replaced secret is read when a service is created.
      LanSyncService? b;
      b = LanSyncService(
        database: pair.envB.database,
        tracks: pair.envB.tracks,
        playlists: pair.envB.playlists,
        settings: pair.envB.settings,
        discovery: _loopbackDiscovery(pair.envB, () => b?.port ?? 0),
      );
      addTearDown(b.dispose);
      pair.envA.addTrack(id: 'secret-song');
      pair.serviceA.start();
      await pair.envA.waitFor(() => pair.serviceA.isRunning, describe: 'A');
      b.start();
      await pair.envA.waitFor(
          () => pair.serviceA.status.peers.any((p) => p.online),
          describe: 'A to find B');
      final result = (await pair.serviceA.syncAllPeers()).single;
      expect(result.ok, isFalse);
      expect(pair.envB.tracks.byId('secret-song'), isNull);
    });

    test('unsigned, tampered and replayed requests are refused', () async {
      final pair = await _Pair.create();
      await pair.start();
      final secret = pair.storeA.pairedDevices().single.secret;
      final base = 'http://127.0.0.1:${pair.serviceB.port}';
      Future<http.Response> post(String path, {
        String body = '', Map<String, String> headers = const {},
      }) => http.post(Uri.parse('$base$path'), body: body, headers: {
            lanProtocolHeader: lanProtocolVersion, ...headers,
          });

      expect((await post(lanSyncPath, body: '{}')).statusCode, 401);
      expect((await post(lanFilePath, body: '{"trackId":"x"}')).statusCode, 401);

      final hello = await post(lanHelloPath, headers: {
        lanDeviceHeader: 'device-a', lanNonceHeader: LanPairing.randomHex(),
      });
      final session = (jsonDecode(hello.body) as Map)['session'] as String;
      final nonce = LanPairing.randomHex();
      const body = '{"deviceId":"device-a","cursor":"0"}';
      final headers = {
        lanDeviceHeader: 'device-a',
        lanNonceHeader: nonce,
        lanSignatureHeader: LanPairing.sign(secret, [
          'request', session, lanSyncPath, 'device-a', nonce,
          LanPairing.digest(utf8.encode(body)),
        ]),
      };
      expect((await post(lanSyncPath, body: '$body ', headers: headers))
          .statusCode, 401);
      expect((await post(lanSyncPath, body: body, headers: headers))
          .statusCode, 200);
      expect((await post(lanSyncPath, body: body, headers: headers))
          .statusCode, 401);
    });

    test('a file altered on the way is noticed', () async {
      final secret = LanPairing.randomHex(32);
      final sealed = [
        await for (final chunk in LanSeal.seal(
          Stream.fromIterable([[1, 2], [3]]), secret, ['file', 'n']))
          ...chunk,
      ];
      Future<List<int>> open(List<int> bytes, [String nonce = 'n']) async => [
            await for (final chunk in LanSeal.open(
              Stream.fromIterable([bytes.sublist(0, 2), bytes.sublist(2)]),
              3, secret, ['file', nonce]))
              ...chunk,
          ];
      expect(await open(sealed), [1, 2, 3]);
      await expectLater(open([9, ...sealed.skip(1)]), throwsFormatException);
      await expectLater(open(sealed, 'other'), throwsFormatException);
      await expectLater(open(sealed.sublist(0, 20)), throwsFormatException);
    });
  });

  group('lan exchange', () {
    test('a track added on one device lands on the other', () async {
      final pair = await _Pair.create();
      await pair.start();

      pair.envA.addTrack(id: 'from-a', title: 'Owned by A', artist: 'A');

      final results = await pair.serviceA.syncAllPeers();
      expect(results, hasLength(1));
      expect(results.single.ok, isTrue, reason: '${results.single.error}');
      // appliedTracks stays 0 here on purpose: 'from-a' is A's own row, the
      // peer journals it and hands it back, and applying identical bytes is
      // a no-op. The proof of transfer is the row existing on B.

      final remote = pair.envB.tracks.byId('from-a');
      expect(remote, isNotNull);
      expect(remote!.title, 'Owned by A');
      expect(remote.artist, 'A');
      expect(remote.deleted, isFalse);
    });

    test('a delete propagates as a tombstone', () async {
      final pair = await _Pair.create();
      await pair.start();

      pair.envA.addTrack(id: 'doomed', title: 'Temporary');
      await pair.serviceA.syncAllPeers();
      expect(pair.envB.tracks.byId('doomed')!.deleted, isFalse);

      pair.envA.tracks.softDelete('doomed');
      final results = await pair.serviceA.syncAllPeers();
      expect(results.single.ok, isTrue, reason: '${results.single.error}');

      final remote = pair.envB.tracks.byId('doomed');
      expect(remote, isNotNull);
      expect(remote!.deleted, isTrue);
    });

    test('a newer play cannot undo a star or an explicit unstar', () async {
      final pair = await _Pair.create();
      await pair.start();
      const id = 'star-test';
      pair.envA.addTrack(id: id);
      pair.envA.tracks.setFavorite(id, favorite: true);
      pair.envB.addTrack(id: id);
      pair.envB.tracks.recordPlay(id);
      await pair.serviceB.syncAllPeers();
      final liked = pair.envB.tracks.byId(id)!;
      expect(liked.favorite, isTrue);
      expect(liked.favoriteChangedAt, isNotNull);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      pair.envA.tracks.setFavorite(id, favorite: false);
      pair.envB.tracks.recordPlay(id);
      await pair.serviceB.syncAllPeers();
      expect(pair.envA.tracks.byId(id)!.favorite, isFalse);
      expect(pair.envB.tracks.byId(id)!.favorite, isFalse);
      expect(SyncMerge.track(liked.copyWith(favoriteChangedAt: null),
          pair.envA.tracks.byId(id)!).favorite, isFalse);
    });

    test('server-clean tracks still reach a new LAN peer', () async {
      final pair = await _Pair.create();
      await pair.start();
      final track = pair.envA.addTrack(id: 'clean-star', favorite: true);
      pair.envA.tracks.upsert(track, dirty: false);
      await pair.serviceB.syncAllPeers();
      expect(pair.envB.tracks.byId(track.id)!.favorite, isTrue);
    });

    test('play counts merge to the maximum', () async {
      final pair = await _Pair.create();
      await pair.start();

      // Both devices have the same track, played differently and edited at
      // different times — the classic two-window desktop case.
      pair.envA.addTrack(
        id: 'shared',
        title: 'Shared',
        playCount: 3,
        addedAt: DateTime.now().toUtc().subtract(const Duration(minutes: 5)),
      );
      pair.envB.addTrack(
        id: 'shared',
        title: 'Shared',
        playCount: 5,
        addedAt: DateTime.now().toUtc(),
      );

      final results = await pair.serviceA.syncAllPeers();
      expect(results.single.ok, isTrue, reason: '${results.single.error}');

      // B's larger count survives; A's older row does not clobber it.
      expect(pair.envB.tracks.byId('shared')!.playCount, 5);
      // And A learns the merged state back through B's journal.
      expect(pair.envA.tracks.byId('shared')!.playCount, 5);
    });

    test('a third device converges through the journal', () async {
      final envA = await newTestEnv();
      final envB = await newTestEnv();
      final envC = await newTestEnv();
      envA.settings
          .update((s) => s.copyWith(deviceId: 'device-a', deviceName: 'A'));
      envB.settings
          .update((s) => s.copyWith(deviceId: 'device-b', deviceName: 'B'));
      envC.settings
          .update((s) => s.copyWith(deviceId: 'device-c', deviceName: 'C'));
      _pairStores(envA, envB);
      _pairStores(envA, envC);

      LanSyncService? a;
      LanSyncService? b;
      LanSyncService? c;
      a = LanSyncService(
        database: envA.database,
        tracks: envA.tracks,
        playlists: envA.playlists,
        settings: envA.settings,
        discovery: _loopbackDiscovery(envA, () => a?.port ?? 0),
      );
      b = LanSyncService(
        database: envB.database,
        tracks: envB.tracks,
        playlists: envB.playlists,
        settings: envB.settings,
        discovery: _loopbackDiscovery(envB, () => b?.port ?? 0),
      );
      c = LanSyncService(
        database: envC.database,
        tracks: envC.tracks,
        playlists: envC.playlists,
        settings: envC.settings,
        discovery: _loopbackDiscovery(envC, () => c?.port ?? 0),
      );
      addTearDown(a.dispose);
      addTearDown(b.dispose);
      addTearDown(c.dispose);

      // A comes up first and takes the discovery port; B and C announce to it.
      a.start();
      await envA.waitFor(() => a!.isRunning, describe: 'A to come up');
      b.start();
      await envB.waitFor(() => b!.isRunning, describe: 'B to come up');
      c.start();
      await envC.waitFor(() => c!.isRunning, describe: 'C to come up');

      await envA.waitFor(
        () => a!.status.peers.any((p) => p.online && p.deviceId == 'device-b'),
        describe: 'A to find B',
      );
      await envC.waitFor(
        () => c!.status.peers.any((p) => p.online && p.deviceId == 'device-a'),
        describe: 'C to find A',
      );

      // B owns the change; A hears about it through B's journal. A knows both
      // B and C by now, so pick the result for B specifically.
      envB.addTrack(id: 'from-b', title: 'Owned by B');
      final toA = await a.syncAllPeers();
      final toB = toA.firstWhere((r) => r.deviceId == 'device-b');
      expect(toB.ok, isTrue, reason: '${toB.error}');
      expect(envA.tracks.byId('from-b'), isNotNull);

      // C arrives afterwards. A's journal now holds the row B sent, even
      // though it was never A's own change — that is the journal path. C can
      // only receive 'from-b' through A, so its arrival here proves the path
      // (the count itself is left alone: C's own auto-sync on discovery may
      // have picked the row up first, which is the same convergence).
      final toC = await c.syncAllPeers();
      final fromA = toC.firstWhere((r) => r.deviceId == 'device-a');
      expect(fromA.ok, isTrue, reason: '${fromA.error}');
      final viaJournal = envC.tracks.byId('from-b');
      expect(viaJournal, isNotNull);
      expect(viaJournal!.title, 'Owned by B');
    });

    test('a repeat exchange changes nothing', () async {
      final pair = await _Pair.create();
      await pair.start();

      pair.envA.addTrack(id: 'once', title: 'Only once');
      final first = await pair.serviceA.syncAllPeers();
      expect(first.single.ok, isTrue, reason: '${first.single.error}');
      expect(pair.envB.tracks.byId('once'), isNotNull);

      final seqA = pair.storeA.latestSeq();
      final seqB = pair.storeB.latestSeq();
      expect(seqA, greaterThan(0));
      expect(seqB, greaterThan(0));

      // A second run with nothing new must not bump either journal or
      // re-apply anything: the cursors and watermarks make it a no-op.
      final second = await pair.serviceA.syncAllPeers();
      expect(second.single.ok, isTrue, reason: '${second.single.error}');
      expect(second.single.appliedTracks, 0);
      expect(pair.storeA.latestSeq(), seqA);
      expect(pair.storeB.latestSeq(), seqB);
    });

    test('the watermark only pushes rows newer than the last exchange', () async {
      final pair = await _Pair.create();
      await pair.start();

      expect(pair.storeA.peerState('device-b'), isNull);

      pair.envA.addTrack(
        id: 'w1',
        title: 'First',
        addedAt: DateTime.now().toUtc().subtract(const Duration(hours: 1)),
      );
      final first = await pair.serviceA.syncAllPeers();
      expect(first.single.ok, isTrue, reason: '${first.single.error}');

      final state = pair.storeA.peerState('device-b');
      expect(state, isNotNull);
      expect(state!.syncedSeq, greaterThan(0));
      expect(state.pushedBefore, isNotNull);

      pair.envA.addTrack(
        id: 'w2',
        title: 'Second',
        addedAt: DateTime.now().toUtc(),
      );
      final results = await pair.serviceA.syncAllPeers();
      expect(results.single.ok, isTrue, reason: '${results.single.error}');
      // w2 arrived through the exchange; the watermark and cursor kept the
      // second run from replaying w1.

      expect(pair.envB.tracks.byId('w1'), isNotNull);
      expect(pair.envB.tracks.byId('w2'), isNotNull);
      expect(pair.storeA.peerState('device-b')!.pushedBefore, isNotNull);
    });

    test('liked order converges without a metadata change or new stars', () async {
      final pair = await _Pair.create();
      for (final env in [pair.envA, pair.envB]) {
        for (final id in ['old', 'new', 'middle']) {
          env.addTrack(id: id, title: id, favorite: true);
        }
        env.playlists.reconcileLiked();
      }
      pair.envA.playlists.setLikedOrder(['middle', 'new', 'old']);
      await pair.start();
      await pair.serviceB.syncAllPeers();
      for (final env in [pair.envA, pair.envB]) {
        expect(env.playlists.byId(Playlist.likedId)!.trackIds,
            ['middle', 'new', 'old']);
      }
      pair.envB.playlists.setLikedOrder(['new', 'middle', 'old']);
      await pair.serviceB.syncAllPeers();
      expect(pair.envA.playlists.byId(Playlist.likedId)!.trackIds,
          ['new', 'middle', 'old']);
    });

    test('undated stars stay below the baseline, new batch stays above', () async {
      final pair = await _Pair.create();
      pair.envA.addTrack(id: 'pc', title: 'PC', favorite: true);
      pair.envA.playlists.reconcileLiked();
      pair.envA.playlists.setLikedOrder(['pc']);
      pair.envB.addTrack(id: 'legacy', title: 'Laptop', favorite: true);
      await pair.start();
      await pair.serviceA.syncAllPeers();
      for (final id in ['z', 'a']) {
        pair.envB.addTrack(id: id, title: id);
      }
      pair.envB.library.setFavorites(['z', 'a'], favorite: true);
      await pair.serviceB.syncAllPeers();
      await pair.serviceA.syncAllPeers();
      for (final env in [pair.envA, pair.envB]) {
        expect(env.playlists.byId(Playlist.likedId)!.trackIds,
            ['z', 'a', 'pc', 'legacy']);
      }
    });

    test('playlists travel, liked songs does not', () async {
      final pair = await _Pair.create();
      await pair.start();

      pair.envA.addTrack(id: 'fav', title: 'Favourite', favorite: true);
      pair.envA.playlists.upsert(
        Playlist(
          id: 'mix',
          name: 'Road mix',
          trackIds: const ['fav'],
          createdAt: DateTime.now().toUtc(),
          updatedAt: DateTime.now().toUtc(),
        ),
      );

      final results = await pair.serviceA.syncAllPeers();
      expect(results.single.ok, isTrue, reason: '${results.single.error}');
      // 'mix' is A's own playlist and comes back as a no-op, so the count is
      // not asserted; arrival on B below is the proof.

      final remote = pair.envB.playlists.byId('mix');
      expect(remote, isNotNull);
      expect(remote!.name, 'Road mix');
      expect(remote.trackIds, contains('fav'));

      // Liked Songs is never exchanged as a playlist; B rebuilds its liked
      // membership from the arrived starred track instead.
      expect(
        pair.envB.library.playlistTracks(Playlist.likedId).map((t) => t.id),
        contains('fav'),
      );
    });
  });

  group('lan journal', () {
    test('a row is only journalled when it actually changes', () async {
      final env = await newTestEnv();
      final store = LanStore(env.database);

      final track = env.addTrack(id: 'j1', title: 'First');
      expect(store.journalTrack(track), isTrue);
      expect(store.journalTrack(track), isFalse); // Same bytes: no bump.

      expect(store.journalTrack(track.copyWith(title: 'Second')), isTrue);
      // The journal keeps one row per track — the latest version — but the
      // sequence advanced, so peers with older cursors see the change again.
      expect(store.latestSeq(), 2);

      final page = store.page(0);
      expect(page.hasMore, isFalse);
      expect(page.tracks, hasLength(1));
      expect(page.tracks.single.title, 'Second');
      expect(page.cursor, 2);
    });

    test('pages walk in sequence order', () async {
      final env = await newTestEnv();
      final store = LanStore(env.database);
      for (var i = 0; i < LanStore.pageSize + 10; i++) {
        store.journalTrack(env.addTrack(id: 'bulk-$i', title: 'T$i'));
      }
      expect(store.latestSeq(), LanStore.pageSize + 10);

      final first = store.page(0);
      expect(first.tracks, hasLength(LanStore.pageSize));
      expect(first.hasMore, isTrue);

      final second = store.page(first.cursor);
      expect(second.tracks, hasLength(10));
      expect(second.hasMore, isFalse);
      expect(second.tracks.first.id, 'bulk-${LanStore.pageSize}');
    });

    test('dirtySince filters by updated_at', () async {
      final env = await newTestEnv();
      env.addTrack(id: 'old', addedAt: DateTime.utc(2026, 1, 1));
      env.addTrack(id: 'mid', addedAt: DateTime.utc(2026, 6, 1));
      env.addTrack(id: 'fresh', addedAt: DateTime.utc(2026, 12, 1));

      final rows = env.tracks.dirtySince(DateTime.utc(2026, 3, 1));
      expect(rows.map((t) => t.id).toSet(), {'mid', 'fresh'});
    });
  });

  group('lan audio transfer', () {
    test('separate imports keep local files and translate playlist IDs', () async {
      final pair = await _Pair.create(withStorage: true);
      await pair.start();
      final a = pair.envA.addTrack(id: 'desktop-01', title: 'It Hates Me So Much',
          artist: 'Valve Studio Orchestra', downloaded: true, favorite: true);
      final b = pair.envB.addTrack(id: 'notebook-02', title: a.title,
          artist: a.artist, downloaded: true);
      final now = DateTime.now().toUtc();
      pair.envA.playlists.upsert(Playlist(id: 'mix', name: 'Mix',
          trackIds: [a.id], createdAt: now, updatedAt: now));
      final transfers = <LanTransfer>[];
      pair.serviceB.addListener(() => transfers.addAll(pair.serviceB.status.transfers));
      await pair.serviceA.syncAllPeers();
      await pair.serviceB.syncAllPeers();
      expect(pair.envA.tracks.all().single.id, a.id);
      expect(pair.envB.tracks.all().single.id, b.id);
      expect(pair.envB.tracks.byId(b.id)!.favorite, isTrue);
      expect(pair.envB.playlists.byId('mix')!.trackIds, [b.id]);
      expect(pair.envB.tracks.byId(b.id)!.audio!.relativePath, b.audio!.relativePath);
      expect(transfers, isEmpty);
      expect(pair.serviceB.status.batches, isEmpty);
    });

    test('same source with different IDs downloads only the missing file', () async {
      final pair = await _Pair.create(withStorage: true);
      const source = SourceRef(provider: 'youtube', id: 'source-01');
      pair.envA.addTrack(id: 'device-A-01', source: source,
          title: 'Original title', downloaded: true);
      pair.envB.addTrack(id: 'device-B-01', source: source, title: 'Renamed');
      await pair.start();
      await pair.serviceA.syncAllPeers();
      await pair.envB.waitFor(
        () => pair.envB.tracks.byId('device-B-01')!.isDownloaded,
        describe: 'audio on the existing local row',
      );
      expect(pair.envB.tracks.all().single.id, 'device-B-01');
      expect(pair.serviceB.status.batches['Receiving']!.count, 1);
    });

    test('different durations and variants are not aliases', () async {
      final pair = await _Pair.create();
      pair.envA.addTrack(id: 'long-song', duration: const Duration(minutes: 5));
      pair.envB.addTrack(id: 'short-song');
      pair.envB.addTrack(id: 'cover-song', variant: TrackVariant.cover,
          duration: const Duration(minutes: 5));
      await pair.start();
      await pair.serviceA.syncAllPeers();
      expect(pair.envB.tracks.all(), hasLength(3));
    });

    test('one batch spans audio and covers, repeat sync skips both', () async {
      final pair = await _Pair.create(withStorage: true);
      for (final id in ['song-0001', 'song-0002']) {
        final t = pair.envA.addTrack(id: id, title: id, downloaded: true);
        final path = pair.envA.storage.artworkPathFor(t);
        await pair.envA.storage.writeBytes(path, [1, 2, 3]);
        pair.envA.tracks.upsert(t.copyWith(artworkPath: path));
      }
      final history = <LanBatch>[];
      pair.serviceB.addListener(() {
        final batch = pair.serviceB.status.batches['Receiving'];
        if (batch != null) history.add(batch);
      });
      await pair.start();
      await pair.serviceA.syncAllPeers();
      await pair.envB.waitFor(() => history.isNotEmpty && history.last.done == 4,
          describe: 'all audio and covers');
      expect(history.map((b) => b.count).toSet(), {4});
      expect(history.map((b) => b.done).toSet(), {0, 1, 2, 3, 4});
      expect(history.last.bytes, 2054);
      expect(history.last.failed, 0);
      expect(pair.serviceA.status.batches.values.single.done, 4);
      history.clear();
      await pair.serviceB.syncAllPeers();
      await pair.serviceA.syncAllPeers();
      expect(history.every((b) => b.done == 4), isTrue);
    });

    test('a peer that has the file hands its bytes over', () async {
      final pair = await _Pair.create(withStorage: true);
      await pair.start();

      // A owns a downloaded track: a real file sits in A's media store.
      pair.envA.addTrack(id: 'song-a-01', title: 'LAN Song', downloaded: true);
      // B holds the same track id but no audio. Added locally rather than via a
      // sync exchange so this exercises fetchAudioFromPeers on its own, with no
      // background delivery racing it.
      final trackB =
          pair.envB.addTrack(id: 'song-a-01', title: 'LAN Song', downloaded: false);
      expect(trackB.isDownloaded, isFalse);

      final progress = <LanTransfer>[];
      pair.serviceB.addListener(() {
        progress.addAll(pair.serviceB.status.transfers);
      });
      final got = await pair.serviceB.fetchAudioFromPeers(trackB);
      expect(progress.last.total, 1024);
      expect(progress.last.bytes, 1024);
      expect(progress.last.speed, greaterThan(0));
      expect(pair.serviceB.status.transfers, isEmpty);
      expect(pair.envB.tracks.byId(trackB.id)!.updatedAt, trackB.updatedAt);
      expect(pair.envB.tracks.dirty().map((t) => t.id), contains(trackB.id));
      expect(got, isTrue, reason: 'A should be able to serve the file');

      final stored = pair.envB.tracks.byId('song-a-01');
      expect(stored, isNotNull);
      expect(stored!.isDownloaded, isTrue);
      final audio = stored.audio!;
      expect(pair.envB.storage.exists(audio), isTrue);

      // The bytes that land on B are exactly the ones A had on disk, and the
      // metadata headers rebuilt a usable LocalAudio.
      final bytes =
          await File(pair.envB.storage.absolutePath(audio.relativePath))
              .readAsBytes();
      expect(bytes, List<int>.filled(1024, 7));
      expect(audio.codec, AudioCodec.opus);
      expect(audio.quality, AudioQuality.high);
      expect(audio.sizeBytes, 1024);
    });

    test('a cover added after sync reaches an already downloaded track', () async {
      final pair = await _Pair.create(withStorage: true);
      await pair.start();
      const id = 'cover-test';
      pair.envA.addTrack(id: id, downloaded: true, favorite: true);
      pair.envB.addTrack(id: id, downloaded: true);
      await pair.serviceA.syncAllPeers();
      final source = pair.envA.tracks.byId(id)!;
      expect(source.favorite, isTrue);
      final path = pair.envA.storage.artworkPathFor(source);
      await pair.envA.storage.writeBytes(path, [1, 2, 3]);
      pair.envA.tracks.upsert(source.copyWith(
        artworkPath: path, updatedAt: source.updatedAt,
      ), dirty: false);
      await pair.serviceB.syncAllPeers();
      await pair.envB.waitFor(
        () => pair.envB.tracks.byId(id)?.artworkPath != null,
        describe: 'B to receive a cover',
      );
      final target = pair.envB.tracks.byId(id)!;
      expect(target.updatedAt, source.updatedAt);
      expect(target.favorite, isTrue);
      expect(await File(pair.envB.storage.absolutePath(target.artworkPath!))
          .readAsBytes(), [1, 2, 3]);
    });

    test('a track no peer has a file for stays undownloaded', () async {
      final pair = await _Pair.create(withStorage: true);
      await pair.start();

      // A has the track but never downloaded a file for it.
      pair.envA.addTrack(id: 'no-file-01', title: 'No File', downloaded: false);
      final trackB =
          pair.envB.addTrack(id: 'no-file-01', title: 'No File', downloaded: false);

      final progress = <LanTransfer>[];
      pair.serviceB.addListener(() {
        progress.addAll(pair.serviceB.status.transfers);
      });
      final got = await pair.serviceB.fetchAudioFromPeers(trackB);
      expect(progress, isEmpty);
      expect(got, isFalse);
      expect(pair.envB.tracks.byId('no-file-01')!.isDownloaded, isFalse);
    });

    test('a downloaded track that arrives over sync gets its file automatically',
        () async {
      final pair = await _Pair.create(withStorage: true);
      await pair.start();

      // A downloads a track, then syncs. The metadata reaches B through the
      // exchange; B's side then pulls the file from A on its own — no download
      // from the source provider needed.
      pair.envA.addTrack(id: 'auto-song', title: 'Auto', downloaded: true);
      await pair.serviceA.syncAllPeers();

      await pair.envB.waitFor(
        () => pair.envB.tracks.byId('auto-song')?.isDownloaded == true,
        describe: 'B to receive the audio file over LAN',
        timeout: const Duration(seconds: 10),
      );

      final stored = pair.envB.tracks.byId('auto-song')!;
      expect(pair.envB.storage.exists(stored.audio!), isTrue);
      final bytes =
          await File(pair.envB.storage.absolutePath(stored.audio!.relativePath))
              .readAsBytes();
      expect(bytes, List<int>.filled(1024, 7));
    });

    test('a track no peer can supply is handed to the download queue', () async {
      final pair = await _Pair.create(withStorage: true);
      await pair.start();

      final queued = <String>[];
      pair.serviceB.onTracksArrived = (ids) {
        queued.addAll(ids);
        return ids.length;
      };

      // A has the track but no file for it, so no peer can serve the bytes and
      // B must fall back to queueing a real download.
      pair.envA
          .addTrack(id: 'needs-download', title: 'Needs Download', downloaded: false);
      await pair.serviceA.syncAllPeers();

      await pair.envB.waitFor(
        () => queued.contains('needs-download'),
        describe: 'the unresolved track to reach the download queue',
        timeout: const Duration(seconds: 10),
      );
    });
  });
}