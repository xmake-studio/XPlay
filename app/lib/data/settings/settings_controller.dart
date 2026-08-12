import 'dart:async';

import 'package:flutter/foundation.dart';

import 'app_settings.dart';

/// Holds [AppSettings] in memory and writes them back to the database.
///
/// Writes are debounced because settings change on every frame of a slider
/// drag, and there is no reason to hit the disk sixty times a second.
class SettingsController extends ChangeNotifier {
  SettingsController(this._store) : _settings = _store.load();

  final SettingsStore _store;
  AppSettings _settings;
  Timer? _saveTimer;

  static const Duration _saveDelay = Duration(milliseconds: 400);

  AppSettings get value => _settings;

  /// Replaces the settings and schedules a save.
  void update(AppSettings Function(AppSettings current) change) {
    final updated = change(_settings);
    if (identical(updated, _settings)) return;
    _settings = updated;
    notifyListeners();
    _scheduleSave();
  }

  /// Saves immediately, bypassing the debounce.
  ///
  /// Used before the app closes and after security-relevant changes such as
  /// signing in, where losing the write would be worse than a stutter.
  void flush() {
    _saveTimer?.cancel();
    _saveTimer = null;
    _store.save(_settings);
  }

  void _scheduleSave() {
    _saveTimer?.cancel();
    _saveTimer = Timer(_saveDelay, () => _store.save(_settings));
  }

  bool _disposed = false;

  @override
  void dispose() {
    // Idempotent: owned by [AppServices] and also by a
    // `ChangeNotifierProvider`, either of which may tear it down first.
    if (_disposed) return;
    _disposed = true;
    flush();
    super.dispose();
  }
}
