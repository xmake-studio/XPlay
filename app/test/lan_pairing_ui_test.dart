import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/features/settings/settings_screen.dart';
import 'package:xplay/data/db/lan_store.dart';
import 'package:xplay/sync/lan_discovery.dart';
import 'package:xplay/sync/lan_pairing.dart';
import 'package:xplay/sync/lan_sync.dart';
import 'package:xplay/ui/shell.dart';

import 'support/env.dart';
import 'support/pump.dart';

const int _port = 50556;

/// An instance on loopback, kept apart from any XPlay running on this machine.
LanSyncService _service(TestEnv env) {
  LanSyncService? service;
  service = LanSyncService(
    database: env.database,
    tracks: env.tracks,
    playlists: env.playlists,
    settings: env.settings,
    discovery: LanDiscovery(
      settings: env.settings,
      syncPortProvider: () => service?.port ?? 0,
      listenAddress: InternetAddress.loopbackIPv4,
      targetAddress: InternetAddress.loopbackIPv4,
      discoveryPort: _port,
    ),
  );
  return service;
}

void main() {
  // Flutter's test binding answers every HttpClient with 400 otherwise.
  setUp(() => HttpOverrides.global = null);

  /// Alternates real time, which sockets need, with pumps, which run what the
  /// widgets were waiting to do with the answers.
  Future<void> until(
    WidgetTester tester,
    bool Function() ready,
    String what,
  ) async {
    for (var i = 0; i < 100; i++) {
      if (ready()) return;
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 1));
    }
    fail('Timed out waiting for $what');
  }

  testWidgets('a nearby device is paired by typing its code', (tester) async {
    HttpOverrides.global = null;
    final desk = (await tester.runAsync(newTestEnv))!;
    final phone = (await tester.runAsync(newTestEnv))!;
    desk.settings.update(
        (s) => s.copyWith(deviceId: 'desk', deviceName: 'Desk'));
    phone.settings.update(
        (s) => s.copyWith(deviceId: 'phone', deviceName: 'Phone'));
    final deskSync = _service(desk);
    final phoneSync = _service(phone);
    desk.useLanSync(deskSync);

    await tester.runAsync(() async {
      phoneSync.start();
      await phone.waitFor(() => phoneSync.isRunning, describe: 'phone');
      deskSync.start();
      await desk.waitFor(() => deskSync.status.peers.isNotEmpty,
          describe: 'desk to see the phone');
    });

    await pumpApp(tester, desk);
    await goToSettings(tester, SettingsCategory.sync);
    final row = find.byKey(const ValueKey('lan-nearby-phone'));
    await tester.scrollUntilVisible(row, 300,
        scrollable: find
            .descendant(
              of: find.byType(ListView).last,
              matching: find.byType(Scrollable),
            )
            .first);
    await tester.ensureVisible(row);
    await tester.pump();
    await tester.tap(row);
    await tester.pump();
    await until(tester, () => phoneSync.pairingOffer != null, 'a code');
    final input = find.byKey(const ValueKey('pairing-code'));
    await until(tester, () => input.evaluate().isNotEmpty, 'the code field');

    await tester.enterText(input, phoneSync.pairingOffer!.code);
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Pair'));
    await tester.pump();
    await until(tester,
        () => LanStore(desk.database).pairedDevices().isNotEmpty, 'pairing');
    await until(tester, () => input.evaluate().isEmpty, 'the dialog to close');

    expect(input, findsNothing);
    expect(find.byKey(const ValueKey('lan-paired-phone')), findsOneWidget);
    expect(LanStore(phone.database).pairedDevices().single.deviceName, 'Desk');

    // Now the other way round: the phone asks, and the desk shows the code
    // whatever screen is open.
    await goToSection(tester, AppSection.library);
    var answered = false;
    unawaited(phoneSync.beginPairing('desk').then((_) => answered = true));
    await until(tester, () => deskSync.pairingOffer != null, 'the request');
    await tester.pump();
    await tester.pump();
    final code = deskSync.pairingOffer!.code;
    expect(code, hasLength(LanPairing.codeLength));
    expect(find.text('Phone wants to pair'), findsOneWidget);
    expect(find.text('${code.substring(0, 3)} ${code.substring(3)}'),
        findsOneWidget);
    await tester.tap(find.text('Decline'));
    await tester.pump();
    expect(find.text('Phone wants to pair'), findsNothing);
    expect(deskSync.pairingOffer, isNull);

    // Or closing the sockets below cuts the answer off.
    await until(tester, () => answered, 'the phone to hear back');

    await tester.pumpWidget(const SizedBox());
    // Past the delay settings are saved after.
    await tester.pump(const Duration(seconds: 1));
    await tester.runAsync(() async {
      phoneSync.dispose();
      deskSync.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
  });
}
