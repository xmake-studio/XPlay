// ignore_for_file: invalid_use_of_visible_for_testing_member
// Draws the screenshots in docs/screenshots from a made-up library.
//
//   cd app
//   flutter test tool/readme_screenshots.dart
//
// The real screens over the test suite's in-memory services, so no personal
// library ends up in the README and nothing has to be running.
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/app.dart';
import 'package:xplay/core/theme.dart';
import 'package:xplay/data/db/lan_store.dart';
import 'package:xplay/providers.dart';
import 'package:xplay/sync/lan_discovery.dart';
import 'package:xplay/sync/lan_pairing.dart';
import 'package:xplay/sync/lan_sync.dart';
import 'package:xplay/ui/shell.dart';

import '../test/support/env.dart';
import '../test/support/pump.dart';

const _songs = [
  ('Night Drive', 'Neon Harbor', 'City Lights', 0),
  ('Paper Planes', 'Mira Vale', 'Small Hours', 1),
  ('Северный ветер', 'Полюс', 'Мерзлота', 2),
  ('Slow Tide', 'Neon Harbor', 'City Lights', 0),
  ('Glasshouse', 'The Late Trains', 'Platform 9', 3),
  ('Утро в горах', 'Анна Лис', 'Высота', 4),
  ('Static Bloom', 'Mira Vale', 'Small Hours', 1),
  ('Last Carriage', 'The Late Trains', 'Platform 9', 3),
  ('Лёд', 'Полюс', 'Мерзлота', 2),
  ('Harbor Lights', 'Neon Harbor', 'City Lights', 0),
  ('Перевал', 'Анна Лис', 'Высота', 4),
  ('Signal Lost', 'Orbit 12', 'Low Orbit', 5),
  ('Quiet Engines', 'Orbit 12', 'Low Orbit', 5),
];

const _palettes = [
  [Color(0xFF5B2BE0), Color(0xFFFF6A88)],
  [Color(0xFFFFB347), Color(0xFFB83280)],
  [Color(0xFF0F2027), Color(0xFF5BC0DE)],
  [Color(0xFF11998E), Color(0xFFE8F5A2)],
  [Color(0xFFFC5C7D), Color(0xFF6A82FB)],
  [Color(0xFF232526), Color(0xFFFFAA1D)],
];

Future<Uint8List> _cover(int index) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  const rect = Rect.fromLTWH(0, 0, 300, 300);
  canvas.drawRect(
    rect,
    Paint()
      ..shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: _palettes[index],
      ).createShader(rect),
  );
  for (var ring = 0; ring < 4; ring++) {
    canvas.drawCircle(
      Offset(60.0 + index * 36, 210),
      40.0 + ring * 38,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 5
        ..color = Colors.white.withValues(alpha: 0.35 - ring * 0.07),
    );
  }
  final image = await recorder.endRecording().toImage(300, 300);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}

Future<void> _loadFonts() async {
  final flutter = File(Platform.resolvedExecutable).parent.path;
  final root = flutter.substring(0, flutter.indexOf('cache') + 5);
  Future<ByteData> read(String path) async =>
      ByteData.sublistView(await File(path).readAsBytes());
  final fonts = '${Platform.environment['WINDIR']}/Fonts';
  for (final family in ['Segoe UI', 'Roboto']) {
    await (FontLoader(family)
          ..addFont(read('$fonts/segoeui.ttf'))
          ..addFont(read('$fonts/seguisb.ttf'))
          ..addFont(read('$fonts/segoeuib.ttf')))
        .load();
  }
  await (FontLoader('MaterialIcons')
        ..addFont(read('$root/artifacts/material_fonts/MaterialIcons-Regular.otf')))
      .load();
}

LanSyncService _lan(TestEnv env) {
  LanSyncService? service;
  return service = LanSyncService(
    database: env.database,
    tracks: env.tracks,
    playlists: env.playlists,
    settings: env.settings,
    discovery: LanDiscovery(
      settings: env.settings,
      syncPortProvider: () => service?.port ?? 0,
      listenAddress: InternetAddress.loopbackIPv4,
      targetAddress: InternetAddress.loopbackIPv4,
      discoveryPort: 50557,
    ),
  );
}

