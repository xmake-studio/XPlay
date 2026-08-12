import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/ui/navigation.dart';

import 'support/env.dart';
import 'support/pump.dart';

void main() {
  group('submitting the library search box', () {
    setUpTestEnv();

    const link = 'https://youtu.be/81kxfF08bOA?si=c5Aw_sA5BVmxz2-B';

    /// The library's search field is the first one in the tree.
    Finder librarySearch() => find.byType(TextField).first;

    Future<void> submit(WidgetTester tester, String text) async {
      await tester.enterText(librarySearch(), text);
      await tester.pump();
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pump();
    }

    testWidgets('a pasted link does not throw', (tester) async {
      final env = testEnv;
      env.addTrack(title: 'Nightcall', artist: 'Kavinsky', downloaded: true);

      await pumpApp(tester, env);
      await submit(tester, link);
      await tester.pump(const Duration(milliseconds: 100));

      expect(tester.takeException(), isNull);
    });

    testWidgets('an unmatched search is handed to Find music, text and all',
        (tester) async {
      final env = testEnv;
      env.addTrack(title: 'Nightcall', artist: 'Kavinsky', downloaded: true);

      await pumpApp(tester, env);
      await submit(tester, link);
      await tester.pump(const Duration(milliseconds: 100));

      expect(tester.takeException(), isNull);
      // The import screen is showing.
      expect(find.text('Find music'), findsWidgets);
      // Carrying the pasted link in its own input.
      final input = tester.widgetList<TextField>(find.byType(TextField)).where(
            (f) => f.controller?.text == link,
          );
      expect(input, isNotEmpty,
          reason: 'the link should have been carried across');
    });

    testWidgets('a search that does match stays in the library',
        (tester) async {
      final env = testEnv;
      env.addTrack(title: 'Nightcall', artist: 'Kavinsky', downloaded: true);

      await pumpApp(tester, env);
      await submit(tester, 'Nightcall');
      await tester.pump(const Duration(milliseconds: 100));

      expect(tester.takeException(), isNull);
      // Still on the library: the matching row is on screen.
      expect(find.text('Nightcall'), findsWidgets);
    });

    testWidgets('an empty submission does nothing', (tester) async {
      final env = testEnv;
      env.addTrack(title: 'Nightcall', artist: 'Kavinsky', downloaded: true);

      await pumpApp(tester, env);
      await submit(tester, '   ');
      await tester.pump(const Duration(milliseconds: 100));

      expect(tester.takeException(), isNull);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(Scaffold).first),
      );
      expect(container.read(pendingImportQueryProvider), isNull);
    });
  });
}
