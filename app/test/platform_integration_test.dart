import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/playback/windows_media_controls.dart';
import 'package:xplay/ui/widgets/playing_bars.dart';
import 'package:xplay/ui/window_chrome.dart';

import 'support/pump.dart';

/// The parts of XPlay that talk to the operating system.
///
/// None of this can be seen without a real Windows session in front of you,
/// which is exactly why it went wrong quietly: a title bar of the wrong colour
/// and a media session with no artwork both look like nothing at all from a
/// test that never leaves Dart. What *is* testable is the shape of what gets
/// sent, and that is where both bugs lived.
void main() {
  group('artwork for the Windows media session', () {
    test('a path on disk becomes a file URI', () {
      // SMTC does not take a path. The plugin hands whatever it is given to
      // Windows.Foundation.Uri.CreateUri, which rejects a backslashed path —
      // so every track was published with no cover and the volume flyout drew
      // the generic placeholder.
      expect(
        WindowsMediaControls.thumbnailUriFor(
          r'C:\Users\me\AppData\XPlay\artwork\abc.jpg',
        ),
        'file:///C:/Users/me/AppData/XPlay/artwork/abc.jpg',
      );
    });

    test('a path with spaces is escaped', () {
      final uri = WindowsMediaControls.thumbnailUriFor(
        r'C:\My Music\cover art.jpg',
      );
      expect(uri, startsWith('file:///C:/'));
      expect(uri, isNot(contains(' ')));
    });

    test('a URL is already a URI and is left alone', () {
      expect(
        WindowsMediaControls.thumbnailUriFor('https://img.invalid/cover.jpg'),
        'https://img.invalid/cover.jpg',
      );
      expect(
        WindowsMediaControls.thumbnailUriFor('file:///C:/a.jpg'),
        'file:///C:/a.jpg',
      );
    });

    test('no artwork stays no artwork', () {
      expect(WindowsMediaControls.thumbnailUriFor(null), isNull);
      expect(WindowsMediaControls.thumbnailUriFor('  '), isNull);
    });
  });

  group('the native title bar follows the app theme', () {
    late List<MethodCall> calls;

    setUp(() {
      calls = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel(WindowChrome.channelName),
        (call) async {
          calls.add(call);
          return null;
        },
      );
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel(WindowChrome.channelName),
        null,
      );
    });

    /// Runs [body] with the platform reported as [platform].
    ///
    /// Reset inside the test rather than in `tearDown`: the framework checks
    /// that no foundation debug variable outlives the test body, and that
    /// check runs before any teardown does.
    Future<void> asPlatform(
      TargetPlatform platform,
      Future<void> Function() body,
    ) async {
      debugDefaultTargetPlatformOverride = platform;
      try {
        await body();
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    }

    Widget app(Brightness brightness) => MaterialApp(
          theme: ThemeData(brightness: brightness),
          // As the app does: a theme change is a cut, not a 200 ms cross-fade
          // through every colour in between.
          themeAnimationDuration: Duration.zero,
          home: const TitleBarBrightness(child: SizedBox()),
        );

    testWidgets('a dark theme asks for a dark frame', (tester) async {
      await asPlatform(TargetPlatform.windows, () async {
        await tester.pumpWidget(app(Brightness.dark));
        await tester.pump();

        expect(calls.single.method, 'setTitleBarDark');
        expect(calls.single.arguments, isTrue);
      });
    });

    testWidgets('changing the theme reaches the frame', (tester) async {
      // The bug: the frame was painted once at startup from the *registry*, so
      // an app set to Light on a dark desktop — or following a system that
      // changed later — kept a black title bar over a white window.
      await asPlatform(TargetPlatform.windows, () async {
        await tester.pumpWidget(app(Brightness.dark));
        await tester.pump();
        await tester.pumpWidget(app(Brightness.light));
        await tester.pump();

        expect(calls.map((call) => call.arguments), [true, false]);
      });
    });

    testWidgets('a theme that has not changed is not re-sent', (tester) async {
      await asPlatform(TargetPlatform.windows, () async {
        await tester.pumpWidget(app(Brightness.dark));
        await tester.pump();
        await tester.pumpWidget(app(Brightness.dark));
        await tester.pump();

        expect(calls, hasLength(1));
      });
    });

    testWidgets('nothing is sent on a platform with no window frame',
        (tester) async {
      await asPlatform(TargetPlatform.android, () async {
        await tester.pumpWidget(app(Brightness.dark));
        await tester.pump();

        expect(calls, isEmpty);
      });
    });
  });

  group('the playing marker', () {
    // The one exception to the app's no-animation rule, and it earns it: three
    // bars held still are indistinguishable from an icon.
    test('every bar moves and none of them disappears', () {
      final heights = [
        for (var i = 0; i <= 20; i++) playingBarHeightAt(i / 20),
      ];
      expect(heights.every((h) => h >= 0.2 && h <= 1.0), isTrue);
      expect(heights.toSet().length, greaterThan(5), reason: 'it has to move');
    });

    testWidgets('keeps painting while a track is playing', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: PlayingBars(animate: true)),
      );
      await tester.pump(const Duration(milliseconds: 100));

      expect(
        tester.binding.hasScheduledFrame,
        isTrue,
        reason: 'a running animation asks for the next frame',
      );

      // Left running it would keep asking forever, which is what makes
      // `pumpAndSettle` unusable — so it is stopped before the test ends.
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    });

    testWidgets('asks for no frames at all while paused', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: PlayingBars(animate: false)),
      );
      await tester.pump(const Duration(milliseconds: 100));

      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('the test harness can hold it still', (tester) async {
      // Every widget test relies on this: an animation that never settles
      // turns `pumpAndSettle` into a timeout rather than an assertion.
      stillPlayingBars();
      await tester.pumpWidget(
        const MaterialApp(home: PlayingBars(animate: true)),
      );
      await tester.pump(const Duration(milliseconds: 100));

      expect(tester.binding.hasScheduledFrame, isFalse);
    });
  });
}
