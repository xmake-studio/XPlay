import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'app_log.dart';

/// The accent colour the user picked in Windows, kept current.
///
/// Null wherever the system has none to offer, which leaves XPlay's own.
class SystemAccent extends ValueNotifier<Color?> {
  SystemAccent({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel(channelName),
        super(null);

  final MethodChannel _channel;

  static const String channelName = 'xplay/accent';

  /// Whether this platform has an accent to follow.
  static bool get isSupported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

  /// Reads the colour and listens for changes to it.
  ///
  /// Called before the first frame, so the app does not open in one colour and
  /// turn into another. Never throws: the worst case is the usual orange.
  Future<void> start() async {
    if (!isSupported) return;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'changed') _take(call.arguments);
    });
    try {
      _take(
        await _channel
            .invokeMethod<Object?>('read')
            .timeout(const Duration(seconds: 1)),
      );
    } on Object catch (error) {
      log.debug('theme', 'no system accent: $error');
    }
  }

  void _take(Object? argb) => value = argb is int ? Color(argb) : null;
}