void main() {
  testWidgets('screenshots', (tester) async {
    HttpOverrides.global = null;
    XTheme.fontFamily = 'Segoe UI';
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final key = GlobalKey();

    final desk = (await tester.runAsync(newTestEnv))!;
    final phone = (await tester.runAsync(newTestEnv))!;
    final laptop = (await tester.runAsync(newTestEnv))!;
    for (final (env, id, name) in [
      (desk, 'desk', 'Домашний ПК'),
      (phone, 'phone', 'Pixel 9'),
      (laptop, 'laptop', 'Ноутбук'),
    ]) {
      env.settings.update((s) => s.copyWith(deviceId: id, deviceName: name));
    }
    final secret = LanPairing.randomHex(32);
    for (final (env, other, name) in [
      (desk, 'laptop', 'Ноутбук'),
      (laptop, 'desk', 'Домашний ПК'),
    ]) {
      LanStore(env.database).savePairing(
        LanPairedDevice(deviceId: other, deviceName: name, secret: secret),
      );
    }

    await tester.runAsync(() async {
      await _loadFonts();
      final covers = [
        for (var i = 0; i < _palettes.length; i++) await _cover(i),
      ];
      final now = DateTime.now().toUtc();
      final ids = <String>[];
      for (final (index, (title, artist, album, cover)) in _songs.indexed) {
        final track = desk.addTrack(
          id: 'song-$index',
          title: title,
          artist: artist,
          album: album,
          duration: Duration(seconds: 151 + (index * 37) % 140),
          downloaded: true,
          favorite: index % 3 == 0,
          playCount: 40 - index * 3,
          addedAt: now.subtract(Duration(hours: index * 9)),
        );
        final path = desk.storage.artworkPathFor(track);
        await desk.storage.writeBytes(path, covers[cover]);
        desk.library.save(track.copyWith(artworkPath: path));
        ids.add(track.id);
      }
      desk.library.createPlaylist(name: 'В дорогу', trackIds: ids.sublist(0, 6));
      desk.library.createPlaylist(name: 'Focus', trackIds: ids.sublist(5, 12));
      desk.library.createPlaylist(name: 'Русское', trackIds: [ids[2], ids[5], ids[8]]);
    });

    final services = {
      desk: _lan(desk), phone: _lan(phone), laptop: _lan(laptop),
    };
    desk.useLanSync(services[desk]!);

    Future<void> settle([int rounds = 12]) async {
      for (var i = 0; i < rounds; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 60)));
        await tester.pump(const Duration(milliseconds: 10));
      }
    }

    Future<void> shoot(String name) async {
      await settle();
      await tester.runAsync(() async {
        final boundary =
            key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final image = await boundary.toImage(pixelRatio: 1.5);
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        await File('../docs/screenshots/$name.png')
            .writeAsBytes(data!.buffer.asUint8List());
      });
    }

    Future<void> mount(Size size) async {
      tester.view
        ..physicalSize = size
        ..devicePixelRatio = 1;
      stillPlayingBars();
      await tester.pumpWidget(RepaintBoundary(
        key: key,
        child: ProviderScope(
          overrides: [servicesProvider.overrideWithValue(desk.services)],
          child: MediaQuery(
            data: MediaQueryData.fromView(tester.view)
                .copyWith(platformBrightness: Brightness.dark),
            child: const XPlayApp(),
          ),
        ),
      ));
      await tester.pump();
    }

    await mount(const Size(1180, 720));
    await tester.runAsync(
        () => desk.player.playAll(desk.tracks.all(), startIndex: 1));
    await shoot('library');

    // Settings, at the device list, with one paired and one new device.
    await tester.runAsync(() async {
      for (final service in services.values) {
        service.start();
        await desk.waitFor(() => service.isRunning, describe: 'a service');
      }
      await desk.waitFor(
        () => services[desk]!.status.peers.where((p) => p.online).length == 2,
        describe: 'both devices',
      );
      unawaited(services[desk]!.syncAllPeers());
    });
    await goToSection(tester, AppSection.settings);
    final nearby = find.byKey(const ValueKey('lan-nearby-phone'));
    await tester.scrollUntilVisible(nearby, 200,
        scrollable: find
            .descendant(
              of: find.byType(ListView).last,
              matching: find.byType(Scrollable),
            )
            .first);
    await Scrollable.ensureVisible(tester.element(nearby), alignment: 0.75);
    await shoot('devices');

    await tester.tap(nearby);
    await settle();
    await tester.enterText(find.byKey(const ValueKey('pairing-code')), '4821');
    await shoot('pairing-enter');
    await tester.tap(find.text('Cancel'));
    await settle();

    unawaited(services[phone]!.beginPairing('desk'));
    await settle();
    await shoot('pairing-code');
    await tester.tap(find.text('Decline'));
    await settle();

    // The same tree at another size: a new scope would find the services gone.
    await mount(const Size(400, 800));
    await goToSection(tester, AppSection.library);
    await shoot('phone-library');

    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() async {
      for (final service in services.values) {
        service.dispose();
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    debugDefaultTargetPlatformOverride = null;
  });
}
