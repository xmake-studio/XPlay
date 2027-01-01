import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/app.dart';
import 'package:xplay/core/system_accent.dart';
import 'package:xplay/core/theme.dart';
import 'package:xplay/data/settings/app_settings.dart';

import 'support/env.dart';
import 'support/pump.dart';

/// Relative luminance, per WCAG.
double _luminance(Color color) {
  double channel(double value) =>
      value <= 0.03928 ? value / 12.92 : math.pow((value + 0.055) / 1.055, 2.4)
          as double;
  return 0.2126 * channel(color.r) +
      0.7152 * channel(color.g) +
      0.0722 * channel(color.b);
}

/// WCAG contrast ratio between two opaque colours.
double _contrast(Color a, Color b) {
  final la = _luminance(a);
  final lb = _luminance(b);
  final lighter = math.max(la, lb);
  final darker = math.min(la, lb);
  return (lighter + 0.05) / (darker + 0.05);
}

void main() {
  group('following the system theme', () {
    setUpTestEnv();

    testWidgets('a light desktop gets the light palette', (tester) async {
      final env = testEnv;
      await pumpApp(tester, env, platformBrightness: Brightness.light);

      expect(renderedPalette(tester).brightness, Brightness.light);
      expect(
        tester.widget<Scaffold>(find.byType(Scaffold).first).backgroundColor ??
            Theme.of(tester.element(find.byType(Scaffold).first))
                .scaffoldBackgroundColor,
        XPalette.light.background,
      );
    });

    testWidgets('a dark desktop gets the dark palette', (tester) async {
      final env = testEnv;
      await pumpApp(tester, env, platformBrightness: Brightness.dark);

      expect(renderedPalette(tester).brightness, Brightness.dark);
    });

    testWidgets('switching the OS theme repaints without a restart',
        (tester) async {
      final env = testEnv;
      await pumpApp(tester, env, platformBrightness: Brightness.dark);
      expect(renderedPalette(tester).isDark, isTrue);

      // The user flips their desktop to light mode while XPlay is running.
      await pumpApp(tester, env, platformBrightness: Brightness.light);
      expect(renderedPalette(tester).isDark, isFalse);
    });

    testWidgets('an explicit choice overrides the system', (tester) async {
      final env = testEnv;
      env.settings.update(
        (current) => current.copyWith(themeMode: AppThemeMode.dark),
      );

      await pumpApp(tester, env, platformBrightness: Brightness.light);
      expect(renderedPalette(tester).isDark, isTrue);

      env.settings.update(
        (current) => current.copyWith(themeMode: AppThemeMode.light),
      );
      await tester.pump();
      expect(renderedPalette(tester).isDark, isFalse);
    });

    testWidgets('the choice survives a restart', (tester) async {
      final env = testEnv;
      env.settings
        ..update((current) => current.copyWith(themeMode: AppThemeMode.light))
        ..flush();

      final reloaded = SettingsStore(env.database).load();
      expect(reloaded.themeMode, AppThemeMode.light);
    });

    test('a stored value from an older build defaults to following the OS', () {
      final settings = AppSettings.fromJson(const {'deviceId': 'x'});
      expect(settings.themeMode, AppThemeMode.system);
    });
  });

  group('both palettes are usable', () {
    for (final entry in {
      'dark': XPalette.dark,
      'light': XPalette.light,
    }.entries) {
      final name = entry.key;
      final palette = entry.value;

      test('$name: body text is readable on every background', () {
        for (final background in {
          'background': palette.background,
          'surface': palette.surface,
          'surfaceRaised': palette.surfaceRaised,
        }.entries) {
          expect(
            _contrast(palette.textPrimary, background.value),
            greaterThanOrEqualTo(4.5),
            reason: '$name textPrimary on ${background.key}',
          );
          expect(
            _contrast(palette.textSecondary, background.value),
            greaterThanOrEqualTo(4.5),
            reason: '$name textSecondary on ${background.key}',
          );
        }
      });

      test('$name: the accent is readable as text and as a button', () {
        expect(
          _contrast(palette.accent, palette.background),
          greaterThanOrEqualTo(3.0),
          reason: '$name accent on background',
        );
        expect(
          _contrast(palette.textOnAccent, palette.accent),
          greaterThanOrEqualTo(4.5),
          reason: '$name label on a filled accent button',
        );
      });

      test('$name: status colours stand out from the surface', () {
        for (final status in {
          'error': palette.error,
          'warning': palette.warning,
          'success': palette.success,
          'info': palette.info,
        }.entries) {
          expect(
            _contrast(status.value, palette.surfaceRaised),
            greaterThanOrEqualTo(3.0),
            reason: '$name ${status.key} on surfaceRaised',
          );
        }
      });

      test('$name: the theme carries its own palette', () {
        final theme = XTheme.build(palette);
        expect(theme.extension<XPalette>(), same(palette));
        expect(theme.brightness, palette.brightness);
        expect(theme.scaffoldBackgroundColor, palette.background);
        expect(theme.colorScheme.primary, palette.accent);
      });
    }
  });

  group('the accent picked in Windows', () {
    setUpTestEnv();

    test('is legible in both themes, whatever was picked', () {
      for (final seed in const [
        Color(0xFF0099BC),
        Color(0xFF000000),
        Color(0xFFFFFFFF),
        Color(0xFFFFFF00),
        Color(0xFF0000FF),
        Color(0xFF4C4A48),
        Color(0xFFE81123),
        Color(0xFF00FF7F),
      ]) {
        for (final base in [XPalette.dark, XPalette.light]) {
          final palette = base.withAccent(seed);
          final name = '$seed on ${base.brightness.name}';
          for (final behind in [
            palette.background,
            palette.surface,
            palette.surfaceRaised,
            palette.textOnAccent,
          ]) {
            expect(_contrast(palette.accent, behind),
                greaterThanOrEqualTo(4.5),
                reason: name);
          }
        }
      }
    });

    test('keeps its hue, and is left alone where it already reads', () {
      const teal = Color(0xFF0099BC);
      final hue = HSLColor.fromColor(teal).hue;
      for (final base in [XPalette.dark, XPalette.light]) {
        expect(HSLColor.fromColor(base.withAccent(teal).accent).hue,
            closeTo(hue, 1.5));
      }
      expect(XPalette.dark.withAccent(teal).accent, teal);
    });

    testWidgets('is used, follows a change, and can be switched off',
        (tester) async {
      final env = testEnv;
      final accent = SystemAccent()..value = const Color(0xFF0099BC);
      await pumpApp(
        tester,
        env,
        platformBrightness: Brightness.dark,
        overrides: [systemAccentProvider.overrideWith((ref) => accent)],
      );
      expect(renderedPalette(tester).accent, const Color(0xFF0099BC));

      accent.value = const Color(0xFF00CC6A);
      await tester.pump();
      expect(renderedPalette(tester).accent, const Color(0xFF00CC6A));

      env.settings
          .update((current) => current.copyWith(followSystemAccent: false));
      await tester.pump();
      expect(renderedPalette(tester).accent, XPalette.dark.accent);
    });
  });

  group('motion stays off', () {
    setUpTestEnv();

    testWidgets('animations are disabled app-wide', (tester) async {
      final env = testEnv;
      await pumpApp(tester, env);

      final context = tester.element(find.byType(Scaffold).first);
      expect(MediaQuery.of(context).disableAnimations, isTrue);
    });

    test('page transitions are instant on every platform', () {
      final builders = XTheme.dark().pageTransitionsTheme.builders;
      expect(builders.keys.toSet(), TargetPlatform.values.toSet());
    });

    test('button styles animate for no time at all', () {
      for (final theme in [XTheme.dark(), XTheme.light()]) {
        expect(
          theme.filledButtonTheme.style?.animationDuration,
          Duration.zero,
        );
        expect(
          theme.outlinedButtonTheme.style?.animationDuration,
          Duration.zero,
        );
      }
    });
  });

  group('extreme font sizes', () {
    setUpTestEnv();

    testWidgets('a very large system font is clamped, not obeyed blindly',
        (tester) async {
      final env = testEnv;
      tester.platformDispatcher.textScaleFactorTestValue = 3.0;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

      await pumpApp(tester, env);

      final context = tester.element(find.byType(Scaffold).first);
      expect(MediaQuery.of(context).textScaler.scale(10), lessThanOrEqualTo(13));
    });
  });
}
