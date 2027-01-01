import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core/system_accent.dart';
import 'core/theme.dart';
import 'data/settings/app_settings.dart';
import 'providers.dart';
import 'ui/playback_keys.dart';
import 'ui/shell.dart';
import 'ui/window_chrome.dart';

/// Root widget.
class XPlayApp extends ConsumerWidget {
  const XPlayApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final themeMode = ref.watch(themeModeProvider);
    final accent = ref.watch(accentProvider);

    return MaterialApp(
      title: 'XPlay',
      debugShowCheckedModeBanner: false,
      // Both palettes are supplied and the choice is left to [themeMode], so
      // "Match system" really does follow the OS: Flutter re-resolves this
      // whenever the platform brightness changes, with no restart.
      theme: XTheme.light(accent: accent),
      darkTheme: XTheme.dark(accent: accent),
      themeMode: themeMode,
      // A theme change is a cut, not a cross-fade. `MaterialApp` otherwise
      // interpolates every colour over 200 ms, which is both the largest
      // animation left in the app and a visibly muddy way to switch palettes.
      themeAnimationDuration: Duration.zero,
      scrollBehavior: const XScrollBehavior(),
      builder: (context, child) {
        final media = MediaQuery.of(context);
        return MediaQuery(
          // The single most effective switch for the "no animations" rule:
          // Flutter honours this across the framework, collapsing implicit
          // animations to zero duration. Combined with the theme's instant
          // page transitions and NoSplash, the only motion left is scrolling.
          data: media.copyWith(
            disableAnimations: true,
            // Respect the user's font size, but do not let an extreme setting
            // break the dense list layouts.
            textScaler: TextScaler.linear(
              media.textScaler.scale(1).clamp(0.9, 1.3),
            ),
          ),
          // Above the navigator, so the space bar reaches the player from the
          // full player screen and from a sheet as well as from the shell.
          //
          // Inside the builder rather than around the `MaterialApp`, because
          // this is the first place where `Theme.of` answers with the theme the
          // app actually resolved rather than the ambient default — which is
          // exactly what the native title bar has to be told.
          child: TitleBarBrightness(
            child: PlaybackKeys(child: child ?? const SizedBox.shrink()),
          ),
        );
      },
      home: const AppShell(),
    );
  }
}

/// The system's accent colour. Started in `main`, before the first frame.
final systemAccentProvider =
    ChangeNotifierProvider<SystemAccent>((ref) => SystemAccent());

/// The accent to draw with, or null for XPlay's own.
final accentProvider = Provider<Color?>((ref) {
  final follow =
      ref.watch(settingsProvider.select((s) => s.followSystemAccent));
  return follow ? ref.watch(systemAccentProvider).value : null;
});

/// The stored theme preference, as Flutter's own enum.
final themeModeProvider = Provider<ThemeMode>((ref) {
  return switch (ref.watch(settingsProvider).themeMode) {
    AppThemeMode.system => ThemeMode.system,
    AppThemeMode.light => ThemeMode.light,
    AppThemeMode.dark => ThemeMode.dark,
  };
});
