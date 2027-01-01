import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:xplay/sources/youtube_source.dart';
import 'package:xplay_core/xplay_core.dart';

/// Searching through the user's browser once YouTube refuses this app.
void main() {
  late int asked;
  late YoutubeSource youtube;
  late _FakeSearcher browser;

  setUp(() {
    asked = 0;
    youtube = YoutubeSource(
      httpClient: MockClient((request) async {
        if (request.url.path.endsWith('/search')) asked++;
        return http.Response('no', 403);
      }),
    );
    browser = _FakeSearcher();
    youtube.browser = browser;
  });

  tearDown(() => youtube.close());

  test('a refused search is answered by the browser, and the next one goes '
      'there first', () async {
    final found = await youtube.search('Artist Song');
    expect(found.single.ref.id, 'dQw4w9WgXcQ');
    expect(found.single.title, 'Song');
    expect(found.single.artist, 'Artist');
    expect(found.single.duration, const Duration(seconds: 125));

    final refused = asked;
    expect(refused, greaterThan(0));
    await youtube.search('Another');
    expect(asked, refused);
    expect(browser.queries, ['Artist Song', 'Another']);
  });

  test('without an extension the refusal stands', () async {
    browser.searchAvailable = false;
    await expectLater(youtube.search('Song'), throwsA(isA<XPlayFailure>()));
    expect(browser.queries, isEmpty);
  });

  test('when the browser fails too, the original refusal is reported',
      () async {
    browser.fails = true;
    await expectLater(youtube.search('Song'), throwsA(isA<XPlayFailure>()));
  });
}

class _FakeSearcher implements BrowserSearcher {
  @override
  bool searchAvailable = true;
  bool fails = false;
  final List<String> queries = [];

  @override
  Future<List<Map<String, Object?>>> searchYoutube(String query) async {
    queries.add(query);
    if (fails) throw StateError('closed');
    return [
      {
        'videoId': 'dQw4w9WgXcQ',
        'title': {
          'runs': [
            {'text': 'Artist - Song'},
          ],
        },
        'lengthText': {'simpleText': '2:05'},
      },
    ];
  }
}
