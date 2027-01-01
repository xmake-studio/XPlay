import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/core/theme.dart';
import 'package:xplay/domain/download_job.dart';
import 'package:xplay/features/library/library_screen.dart';
import 'package:xplay/features/player/player_bar.dart';
import 'package:xplay/features/settings/settings_screen.dart';
import 'package:xplay/ui/playback_icons.dart';
import 'package:xplay/ui/shell.dart';
import 'package:xplay/ui/widgets/track_row.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';
import 'support/pump.dart';

/// Screen-level tests, driven the way a person drives the app: tap a row, type
/// in the search box, pick a menu item.
void main() {
  group('the library screen', () {
    setUpTestEnv();

    testWidgets('lists what is in the library, with a count and a total',
        (tester) async {
      final env = testEnv;
      env.addTrack(
        title: 'Nightcall',
        artist: 'Kavinsky',
        duration: const Duration(minutes: 4, seconds: 18),
        downloaded: true,
      );
      env.addTrack(
        title: 'Roadgame',
        artist: 'Kavinsky',
        duration: const Duration(minutes: 3, seconds: 42),
        downloaded: true,
      );

      await pumpApp(tester, env);

      expect(find.text('Nightcall'), findsOneWidget);
      expect(find.text('Roadgame'), findsOneWidget);
      expect(find.textContaining('2 tracks'), findsOneWidget);
    });

    testWidgets('an empty library explains what to do next', (tester) async {
      await pumpApp(tester, testEnv);
      expect(find.text('Your library is empty'), findsOneWidget);
    });

    testWidgets('tapping a row starts it playing', (tester) async {
      final env = testEnv;
      env.addTrack(title: 'Nightcall', downloaded: true);

      await pumpApp(tester, env);
      await tester.tap(find.byType(TrackRow));
      await tester.pump();

      expect(env.player.currentTrack?.title, 'Nightcall');
      expect(env.engine.playCalls, 1);
    });

    testWidgets('starring a track sticks', (tester) async {
      final env = testEnv;
      final track = env.addTrack(title: 'Nightcall', downloaded: true);

      await pumpApp(tester, env);
      await tester.tap(find.byTooltip('Like').first);
      await tester.pump();

      expect(env.library.track(track.id)!.favorite, isTrue);
      expect(find.byTooltip('Unlike'), findsWidgets);
    });

    testWidgets('searching narrows the list', (tester) async {
      final env = testEnv;
      env.addTrack(title: 'Nightcall', artist: 'Kavinsky', downloaded: true);
      env.addTrack(title: 'Windowlicker', artist: 'Aphex Twin', downloaded: true);

      await pumpApp(tester, env);
      await tester.enterText(find.byType(TextField).first, 'night');
      await tester.pump();

      expect(find.text('Nightcall'), findsOneWidget);
      expect(find.text('Windowlicker'), findsNothing);
    });

    testWidgets('changing the sort keeps the search you already typed',
        (tester) async {
      // The regression: the sort menu wrote to settings, settings rebuilt the
      // query provider, and the query provider reset itself to a blank filter.
      final env = testEnv;
      env.addTrack(title: 'Nightcall', artist: 'Kavinsky', downloaded: true);
      env.addTrack(title: 'Nightlife', artist: 'Someone', downloaded: true);
      env.addTrack(title: 'Windowlicker', artist: 'Aphex Twin', downloaded: true);

      await pumpApp(tester, env);
      await tester.enterText(find.byType(TextField).first, 'night');
      await tester.pump();
      expect(find.byType(TrackRow), findsNWidgets(2));

      await tester.tap(find.byTooltip('Sort'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(TrackSort.titleAsc.label).last);
      await tester.pump();

      expect(
        find.byType(TrackRow),
        findsNWidgets(2),
        reason: 'the search must survive picking a sort order',
      );
      expect(find.text('Windowlicker'), findsNothing);
    });

    testWidgets('a filter survives an unrelated settings change',
        (tester) async {
      final env = testEnv;
      env.addTrack(title: 'Downloaded one', downloaded: true);
      env.addTrack(title: 'Not downloaded');

      await pumpApp(tester, env);
      await tester.tap(find.byTooltip('Downloaded only'));
      await tester.pump();
      expect(find.byType(TrackRow), findsOneWidget);

      // Anything at all that touches settings — here, the volume.
      await env.player.setVolume(0.42);
      await tester.pump();

      expect(
        find.byType(TrackRow),
        findsOneWidget,
        reason: 'nudging the volume must not clear the library filters',
      );
    });

    testWidgets('removing a track from the row menu updates the list',
        (tester) async {
      final env = testEnv;
      env.addTrack(title: 'Doomed');
      env.addTrack(title: 'Survivor');

      await pumpApp(tester, env);
      await tester.tap(find.byTooltip('More').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remove from library'));
      await tester.pumpAndSettle();
      // Removing goes through the same confirmation as a bulk removal.
      await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
      await tester.pumpAndSettle();

      expect(find.byType(TrackRow), findsOneWidget);
      expect(env.library.stats().trackCount, 1);
    });

    testWidgets('a right-click opens the same menu as the button',
        (tester) async {
      final env = testEnv;
      env.addTrack(title: 'Doomed');

      await pumpApp(tester, env);
      await rightClick(tester, find.byType(TrackRow).first);
      await tester.pumpAndSettle();

      expect(find.text('Play next'), findsOneWidget);
      expect(find.text('Other versions'), findsOneWidget);
      expect(find.text('Find artwork and lyrics again'), findsOneWidget);
    });

    testWidgets('the shuffle button plays everything in a new order',
        (tester) async {
      final env = testEnv;
      for (var i = 0; i < 5; i++) {
        env.addTrack(title: 'Track $i', downloaded: true);
      }

      await pumpApp(tester, env);
      await tester.tap(find.widgetWithText(OutlinedButton, 'Shuffle'));
      await tester.pump();

      expect(env.player.shuffle.isOn, isTrue);
      expect(env.player.queue.length, 5);
    });
  });

  group('the downloads screen', () {
    setUpTestEnv(maxConcurrentDownloads: 1);

    testWidgets('an empty queue says so', (tester) async {
      await pumpApp(tester, testEnv);
      await goToSection(tester, AppSection.downloads);

      expect(find.text('No downloads in progress'), findsOneWidget);
    });

    testWidgets('a failed job shows why, and offers a way forward',
        (tester) async {
      final env = testEnv;
      final track = env.addTrack(title: 'Gone', artist: 'Someone');
      env.seedQueuedJob(
        track,
        state: DownloadState.failed,
        failure: const StoredFailure(
          code: 'source.unavailable',
          message: '"Gone" is no longer available at its source.',
          hint: 'It may have been deleted or made private.',
        ),
      );

      await pumpApp(tester, env);
      await goToSection(tester, AppSection.downloads);

      expect(find.text('Someone - Gone'), findsOneWidget);
      expect(find.textContaining('no longer available'), findsOneWidget);
      expect(find.textContaining('deleted or made private'), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
      // Two different exits, because they mean different things: one drops the
      // row, the other gives up on the track entirely.
      expect(find.text('Dismiss'), findsOneWidget);
      expect(find.text('Remove from library'), findsOneWidget);
    });

    testWidgets(
        'giving up on a failed download takes the track out of the library',
        (tester) async {
      final env = testEnv;
      final track = env.addTrack(title: 'Gone', artist: 'Someone');
      final playlist =
          env.library.createPlaylist(name: 'Evening', trackIds: [track.id]);
      env.seedQueuedJob(
        track,
        state: DownloadState.failed,
        failure: const StoredFailure(
          code: 'source.unavailable',
          message: '"Gone" is no longer available at its source.',
        ),
      );

      await pumpApp(tester, env);
      await goToSection(tester, AppSection.downloads);
      await tester.tap(find.text('Remove from library'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
      await tester.pumpAndSettle();

      // Gone from the queue, from the library, and from the playlist that
      // would otherwise have queued it all over again.
      expect(env.downloadDao.byTrack(track.id), isNull);
      expect(env.library.track(track.id)?.deleted, isTrue);
      expect(env.library.playlist(playlist.id)?.trackIds, isEmpty);
    });

    testWidgets('a queued job can be cancelled from the list', (tester) async {
      final env = testEnv;
      final keep = env.addTrack(title: 'Keep this one');
      final drop = env.addTrack(title: 'Changed my mind');
      env
        ..seedQueuedJob(keep)
        ..seedQueuedJob(drop);

      await pumpApp(tester, env);
      await goToSection(tester, AppSection.downloads);

      // The regression this covers: only failed rows used to offer any way
      // out, so a queued track could not be taken off the list at all.
      expect(find.byTooltip('Cancel this download'), findsNWidgets(2));
      await tester.tap(find.byTooltip('Cancel this download').last);
      await tester.pump();

      expect(env.downloadDao.byTrack(drop.id), isNull);
      expect(env.downloadDao.byTrack(keep.id), isNotNull);
      expect(find.byTooltip('Cancel this download'), findsOneWidget);
    });

    testWidgets('the pause button flips to resume', (tester) async {
      final env = testEnv;
      env.seedQueuedJob(env.addTrack(title: 'Waiting'));

      await pumpApp(tester, env);
      await goToSection(tester, AppSection.downloads);

      await tester.tap(find.byTooltip('Pause downloads'));
      await tester.pump();

      expect(find.byTooltip('Resume downloads'), findsOneWidget);
      expect(env.downloads.isPaused, isTrue);
    });

    testWidgets('a stalled job is still shown as pending work', (tester) async {
      final env = testEnv;
      env.seedQueuedJob(
        env.addTrack(title: 'Waiting behind a failure'),
      );
      env.seedQueuedJob(
        env.addTrack(title: 'Broken'),
        state: DownloadState.failed,
        failure: const StoredFailure(
          code: 'source.unavailable',
          message: 'Gone.',
        ),
      );

      await pumpApp(tester, env);
      await goToSection(tester, AppSection.downloads);

      expect(find.textContaining('1 track left'), findsOneWidget);
      expect(find.text('Retry 1 failed'), findsOneWidget);
    });
  });

  group('failures reach the user', () {
    setUpTestEnv();

    testWidgets('a playback problem appears as a message with a hint',
        (tester) async {
      final env = testEnv;
      env.downloads.pause();
      env.addTrack(title: 'Not here');

      await pumpApp(tester, env);
      await tester.tap(find.byType(TrackRow));
      await tester.pump();
      await tester.pump();

      expect(
        find.textContaining('has not been downloaded yet'),
        findsOneWidget,
      );
      expect(find.textContaining('download queue'), findsOneWidget);
    });

    testWidgets('the message names the track that was clicked', (tester) async {
      final env = testEnv;
      env.downloads.pause();
      env.addTrack(title: 'Clicked one');
      env.addTrack(title: 'Some other track');
      env.addTrack(title: 'A third track', downloaded: true);

      await pumpApp(tester, env);
      await tester.tap(find.text('Clicked one'));
      await tester.pump();
      await tester.pump();

      expect(find.textContaining('Clicked one'), findsWidgets);
      expect(
        find.textContaining('"Some other track"'),
        findsNothing,
        reason: 'the message must not be about a track the user never touched',
      );
    });

    testWidgets('a cancellation is not announced', (tester) async {
      final env = testEnv;
      await pumpApp(tester, env);

      env.player.lastFailure.value = const CancelledFailure(what: 'Something');
      await tester.pump();
      await tester.pump();

      expect(find.byType(SnackBar), findsNothing);
    });
  });

  group('the player bar', () {
    setUpTestEnv();

    testWidgets('says nothing is playing before anything is', (tester) async {
      await pumpApp(tester, testEnv);
      expect(find.text('Nothing playing'), findsOneWidget);
    });

    testWidgets('shows the track and its artist once playing', (tester) async {
      final env = testEnv;
      final track = env.addTrack(
        title: 'Nightcall',
        artist: 'Kavinsky',
        downloaded: true,
      );

      await pumpApp(tester, env);
      await env.player.playTrack(track);
      await tester.pump();

      expect(find.text('Nightcall'), findsWidgets);
      expect(find.text('Kavinsky'), findsWidgets);
      expect(find.text('Nothing playing'), findsNothing);
    });

    // The bar gives its right-hand controls a third of the window, and a
    // third of anything under about 1150 used to be less than five default
    // Material buttons and a slider need — so every window between the
    // desktop breakpoint and a wide one overflowed as soon as a track played.
    for (final width in [720.0, 800.0, 900.0, 1100.0]) {
      testWidgets('fits a ${width.toInt()}-wide window', (tester) async {
        final env = testEnv;
        final track = env.addTrack(
          title: 'Nightcall',
          artist: 'Kavinsky',
          downloaded: true,
        );

        await pumpApp(tester, env, size: Size(width, 380));
        await env.player.playTrack(track);
        await tester.pump();

        expect(tester.takeException(), isNull);
      });
    }
  });

  group('the full player and its sheets', () {
    setUpTestEnv();

    Future<void> playSomething(
      WidgetTester tester,
      TestEnv env, {
      Size size = const Size(1280, 900),
    }) async {
      final track = env.addTrack(
        title: 'Nightcall',
        artist: 'Kavinsky',
        downloaded: true,
      );
      await pumpApp(tester, env, size: size);
      await env.player.playTrack(track);
      await tester.pump();
    }

    testWidgets('tapping the player bar opens the full player',
        (tester) async {
      final env = testEnv;
      await playSomething(tester, env);

      // The library row says 'Nightcall' too; this has to be the bar.
      await tester.tap(
        find.descendant(
          of: find.byType(PlayerBar),
          matching: find.text('Nightcall'),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Now playing'), findsOneWidget);
      expect(find.byTooltip('Other versions'), findsOneWidget);
    });

    testWidgets('the effects sheet opens with the equaliser and speed',
        (tester) async {
      final env = testEnv;
      await playSomething(tester, env);

      await tester.tap(find.byTooltip('Effects'));
      await tester.pumpAndSettle();

      // Every band is offered, and the presets are reachable.
      expect(find.text('Bass boost'), findsWidgets);
      expect(find.byType(Slider), findsWidgets);
    });

    testWidgets('the effects sheet offers the reverb when the backend has one',
        (tester) async {
      final env = testEnv;
      await playSomething(tester, env);

      await tester.tap(find.byTooltip('Effects'));
      await tester.pumpAndSettle();
      await tester.dragUntilVisible(
        find.text('Reverb'),
        find.byType(SingleChildScrollView).last,
        const Offset(0, -80),
      );

      expect(find.text('Reverb'), findsOneWidget);
      expect(find.text('Cathedral'), findsOneWidget);
      expect(find.text('Slowed'), findsOneWidget);
    });

    testWidgets('a backend without a reverb says so instead of pretending',
        (tester) async {
      final env = testEnv;
      // Android's libmpv cannot convolve. A dead switch with no explanation
      // reads as a bug in the app rather than a limit of the backend.
      env.engine.supportsReverb = false;
      await playSomething(tester, env);

      await tester.tap(find.byTooltip('Effects'));
      await tester.pumpAndSettle();
      await tester.dragUntilVisible(
        find.text('Reverb'),
        find.byType(SingleChildScrollView).last,
        const Offset(0, -80),
      );

      expect(find.textContaining('cannot run a reverb'), findsOneWidget);
      expect(find.text('Cathedral'), findsNothing);
    });

    testWidgets('the other-versions sheet opens and searches', (tester) async {
      final env = testEnv;
      env.audio.searchResults = const [];
      await playSomething(tester, env);

      await tester.tap(
        find.descendant(
          of: find.byType(PlayerBar),
          matching: find.text('Nightcall'),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Other versions'));
      await tester.pumpAndSettle();

      expect(find.text(TrackVariant.instrumental.label), findsWidgets);
    });

    testWidgets('other versions is reachable from the player bar itself',
        (tester) async {
      // It used to live only behind the full player's app bar, which is two
      // navigations away from the thing it is about.
      final env = testEnv;
      env.audio.searchResults = const [];
      await playSomething(tester, env);

      await tester.tap(
        find.descendant(
          of: find.byType(PlayerBar),
          matching: find.byTooltip('Other versions'),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Other versions'), findsOneWidget);
      expect(find.text(TrackVariant.slowed.label), findsWidgets);
    });

    testWidgets('the full player shows how much a track has been listened to',
        (tester) async {
      final env = testEnv;
      final track = env.addTrack(
        title: 'Nightcall',
        artist: 'Kavinsky',
        duration: const Duration(minutes: 4),
        playCount: 3,
        downloaded: true,
      );
      await pumpApp(tester, env);
      await env.player.playTrack(track);
      await tester.pump();

      await tester.tap(
        find.descendant(
          of: find.byType(PlayerBar),
          matching: find.text('Nightcall'),
        ),
      );
      await tester.pumpAndSettle();

      // The count has been recorded since the first version and shown nowhere.
      expect(find.textContaining('3 plays'), findsOneWidget);
      expect(find.textContaining('12 min listened'), findsOneWidget);
    });

    testWidgets('a track with no cover is offered an artwork search',
        (tester) async {
      final env = testEnv;
      await playSomething(tester, env);

      await tester.tap(
        find.descendant(
          of: find.byType(PlayerBar),
          matching: find.text('Nightcall'),
        ),
      );
      await tester.pumpAndSettle();

      // The lyrics panel beside it has always offered to look again; the
      // cover, which is the bigger thing on screen, offered nothing.
      expect(find.text('Try to find artwork'), findsOneWidget);
    });

    testWidgets('a short window keeps the transport on screen', (tester) async {
      final env = testEnv;
      // The panel used to be one centred column: shrink the window and the
      // scrubber and the play button went off the bottom, unreachable.
      await playSomething(tester, env, size: const Size(1280, 380));

      await tester.tap(
        find.descendant(
          of: find.byType(PlayerBar),
          matching: find.text('Nightcall'),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      final play = find.byIcon(Icons.pause).last;
      expect(
        tester.getBottomLeft(play).dy,
        lessThanOrEqualTo(380.0),
        reason: 'the play button has fallen off the window',
      );
      await tester.tap(play);
      await tester.pump();
      expect(env.player.isPlaying, isFalse);
    });

    testWidgets('each shuffle mode has an icon of its own', (tester) async {
      final env = testEnv;
      await playSomething(tester, env);

      final icons = {
        for (final mode in ShuffleMode.values) mode.icon,
      };
      expect(
        icons,
        hasLength(ShuffleMode.values.length),
        reason: 'all four sharing Icons.shuffle told you nothing',
      );

      // The bar shows the one in force, and names it.
      expect(find.byTooltip(ShuffleMode.off.label), findsOneWidget);
      env.player.setShuffle(ShuffleMode.leastPlayed);
      await tester.pump();
      expect(find.byTooltip(ShuffleMode.leastPlayed.label), findsOneWidget);
      expect(find.byIcon(ShuffleMode.leastPlayed.icon), findsWidgets);
    });

    testWidgets('the reverb sliders label and readout fit on one line',
        (tester) async {
      final env = testEnv;
      await playSomething(tester, env);

      await tester.tap(find.byTooltip('Effects'));
      await tester.pumpAndSettle();
      await tester.dragUntilVisible(
        find.text('Pre-delay'),
        find.byType(SingleChildScrollView).last,
        const Offset(0, -80),
      );

      // "Pre-delay" is the longest of them and used to wrap onto a second line
      // inside a row sized for one, which is what made the panel look broken.
      final label = tester.renderObject<RenderBox>(find.text('Pre-delay'));
      expect(
        label.size.height,
        lessThan(24),
        reason: 'a wrapped label would be two lines tall',
      );
    });
  });

  group('the shell adapts to the window', () {
    setUpTestEnv();

    testWidgets('a wide window uses the side rail', (tester) async {
      await pumpApp(tester, testEnv, size: const Size(1280, 900));
      expect(find.byKey(AppShell.railHandleKey), findsOneWidget);
    });

    testWidgets('the rail can be dragged, and stays where it is put',
        (tester) async {
      final env = testEnv;
      await pumpApp(tester, env, size: const Size(1280, 900));

      final before = env.settings.value.railWidth;
      await tester.drag(find.byKey(AppShell.railHandleKey), const Offset(60, 0));
      await tester.pump();

      // Less the slop the gesture recogniser eats before it decides this is a
      // drag at all, which is real: the first few pixels of any drag move
      // nothing, here and everywhere else.
      expect(
        env.settings.value.railWidth,
        closeTo(before + 60 - kDragSlopDefault, 1),
      );

      // And back to the default on a double-click, which is the way out of a
      // rail dragged somewhere unusable.
      await tester.tap(find.byKey(AppShell.railHandleKey));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.byKey(AppShell.railHandleKey));
      await tester.pump(const Duration(milliseconds: 50));
      expect(env.settings.value.railWidth, XSpace.railWidth);

      // Past the settings debounce, so the pending write is not left running
      // after the tree is torn down.
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('the rail cannot be dragged past its bounds', (tester) async {
      final env = testEnv;
      await pumpApp(tester, env, size: const Size(1280, 900));

      await tester.drag(
        find.byKey(AppShell.railHandleKey),
        const Offset(-9999, 0),
      );
      await tester.pump();
      expect(env.settings.value.railWidth, XSpace.minRailWidth);

      await tester.drag(
        find.byKey(AppShell.railHandleKey),
        const Offset(9999, 0),
      );
      await tester.pump();
      expect(env.settings.value.railWidth, XSpace.maxRailWidth);

      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('a narrow window uses the bottom bar', (tester) async {
      await pumpApp(tester, testEnv, size: const Size(420, 900));
      expect(find.byKey(AppShell.railHandleKey), findsNothing);
      // Every destination is still reachable.
      for (final section in AppSection.values) {
        expect(find.text(section.label), findsWidgets, reason: section.label);
      }
    });

    testWidgets('switching sections keeps the others alive', (tester) async {
      final env = testEnv;
      env.addTrack(title: 'Nightcall', downloaded: true);

      await pumpApp(tester, env);
      await goToSection(tester, AppSection.settings);
      expect(find.text('Settings'), findsWidgets);

      await goToSection(tester, AppSection.library);
      expect(find.text('Nightcall'), findsOneWidget);
      expect(find.byType(LibraryScreen), findsOneWidget);
    });
  });

  group('the keyboard', () {
    setUpTestEnv();

    testWidgets('space plays and pauses', (tester) async {
      final env = testEnv;
      final track = env.addTrack(title: 'Nightcall', downloaded: true);

      await pumpApp(tester, env);
      await env.player.playTrack(track);
      await tester.pump();
      expect(env.player.isPlaying, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(env.player.isPlaying, isFalse);

      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(env.player.isPlaying, isTrue);
    });

    testWidgets('space works on the full player too', (tester) async {
      // The key handler sits above the navigator for this: a pushed route has
      // its own focus scope, and a handler inside the shell never hears from
      // one.
      final env = testEnv;
      final track = env.addTrack(title: 'Nightcall', downloaded: true);

      await pumpApp(tester, env);
      await env.player.playTrack(track);
      await tester.pump();
      await tester.tap(
        find.descendant(
          of: find.byType(PlayerBar),
          matching: find.text('Nightcall'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Now playing'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();

      expect(env.player.isPlaying, isFalse);
    });

    testWidgets('a space typed into a text field stays there', (tester) async {
      final env = testEnv;
      final track = env.addTrack(title: 'Nightcall', downloaded: true);

      await pumpApp(tester, env);
      await env.player.playTrack(track);
      await tester.pump();

      // Focus the library's search box, the way clicking into it does.
      await tester.tap(find.byType(TextField).first);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();

      expect(
        env.player.isPlaying,
        isTrue,
        reason: 'a space in the search box is a space, not a pause',
      );
    });
  });

  group('the settings screen', () {
    setUpTestEnv();

    testWidgets('offers a theme choice and applies it', (tester) async {
      final env = testEnv;
      await pumpApp(tester, env, platformBrightness: Brightness.dark);
      await goToSettings(tester, SettingsCategory.appearance);

      await tester.tap(find.text('Light'));
      await tester.pump();

      expect(renderedPalette(tester).isDark, isFalse);
    });

    testWidgets('every category opens, on a wide window and a narrow one',
        (tester) async {
      final env = testEnv;
      await pumpApp(tester, env);
      for (final category in SettingsCategory.values) {
        await goToSettings(tester, category);
        expect(tester.takeException(), isNull, reason: category.name);
        expect(find.text(category.label), findsWidgets);
      }

      await pumpApp(tester, env, size: const Size(420, 800));
      await goToSection(tester, AppSection.settings);
      await tester.tap(find.byTooltip('All settings'));
      await tester.pump();
      for (final category in SettingsCategory.values) {
        await goToSettings(tester, category);
        expect(tester.takeException(), isNull, reason: category.name);
        expect(find.byKey(SettingsScreen.keyFor(category)), findsNothing);
        await tester.tap(find.byTooltip('All settings'));
        await tester.pump();
      }
    });

    testWidgets('changing the download quality is remembered', (tester) async {
      final env = testEnv;
      await pumpApp(tester, env);
      await goToSettings(tester, SettingsCategory.downloads);

      await tester.tap(find.text(AudioQuality.compact.label));
      await tester.pump();

      expect(env.settings.value.downloadQuality, AudioQuality.compact);
    });

    testWidgets('a source can be switched off for searching, at once',
        (tester) async {
      final env = testEnv;
      await pumpApp(tester, env);
      await goToSettings(tester, SettingsCategory.sources);

      // The test registry's one extra source, which the fakes call "Fake".
      final toggle = find.widgetWithText(SwitchListTile, 'Fake');
      // The settings list is built lazily, so the card has to be scrolled to
      // before it exists at all.
      await tester.scrollUntilVisible(
        toggle,
        300,
        scrollable: find
            .descendant(
              of: find.byType(SettingsScreen),
              matching: find.byType(Scrollable),
            )
            .last,
      );
      await tester.ensureVisible(toggle);
      await tester.pump();
      expect(tester.widget<SwitchListTile>(toggle).value, isTrue);

      await tester.tap(toggle);
      await tester.pump();

      expect(env.settings.value.disabledSources, contains('soundcloud'));
      expect(env.sources.isSearchable('soundcloud'), isFalse,
          reason: 'the next search already leaves it out, without a restart');
      expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
    });
  });
}
