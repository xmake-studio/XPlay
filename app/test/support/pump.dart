import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/app.dart';
import 'package:xplay/core/theme.dart';
import 'package:xplay/features/settings/settings_screen.dart';
import 'package:xplay/providers.dart';
import 'package:xplay/ui/shell.dart';
import 'package:xplay/ui/widgets/playing_bars.dart';

import 'env.dart';

/// Mounts the whole app — shell, player bar, navigation and all — against
/// [env]'s services.
///
/// Screen tests go through the real root widget rather than mounting one
/// screen in isolation, because several of the things worth testing (the theme
/// following the OS, a failure reaching the snack bar) only exist above the
/// individual screens.
Future<void> pumpApp(
  WidgetTester tester,
  TestEnv env, {
  Brightness platformBrightness = Brightness.dark,
  Size size = const Size(1280, 900),
  List<Override> overrides = const [],
}) async {
  tester.view
    ..physicalSize = size
    ..devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  stillPlayingBars();

  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        servicesProvider.overrideWithValue(env.services),
        ...overrides,
      ],
      child: MediaQuery(
        // Built from the view rather than from scratch: the shell picks its
        // layout from MediaQuery.size, and a hand-rolled MediaQueryData would
        // hand it a zero-sized window.
        data: MediaQueryData.fromView(tester.view)
            .copyWith(platformBrightness: platformBrightness),
        child: const XPlayApp(),
      ),
    ),
  );
  await tester.pump();
}

/// Taps a top-level navigation destination.
Future<void> goToSection(WidgetTester tester, AppSection section) async {
  await tester.tap(find.byKey(AppShell.navKeyFor(section)));
  await tester.pump();
}

/// Opens one category of the settings.
Future<void> goToSettings(WidgetTester tester, SettingsCategory category) async {
  await goToSection(tester, AppSection.settings);
  await tester.tap(find.byKey(SettingsScreen.keyFor(category)));
  await tester.pump();
}

/// Puts a mouse pointer over [finder] and leaves it there.
///
/// The sidebar reveals a playlist's play button and its menu on hover, the way
/// Spotify does, so a test that never moves a mouse cannot reach either.
Future<void> hoverOver(WidgetTester tester, Finder finder) async {
  final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
  await gesture.addPointer(location: Offset.zero);
  addTearDown(gesture.removePointer);
  await tester.pump();
  await gesture.moveTo(tester.getCenter(finder));
  await tester.pump();
}

/// Presses the secondary mouse button over [finder], as a right-click.
///
/// [WidgetTester.tap] has no notion of which button was pressed, and the
/// context menus listen for the raw secondary-button pointer rather than for a
/// gesture, so reaching them takes a gesture built by hand.
Future<void> rightClick(WidgetTester tester, Finder finder) async {
  final gesture = await tester.startGesture(
    tester.getCenter(finder),
    kind: PointerDeviceKind.mouse,
    buttons: kSecondaryButton,
  );
  await tester.pump();
  await gesture.up();
  await tester.pump();
}

/// Freezes the playing-track marker for the duration of the test.
///
/// The bars repeat forever by design, which is exactly what `pumpAndSettle`
/// waits for the absence of. Any test that opens a dialog or a sheet while a
/// track is playing would otherwise time out rather than fail on its subject.
/// A test that is *about* the animation simply does not call this.
void stillPlayingBars() {
  playingBarsAnimate = false;
  addTearDown(() => playingBarsAnimate = true);
}

/// Mounts one widget with the app's theme, for tests that do not need the
/// whole shell.
Future<void> pumpThemed(
  WidgetTester tester,
  Widget child, {
  Brightness brightness = Brightness.dark,
}) async {
  stillPlayingBars();
  await tester.pumpWidget(
    MaterialApp(
      theme: brightness == Brightness.dark ? XTheme.dark() : XTheme.light(),
      home: Scaffold(body: child),
    ),
  );
}

/// The palette the app actually rendered with.
XPalette renderedPalette(WidgetTester tester) {
  final context = tester.element(find.byType(Scaffold).first);
  return XColors.of(context);
}
