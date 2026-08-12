import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/app_log.dart';

/// Keeps the native window frame in step with the app's own theme.
///
/// Windows paints the title bar from a per-window flag, and by default the
/// runner sets that flag once at startup from the OS preference. XPlay's theme
/// is not the OS preference — *Settings → Appearance* can override it, and even
/// "Match system" is only resolved once Flutter has read the platform
/// brightness — so the frame and the content disagreed: a white window under a
/// black title bar on a light desktop, and the reverse on a dark one.
///
/// Only Windows has anything to do here. Android has no window frame, and the
/// status bar is already handled by the app bar's overlay style.
class WindowChrome {
  const WindowChrome({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel(channelName);

  final MethodChannel _channel;

  static const String channelName = 'xplay/window';

  static const String _tag = 'window';

  /// Whether this platform has a frame worth theming.
  static bool get isSupported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

  /// Tells the frame which brightness the app settled on.
  ///
  /// Failures are logged and swallowed: a title bar of the wrong colour is a
  /// blemish, and it must never be the reason a theme change throws.
  Future<void> setBrightness(Brightness brightness) async {
    if (!isSupported) return;
    try {
      await _channel.invokeMethod<void>(
        'setTitleBarDark',
        brightness == Brightness.dark,
      );
    } on PlatformException catch (error) {
      log.debug(_tag, 'title bar brightness not applied: ${error.code}');
    } on MissingPluginException {
      // A build of the runner from before this channel existed.
      log.debug(_tag, 'title bar channel unavailable');
    }
  }
}

/// The instance the app uses. Replaceable in a test.
@visibleForTesting
WindowChrome windowChrome = const WindowChrome();

/// Pushes the resolved theme brightness down to the native frame.
///
/// A widget rather than a call in `build`, so it sees exactly the brightness
/// the tree below it is rendering with — including "match system" once Flutter
/// has resolved it — and pushes again whenever that changes, which is what
/// makes both the settings screen and an OS theme switch reach the title bar.
class TitleBarBrightness extends StatefulWidget {
  const TitleBarBrightness({required this.child, super.key});

  final Widget child;

  @override
  State<TitleBarBrightness> createState() => _TitleBarBrightnessState();
}

class _TitleBarBrightnessState extends State<TitleBarBrightness> {
  Brightness? _applied;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final brightness = Theme.of(context).brightness;
    if (brightness == _applied) return;
    _applied = brightness;
    unawaited(windowChrome.setBrightness(brightness));
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
