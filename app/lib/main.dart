import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit/media_kit.dart';
import 'package:window_manager/window_manager.dart';
import 'package:xplay_core/xplay_core.dart';

import 'app.dart';
import 'app_services.dart';
import 'core/app_log.dart';
import 'core/theme.dart';
import 'playback/android_media_controls.dart';
import 'providers.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Route framework errors into the same log the diagnostics screen shows.
  FlutterError.onError = (details) {
    log.error(
      'flutter',
      details.exceptionAsString(),
      details.exception,
      details.stack,
    );
    FlutterError.presentError(details);
  };

  MediaKit.ensureInitialized();

  if (!kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
    await _configureDesktopWindow();
  }

  try {
    // Android's media session must exist before the app starts, so it is
    // created here and handed to the service container.
    final androidControls = !kIsWeb && Platform.isAndroid
        ? await initialiseAndroidMediaControls()
        : null;

    final services =
        await AppServices.boot(platformMediaControls: androidControls);
    runApp(
      ProviderScope(
        overrides: [servicesProvider.overrideWithValue(services)],
        child: const XPlayApp(),
      ),
    );
  } on XPlayFailure catch (failure, stackTrace) {
    log.error('boot', failure.toLogString(), failure.cause, stackTrace);
    runApp(_StartupErrorApp(failure: failure));
  } catch (error, stackTrace) {
    log.error('boot', 'unexpected startup failure', error, stackTrace);
    runApp(
      _StartupErrorApp(
        failure: UnexpectedFailure(
          context: 'start XPlay',
          cause: error,
          stackTrace: stackTrace,
        ),
      ),
    );
  }
}

Future<void> _configureDesktopWindow() async {
  await windowManager.ensureInitialized();
  // The window exists before any settings are read, so the first paint uses
  // the OS preference. A white flash on a dark desktop is exactly the kind of
  // thing this avoids.
  final startupPalette =
      PlatformDispatcher.instance.platformBrightness == Brightness.light
          ? XPalette.light
          : XPalette.dark;
  final options = WindowOptions(
    size: const Size(1180, 760),
    minimumSize: const Size(420, 480),
    center: true,
    backgroundColor: startupPalette.background,
    titleBarStyle: TitleBarStyle.normal,
    title: 'XPlay',
  );
  await windowManager.waitUntilReadyToShow(options, () async {
    await windowManager.show();
    await windowManager.focus();
  });
}

/// Shown when the app cannot start at all.
///
/// Startup failures are the worst place to show a stack trace: the user has no
/// app to fall back to. This renders the failure's plain-language message and
/// its hint, and nothing else.
class _StartupErrorApp extends StatelessWidget {
  const _StartupErrorApp({required this.failure});

  final XPlayFailure failure;

  @override
  Widget build(BuildContext context) => MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: XTheme.light(),
        darkTheme: XTheme.dark(),
        themeMode: ThemeMode.system,
        themeAnimationDuration: Duration.zero,
        home: Scaffold(
          body: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: Padding(
                padding: const EdgeInsets.all(XSpace.xxl),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.error_outline,
                      color: context.colors.error,
                      size: 32,
                    ),
                    const SizedBox(height: XSpace.lg),
                    Text(
                      'XPlay could not start',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                    const SizedBox(height: XSpace.md),
                    Text(
                      failure.message,
                      style: Theme.of(context).textTheme.bodyLarge,
                    ),
                    if (failure.hint != null) ...[
                      const SizedBox(height: XSpace.sm),
                      Text(
                        failure.hint!,
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                    ],
                    const SizedBox(height: XSpace.xl),
                    Text(
                      'Error code: ${failure.code}',
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
}
