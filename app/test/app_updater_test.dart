import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:xplay/features/settings/settings_screen.dart';
import 'package:xplay/providers.dart';
import 'package:xplay/update/app_updater.dart';

import 'support/env.dart';
import 'support/pump.dart';

/// Updating from a release on GitHub, up to handing over to the new copy. The
/// swap itself is the runner's, in `windows/runner/updater.cpp`.
void main() {
  late Directory root;
  late List<(String, List<String>)> launched;

  setUp(() {
    root = Directory.systemTemp.createTempSync('xplay_update_');
    Directory(p.join(root.path, 'app')).createSync();
    launched = [];
  });
  tearDown(() => root.deleteSync(recursive: true));

  List<int> releaseZip({bool complete = true}) {
    final archive = Archive();
    for (final name in [
      'xplay.exe',
      'flutter_windows.dll',
      if (complete) 'data/app.so',
      'extension/manifest.json',
    ]) {
      archive.addFile(ArchiveFile.string(name, 'new $name'));
    }
    return ZipEncoder().encode(archive);
  }

  /// An updater for [current], looking at a GitHub whose latest is [latest].
  AppUpdater updater(
    String current, {
    String latest = '0.3.0',
    List<int>? zip,
    String? digest,
  }) {
    final bytes = zip ?? releaseZip();
    return AppUpdater(
      currentVersion: current,
      installDir: p.join(root.path, 'app'),
      workDir: p.join(root.path, 'updates'),
      launch: (exe, args) async => launched.add((exe, args)),
      client: MockClient((request) async {
        if (request.url.host == 'api.github.com') {
          return http.Response(
            jsonEncode({
              'tag_name': 'v$latest',
              'assets': [
                {
                  'name': 'XPlay-v$latest-extension.zip',
                  'browser_download_url': 'https://github.com/wrong',
                },
                {
                  'name': 'XPlay-v$latest-windows.zip',
                  'browser_download_url': 'https://github.com/right',
                  'size': bytes.length,
                  'digest': digest ?? 'sha256:${sha256.convert(bytes)}',
                },
              ],
            }),
            200,
          );
        }
        expect(request.url.path, '/right');
        return http.Response.bytes(bytes, 200);
      }),
    );
  }

  test('versions compare as numbers', () {
    expect(AppUpdater.compareVersions('0.10.0', 'v0.9.9'), greaterThan(0));
    expect(AppUpdater.compareVersions('0.2.0', '0.2.0'), 0);
    expect(AppUpdater.compareVersions('0.2', '0.2.1'), lessThan(0));
  });

  test('a newer release is unpacked and installed at the next start', () async {
    final first = updater('0.2.0');
    await first.check();
    expect(first.stage, UpdateStage.ready);
    expect(first.newVersion, '0.3.0');

    expect(await updater('0.2.0').installPending(), isTrue);
    final (exe, args) = launched.single;
    expect(File(exe).readAsStringSync(), 'new xplay.exe');
    expect(args, ['--apply-update', p.join(root.path, 'app'), '$pid']);
  });

  test('nothing happens when up to date, or ahead', () async {
    for (final version in ['0.3.0', '0.4.0']) {
      final current = updater(version);
      await current.check();
      expect(current.stage, UpdateStage.idle);
      expect(await current.installPending(), isFalse);
    }
    expect(launched, isEmpty);
  });

  test('a file that is not the one GitHub describes is never installed',
      () async {
    for (final broken in [
      updater('0.2.0', digest: 'sha256:${'0' * 64}'),
      updater('0.2.0', digest: ''),
      updater('0.2.0', zip: releaseZip(complete: false)),
    ]) {
      await broken.check();
      expect(broken.stage, UpdateStage.failed);
      expect(broken.error, contains('0.3.0'));
      expect(await updater('0.2.0').installPending(), isFalse);
    }
    expect(launched, isEmpty);
  });

  test('an installation that failed is not tried at every start', () async {
    await updater('0.2.0').check();
    expect(await updater('0.2.0').installPending(), isTrue);

    // Started again, and still the old version.
    final again = updater('0.2.0');
    expect(await again.installPending(), isFalse);
    expect(again.stage, UpdateStage.failed);
    await again.check();
    expect(again.stage, UpdateStage.failed);
    expect(launched, hasLength(1));

    // The release after it is a fresh chance.
    final later = updater('0.2.0', latest: '0.3.1');
    await later.check();
    expect(later.stage, UpdateStage.ready);
  });

  group('on screen', () {
    setUpTestEnv();

    testWidgets('a waiting update is offered in the sidebar and the settings',
        (tester) async {
      final ready = updater('0.2.0');
      await tester.runAsync(ready.check);
      await pumpApp(
        tester,
        testEnv,
        overrides: [appUpdaterProvider.overrideWith((ref) => ready)],
      );
      expect(find.text('XPlay 0.3.0 is ready'), findsOneWidget);
      await goToSettings(tester, SettingsCategory.updates);
      expect(find.text('XPlay 0.2.0'), findsOneWidget);
      expect(find.text('Restart and update'), findsOneWidget);
    });
  });
}
