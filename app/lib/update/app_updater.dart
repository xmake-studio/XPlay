import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/app_log.dart';

enum UpdateStage {
  /// This copy cannot update itself: another platform, or a development build.
  unavailable,
  idle,
  checking,
  downloading,

  /// Unpacked and checked; installs on the next start.
  ready,
  failed,
}

/// Keeps a Windows install up to date with the releases on GitHub.
///
/// A new release is downloaded and unpacked beside the library while XPlay
/// runs, and takes effect at the next start — or at once, from the button. A
/// running program cannot replace its own files, so the *new* copy does it:
/// it is started with `--apply-update`, waits for this one to exit, moves the
/// old files aside, puts itself in their place and starts from there. If
/// anything fails it puts the old files back. See `windows/runner/updater.cpp`.
///
/// What is trusted is GitHub: the address is fixed, the connection is HTTPS,
/// and the file has to match the SHA-256 GitHub publishes for it.
class AppUpdater extends ChangeNotifier {
  AppUpdater({
    required this.currentVersion,
    required this.installDir,
    required this.workDir,
    http.Client? client,
    Future<void> Function(String exe, List<String> args)? launch,
  })  : _client = client ?? http.Client(),
        _launch = launch ?? _startDetached,
        _stage = UpdateStage.idle;

  /// A copy that never updates, which is what everything but an installed
  /// Windows release gets.
  AppUpdater.unavailable({this.currentVersion = ''})
      : installDir = '',
        workDir = '',
        _client = http.Client(),
        _launch = _startDetached,
        _stage = UpdateStage.unavailable;

  static const String _tag = 'update';
  static const String releasesPage =
      'https://github.com/xmake-studio/XPlay/releases/latest';
  static final Uri _latest = Uri.parse(
    'https://api.github.com/repos/xmake-studio/XPlay/releases/latest',
  );

  final String currentVersion;

  /// The folder `xplay.exe` runs from.
  final String installDir;

  /// Where a release is downloaded and unpacked.
  final String workDir;

  final http.Client _client;
  final Future<void> Function(String exe, List<String> args) _launch;

  UpdateStage _stage;
  UpdateStage get stage => _stage;

  /// The newer version found, whatever has become of it.
  String? get newVersion => _newVersion;
  String? _newVersion;

  /// How much of it has arrived, 0 to 1.
  double get progress => _progress;
  double _progress = 0;

  String? get error => _error;
  String? _error;

  DateTime? get checkedAt => _checkedAt;
  DateTime? _checkedAt;

  Timer? _timer;
  bool _disposed = false;

  /// The updater for the running program.
  static Future<AppUpdater> forThisApp() async {
    if (kIsWeb || !Platform.isWindows) return AppUpdater.unavailable();
    final version = await _ownVersion();
    final exe = File(Platform.resolvedExecutable);
    final isInstalled = kReleaseMode &&
        version.isNotEmpty &&
        !p.split(exe.path.toLowerCase()).contains('runner');
    if (!isInstalled) return AppUpdater.unavailable(currentVersion: version);
    return AppUpdater(
      currentVersion: version,
      installDir: exe.parent.path,
      workDir: p.join((await getApplicationSupportDirectory()).path, 'updates'),
    );
  }

  /// What the build stamped into the executable, without the build number.
  static Future<String> _ownVersion() async {
    try {
      final full = await const MethodChannel('xplay/update')
          .invokeMethod<String>('version');
      return (full ?? '').split('+').first;
    } on Object catch (error) {
      log.debug(_tag, 'no version: $error');
      return '';
    }
  }

  static Future<void> _startDetached(String exe, List<String> args) async {
    await Process.start(exe, args, mode: ProcessStartMode.detached);
  }

  /// Compares `1.10.0` with `1.9.2` as numbers.
  static int compareVersions(String a, String b) {
    List<int> parts(String version) => [
          for (final part in version.replaceFirst('v', '').split('.'))
            int.tryParse(part) ?? 0,
        ];
    final left = parts(a);
    final right = parts(b);
    for (var i = 0; i < 3; i++) {
      final l = i < left.length ? left[i] : 0;
      final r = i < right.length ? right[i] : 0;
      if (l != r) return l.compareTo(r);
    }
    return 0;
  }

  File get _readyFile => File(p.join(workDir, 'ready.json'));

  /// Names a version whose installation was started. Still being the old
  /// version with this on disk means it failed, and trying it again at every
  /// start would leave an app that never opens.
  File get _triedFile => File(p.join(workDir, 'tried.json'));

  String? _versionIn(File file) {
    try {
      return (jsonDecode(file.readAsStringSync()) as Map)['version'] as String?;
    } on Object {
      return null;
    }
  }

  // --------------------------------------------------------------- at startup

  /// Installs an update that was waiting for this start. True means the new
  /// copy is taking over and this one has to exit now.
  Future<bool> installPending() async {
    if (_stage == UpdateStage.unavailable) return false;
    final ready = _versionIn(_readyFile);
    if (ready != null && compareVersions(ready, currentVersion) > 0) {
      return install();
    }
    final tried = _versionIn(_triedFile);
    if (tried != null && compareVersions(tried, currentVersion) > 0) {
      _newVersion = tried;
      _fail('XPlay $tried could not be installed. Download it by hand.');
      return false;
    }
    // Up to date. What is left of the update can go, as soon as the copy that
    // installed it has exited.
    unawaited(Future<void>.delayed(const Duration(seconds: 10), _clean));
    return false;
  }

