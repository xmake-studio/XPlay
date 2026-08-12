// Drives the real Windows app, with real plugins and a real renderer, at the
// three actions reported as crashing. The widget-test harness cannot reproduce
// a native crash: it has no engine surface, no window and no plugins.
//
//   flutter test integration_test/crash_repro_test.dart -d windows
//
// One test, not three: booting the services twice initialises the Rust bridge
// behind the Windows media keys a second time, which throws on its own and
// tells us nothing about the crash being hunted.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:xplay/app.dart';
import 'package:xplay/app_services.dart';
import 'package:xplay/data/settings/app_settings.dart';
import 'package:xplay/features/settings/settings_screen.dart';
import 'package:xplay/providers.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('the three reported crash sites, in one session', (tester) async {
    MediaKit.ensureInitialized();
    final services = await AppServices.boot();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [servicesProvider.overrideWithValue(services)],
        child: const XPlayApp(),
      ),
    );
    await tester.pumpAndSettle(const Duration(seconds: 2));
    debugPrint('XPLAY-PROBE booted');

    // ---- 1. a library search with no results -------------------------------
    await tester.enterText(
      find.byType(TextField).first,
      'zzzzzznothingmatchesthiszzzzzz',
    );
    await tester.pumpAndSettle(const Duration(seconds: 2));
    debugPrint('XPLAY-PROBE 1 empty search survived');

    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle(const Duration(seconds: 3));
    debugPrint('XPLAY-PROBE 1b empty search submitted, survived');

    // ---- 2. changing the theme ---------------------------------------------
    // Appearance is the first card, so nothing has to be scrolled to reach it.
    await tester.tap(find.byIcon(Icons.tune_outlined).first);
    await tester.pumpAndSettle(const Duration(seconds: 2));
    debugPrint('XPLAY-PROBE 2 settings open');

    final settled = ProviderScope.containerOf(
      tester.element(find.byType(SettingsScreen)),
    ).read(settingsProvider).themeMode;

    for (final mode in [AppThemeMode.light, AppThemeMode.dark]) {
      await tester.tap(find.byWidgetPredicate(
        (w) => w is RadioListTile<AppThemeMode> && w.value == mode,
      ));
      await tester.pumpAndSettle(const Duration(seconds: 3));
      debugPrint('XPLAY-PROBE 2 theme ${mode.label} applied, survived');
    }

    // Put the user's own choice back: this runs against the real settings file.
    await tester.tap(find.byWidgetPredicate(
      (w) => w is RadioListTile<AppThemeMode> && w.value == settled,
    ));
    await tester.pumpAndSettle(const Duration(seconds: 2));
    debugPrint('XPLAY-PROBE 2 theme restored to ${settled.label}');

    // ---- 3. opening and closing the log view -------------------------------
    final settingsList = find
        .descendant(
          of: find.byType(SettingsScreen),
          matching: find.byType(Scrollable),
        )
        .first;

    await tester.dragUntilVisible(
      find.text('View log'),
      settingsList,
      const Offset(0, -220),
    );
    await tester.pumpAndSettle(const Duration(seconds: 1));
    await tester.tap(find.text('View log'));
    await tester.pumpAndSettle(const Duration(seconds: 2));
    debugPrint('XPLAY-PROBE 3 log dialog open');

    await tester.tap(find.text('Close').last);
    await tester.pumpAndSettle(const Duration(seconds: 3));
    debugPrint('XPLAY-PROBE 3 log dialog closed, survived');

    debugPrint('XPLAY-PROBE all three survived');
  }, timeout: const Timeout(Duration(minutes: 10)));
}
