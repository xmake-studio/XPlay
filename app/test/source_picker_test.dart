import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/core/theme.dart';
import 'package:xplay/features/downloads/source_picker_sheet.dart';
import 'package:xplay/providers.dart';
import 'package:xplay/sources/source_models.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';
import 'support/pump.dart';

/// The sheet the download queue falls back to when it will not choose a
/// recording by itself.
void main() {
  setUpTestEnv();

  SourceTrack upload({
    required String id,
    String title = 'A Song With A Name Long Enough To Need Its Column',
    String artist = 'An Artist',
    Duration duration = const Duration(minutes: 3),
  }) =>
      SourceTrack(
        ref: SourceRef(provider: 'youtube', id: id),
        title: title,
        artist: artist,
        duration: duration,
        uploaderName: 'Some Channel',
      );

  /// Opens the picker over a real app-themed page, the way the library and the
  /// downloads screen both do.
  Future<void> openPicker(
    WidgetTester tester,
    TestEnv env,
    Track track, {
    Size size = const Size(1280, 900),
  }) async {
    tester.view
      ..physicalSize = size
      ..devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    stillPlayingBars();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [servicesProvider.overrideWithValue(env.services)],
        child: MaterialApp(
          theme: XTheme.dark(),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showSourcePicker(context, track),
                child: const Text('pick'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('pick'));
    await tester.pumpAndSettle();
  }

  testWidgets('the title column gets the room it needs on a wide window',
      (tester) async {
    // The regression this exists for: Material caps a modal sheet at 640
    // logical pixels however large the window is, while the layout decision
    // was made from the *window's* width. Every candidate rendered as
    // "A Song With A..." in about eighty pixels, which is no way to tell two
    // uploads apart.
    final env = testEnv;
    final track = env.addTrack(title: 'A Song', artist: 'An Artist');
    env.audio.searchResults = [upload(id: 'wide1111111')];

    await openPicker(tester, env, track);

    expect(find.text('TITLE'), findsOneWidget, reason: 'the table is drawn');
    final title = tester.getSize(
      find.text('A Song With A Name Long Enough To Need Its Column').first,
    );
    expect(title.width, greaterThan(200));
  });

  testWidgets('a narrow window stacks the row instead of squeezing it',
      (tester) async {
    final env = testEnv;
    final track = env.addTrack(title: 'A Song', artist: 'An Artist');
    env.audio.searchResults = [upload(id: 'narrow11111')];

    await openPicker(tester, env, track, size: const Size(420, 900));

    expect(find.text('TITLE'), findsNothing);
  });

  testWidgets('a source that refused a search says so above the list',
      (tester) async {
    final env = testEnv;
    final track = env.addTrack(title: 'A Song', artist: 'An Artist');
    env.audio.searchFailureQueue.add(const RateLimitFailure(service: 'YouTube'));
    env.audio.searchResults = [upload(id: 'partial1111')];

    await openPicker(tester, env, track);

    expect(
      find.textContaining('refused one of the searches'),
      findsOneWidget,
      reason: 'a half-searched list must not look like a whole one',
    );
  });

  testWidgets('nothing is said when every search answered', (tester) async {
    final env = testEnv;
    final track = env.addTrack(title: 'A Song', artist: 'An Artist');
    env.audio.searchResults = [upload(id: 'complete111')];

    await openPicker(tester, env, track);

    expect(find.textContaining('refused one of the searches'), findsNothing);
  });
}