  /// Hands over to the unpacked copy. The caller exits when this is true.
  Future<bool> install() async {
    final version = _versionIn(_readyFile);
    final exe = p.join(workDir, 'new', 'xplay.exe');
    if (version == null || !File(exe).existsSync()) return false;
    try {
      await _readyFile.rename(_triedFile.path);
      await _launch(exe, ['--apply-update', installDir, '$pid']);
      log.info(_tag, 'handing over to $version');
      return true;
    } on Object catch (error) {
      log.warn(_tag, 'could not start the update', error);
      _newVersion = version;
      _fail('XPlay $version could not be installed.');
      return false;
    }
  }

  Future<void> _clean() async {
    try {
      final dir = Directory(workDir);
      if (_stage == UpdateStage.idle && dir.existsSync()) {
        await dir.delete(recursive: true);
      }
    } on FileSystemException catch (error) {
      log.debug(_tag, 'leftovers stay for now: $error');
    }
  }

  // ----------------------------------------------------------------- checking

  /// Checks shortly after a start and every few hours from then on.
  void schedule({
    Duration first = const Duration(seconds: 20),
    Duration every = const Duration(hours: 6),
  }) {
    if (_stage == UpdateStage.unavailable) return;
    _timer?.cancel();
    _timer = Timer(first, () {
      unawaited(check());
      _timer = Timer.periodic(every, (_) => unawaited(check()));
    });
  }

  void unschedule() {
    _timer?.cancel();
    _timer = null;
  }

  /// Looks for a newer release, and downloads it if there is one.
  Future<void> check() async {
    if (const {
      UpdateStage.unavailable,
      UpdateStage.checking,
      UpdateStage.downloading,
      UpdateStage.ready,
    }.contains(_stage)) {
      return;
    }
    _error = null;
    _set(UpdateStage.checking);
    try {
      final response = await _client.get(_latest, headers: const {
        'Accept': 'application/vnd.github+json',
        'User-Agent': 'XPlay',
      }).timeout(const Duration(seconds: 20));
      if (response.statusCode != 200) {
        throw HttpException('GitHub answered ${response.statusCode}');
      }
      _checkedAt = DateTime.now();
      final release = jsonDecode(response.body) as Map<String, Object?>;
      final version = (release['tag_name'] as String).replaceFirst('v', '');
      if (compareVersions(version, currentVersion) <= 0) {
        _newVersion = null;
        _set(UpdateStage.idle);
        return;
      }
      _newVersion = version;
      if (_versionIn(_triedFile) == version) {
        _fail('XPlay $version could not be installed. Download it by hand.');
        return;
      }
      await _download(release, version);
    } on Object catch (error) {
      log.info(_tag, 'update check failed: $error');
      _fail(
        _newVersion == null
            ? 'Could not check for updates.'
            : 'Could not download XPlay $_newVersion.',
      );
    }
  }

  Future<void> _download(Map<String, Object?> release, String version) async {
    final asset = (release['assets'] as List<Object?>)
        .cast<Map<String, Object?>>()
        .where((asset) => '${asset['name']}'.endsWith('-windows.zip'))
        .first;
    final digest = '${asset['digest'] ?? ''}';
    if (!digest.startsWith('sha256:')) {
      throw const FormatException('the release has no checksum');
    }
    _checkWritable();

    log.info(_tag, 'downloading $version');
    _progress = 0;
    _set(UpdateStage.downloading);
    final dir = Directory(workDir);
    if (dir.existsSync()) await dir.delete(recursive: true);
    await dir.create(recursive: true);

    final zip = File(p.join(workDir, 'update.zip'));
    final response = await _client.send(
      http.Request('GET', Uri.parse('${asset['browser_download_url']}'))
        ..headers['User-Agent'] = 'XPlay',
    );
    if (response.statusCode != 200) {
      throw HttpException('the download answered ${response.statusCode}');
    }
    final total = (asset['size'] as num?)?.toInt() ?? 0;
    var received = 0;
    var shown = 0;
    final sink = zip.openWrite();
    try {
      await for (final chunk
          in response.stream.timeout(const Duration(minutes: 1))) {
        received += chunk.length;
        sink.add(chunk);
        final percent = total > 0 ? received * 100 ~/ total : 0;
        if (percent != shown) {
          shown = percent;
          _progress = percent / 100;
          _notify();
        }
      }
    } finally {
      await sink.close();
    }

    final unpacked = p.join(workDir, 'new');
    await _unpack(zip.path, unpacked, digest.substring('sha256:'.length));
    await zip.delete();
    for (final needed in ['xplay.exe', 'flutter_windows.dll', r'data\app.so']) {
      if (!File(p.join(unpacked, needed)).existsSync()) {
        throw FormatException('the release has no $needed');
      }
    }
    await _readyFile.writeAsString(jsonEncode({'version': version}));
    log.info(_tag, '$version is ready to install');
    _set(UpdateStage.ready);
  }

  /// Off the UI isolate: hashing and inflating sixty megabytes is seconds of
  /// work.
  static Future<void> _unpack(String zip, String into, String expected) =>
      Isolate.run(() async {
        final actual = await sha256.bind(File(zip).openRead()).first;
        if ('$actual' != expected.toLowerCase()) {
          throw const FormatException('the download does not match its checksum');
        }
        await extractFileToDisk(zip, into);
      });

  /// Throws when XPlay may not write where it is installed, which is better
  /// known before sixty megabytes than after.
  void _checkWritable() {
    final probe = File(p.join(installDir, '.xplay-write-test'));
    probe
      ..writeAsStringSync('')
      ..deleteSync();
  }

  void _fail(String message) {
    _error = message;
    _set(UpdateStage.failed);
  }

  void _set(UpdateStage stage) {
    _stage = stage;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    unschedule();
    _client.close();
    super.dispose();
  }
}
