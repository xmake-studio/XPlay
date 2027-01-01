import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/app_log.dart';

/// Gets the browser extension into a folder Chrome can load it from, and opens
/// the pages the user needs.
///
/// Chrome on Windows will not install an extension from outside its store
/// except as an unpacked folder, and only by hand: Developer mode on, "Load
/// unpacked", pick the folder. This does everything around that — puts the
/// folder somewhere that stays put, copies its path for the folder picker, and
/// opens the extensions page — so the hand part is two clicks and a paste.
///
/// The folder is a copy rather than the one shipped beside the app, because a
/// rebuild replaces that one wholesale and Chrome would lose its extension for
/// as long as the folder was gone. The copy is refreshed whenever the shipped
/// one differs; the extension notices within a minute and restarts itself.
class BrowserExtensionFiles {
  static const String _tag = 'extension';

  /// The folder Chrome is pointed at.
  static Future<Directory> installedFolder() async =>
      Directory(p.join((await getApplicationSupportDirectory()).path, 'browser-extension'));

  /// The extension as shipped: beside the executable in a release build, or
  /// in the repository for a development run.
  static Directory? bundled() {
    final exe = File(Platform.resolvedExecutable).parent;
    final beside = Directory(p.join(exe.path, 'extension'));
    if (_isExtension(beside)) return beside;
    var dir = exe;
    for (var i = 0; i < 8; i++) {
      final candidate = Directory(p.join(dir.path, 'extension'));
      if (_isExtension(candidate)) return candidate;
      if (dir.parent.path == dir.path) break;
      dir = dir.parent;
    }
    return null;
  }

  static bool _isExtension(Directory dir) {
    final manifest = File(p.join(dir.path, 'manifest.json'));
    return manifest.existsSync() &&
        manifest.readAsStringSync().contains('"Save to XPlay"');
  }

  /// Copies the shipped extension into [installedFolder] and returns it.
  ///
  /// Throws a [FileSystemException] when there is nothing shipped to copy.
  static Future<Directory> install() async {
    final source = bundled();
    if (source == null) {
      throw const FileSystemException(
        'The extension files are missing from this copy of XPlay.',
      );
    }
    final target = await installedFolder();
    await _copy(source, target);
    log.info(_tag, 'extension copied to ${target.path}');
    return target;
  }

  /// Brings an installed copy up to date with the shipped one. Cheap, and
  /// safe to run on every launch: it does nothing until the user has
  /// installed the extension once, and nothing when the files already match.
  static Future<void> refresh() async {
    try {
      final target = await installedFolder();
      final source = bundled();
      if (source == null || !target.existsSync()) return;
      final shipped = File(p.join(source.path, 'manifest.json')).readAsStringSync();
      final held = File(p.join(target.path, 'manifest.json'));
      if (held.existsSync() && held.readAsStringSync() == shipped &&
          !_newerThan(source, target)) {
        return;
      }
      await _copy(source, target);
      log.info(_tag, 'extension files refreshed');
    } on Object catch (error) {
      log.warn(_tag, 'could not refresh the extension files', error);
    }
  }

  static bool _newerThan(Directory source, Directory target) {
    for (final entity in source.listSync(recursive: true)) {
      if (entity is! File) continue;
      final relative = p.relative(entity.path, from: source.path);
      final copy = File(p.join(target.path, relative));
      if (!copy.existsSync() ||
          copy.lengthSync() != entity.lengthSync() ||
          entity.lastModifiedSync().isAfter(copy.lastModifiedSync())) {
        return true;
      }
    }
    return false;
  }

  static Future<void> _copy(Directory source, Directory target) async {
    await target.create(recursive: true);
    // The manifest last: the extension restarts itself when it sees a new
    // version there, and everything else has to be in place by then.
    bool isManifest(FileSystemEntity entity) =>
        p.basename(entity.path) == 'manifest.json';
    final entries = source.listSync(recursive: true);
    for (final entity in [
      ...entries.where((entity) => !isManifest(entity)),
      ...entries.where(isManifest),
    ]) {
      final relative = p.relative(entity.path, from: source.path);
      // The development notes and the check script are not part of what the
      // browser needs.
      if (relative == 'smoke.mjs' || relative == 'README.md') continue;
      final destination = p.join(target.path, relative);
      if (entity is Directory) {
        await Directory(destination).create(recursive: true);
      } else if (entity is File) {
        await File(destination).parent.create(recursive: true);
        await entity.copy(destination);
      }
    }
  }

  /// Opens the browser's extensions page. Chrome first, then Edge. Returns the
  /// browser it opened, or null when it found none.
  static Future<String?> openExtensionsPage() async {
    if (!Platform.isWindows) return null;
    final env = Platform.environment;
    final roots = [
      env['ProgramFiles'],
      env['ProgramFiles(x86)'],
      env['LOCALAPPDATA'],
    ].whereType<String>();
    final browsers = [
      ('Chrome', r'Google\Chrome\Application\chrome.exe', 'chrome://extensions/'),
      ('Edge', r'Microsoft\Edge\Application\msedge.exe', 'edge://extensions/'),
      ('Brave', r'BraveSoftware\Brave-Browser\Application\brave.exe', 'brave://extensions/'),
    ];
    for (final (name, relative, page) in browsers) {
      for (final root in roots) {
        final exe = File(p.join(root, relative));
        if (!exe.existsSync()) continue;
        try {
          await Process.start(exe.path, [page], mode: ProcessStartMode.detached);
          return name;
        } on ProcessException catch (error) {
          log.warn(_tag, 'could not open $name', error);
        }
      }
    }
    return null;
  }

  /// Shows [folder] in Explorer.
  static Future<void> reveal(Directory folder) async {
    if (!Platform.isWindows) return;
    await Process.start('explorer.exe', [folder.path], mode: ProcessStartMode.detached);
  }
}
