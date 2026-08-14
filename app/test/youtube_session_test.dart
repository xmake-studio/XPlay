import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/sources/youtube_session.dart';

/// Reading a signed-in YouTube session out of an exported cookies file.
///
/// The export is the only route left: Chrome 127 tied its cookie encryption to
/// the Chrome process, which broke every external reader including yt-dlp's.
/// So this parser is the whole of "sign in", and the failure modes it tells
/// apart are what the settings screen shows the user.
void main() {
  /// One line of a Netscape cookie file.
  String line(
    String name,
    String value, {
    String domain = '.youtube.com',
    int expires = 4102444800, // 2100-01-01
    bool httpOnly = false,
  }) =>
      '${httpOnly ? '#HttpOnly_' : ''}$domain\tTRUE\t/\tTRUE\t$expires\t'
      '$name\t$value';

  String file(List<String> lines) =>
      ['# Netscape HTTP Cookie File', ...lines].join('\n');

  group('reading the file', () {
    test('a signed-in export is usable', () {
      final (session, status) = YoutubeSession.parse(
        file([
          line('SID', 'sid-value'),
          line('HSID', 'hsid-value', httpOnly: true),
          line('SAPISID', 'sapisid-value', httpOnly: true),
        ]),
      );

      expect(status, YoutubeSessionStatus.ready);
      expect(status.isUsable, isTrue);
      expect(session, isNotNull);
      expect(session!.cookieCount, 3);
    });

    test('http-only cookies are kept, not read as comments', () {
      // Every sign-in cookie is http-only, so an exporter that marks them with
      // a `#HttpOnly_` prefix would otherwise export nothing usable at all.
      final (session, status) = YoutubeSession.parse(
        file([line('SAPISID', 'value', httpOnly: true)]),
      );

      expect(status, YoutubeSessionStatus.ready);
      expect(session!.cookieCount, 1);
    });

    test('an export taken while signed out is incomplete, not expired', () {
      final (session, status) = YoutubeSession.parse(
        file([line('PREF', 'f1=40000000'), line('VISITOR_INFO1_LIVE', 'abc')]),
      );

      expect(status, YoutubeSessionStatus.incomplete);
      expect(session, isNull);
    });

    test('an export whose sign-in has aged out says so', () {
      final (session, status) = YoutubeSession.parse(
        file([line('SAPISID', 'value', expires: 1000000000)]),
        now: DateTime.utc(2026),
      );

      // Distinct from "incomplete" on purpose: this one is fixed by exporting
      // again, that one by signing in first.
      expect(status, YoutubeSessionStatus.expired);
      expect(session, isNull);
    });

    test('a session cookie has no expiry rather than one in 1970', () {
      final (session, status) = YoutubeSession.parse(
        file([line('SAPISID', 'value', expires: 0)]),
      );

      expect(status, YoutubeSessionStatus.ready);
      expect(session, isNotNull);
    });

    test('cookies for other sites are left behind', () {
      final (session, _) = YoutubeSession.parse(
        file([
          line('SAPISID', 'value'),
          line('SID', 'other', domain: '.example.com'),
        ]),
      );

      expect(session!.cookieCount, 1);
    });

    test('analytics and preference cookies are not carried', () {
      final (session, _) = YoutubeSession.parse(
        file([
          line('SAPISID', 'value'),
          line('YSC', 'tracking'),
          line('_ga', 'analytics'),
        ]),
      );

      // Sending a hundred cookies is its own fingerprint.
      expect(session!.cookieCount, 1);
    });

    test('malformed and empty lines are skipped rather than fatal', () {
      final (session, status) = YoutubeSession.parse(
        file(['', 'not a cookie line', '.youtube.com\tTRUE', line('SAPISID', 'v')]),
      );

      expect(status, YoutubeSessionStatus.ready);
      expect(session!.cookieCount, 1);
    });

    test('an unconfigured path is not an error', () {
      final (session, status) = YoutubeSession.load(null);
      expect(status, YoutubeSessionStatus.none);
      expect(session, isNull);
    });

    test('a path that is not there reports the file, not the sign-in', () {
      final (session, status) =
          YoutubeSession.load('no/such/cookies-file.txt');
      expect(status, YoutubeSessionStatus.unreadable);
      expect(session, isNull);
    });
  });

  group('the headers a request carries', () {
    YoutubeSession sessionWith(List<String> lines) =>
        YoutubeSession.parse(file(lines)).$1!;

    test('the cookie header carries every kept cookie', () {
      final headers = sessionWith([
        line('SID', 'sid-value'),
        line('SAPISID', 'sapisid-value'),
      ]).headers();

      expect(headers['Cookie'], contains('SID=sid-value'));
      expect(headers['Cookie'], contains('SAPISID=sapisid-value'));
    });

    test('the request is authorised with a timestamped SAPISID hash', () {
      final headers = sessionWith([line('SAPISID', 'value')]).headers();

      // `SAPISIDHASH <unix seconds>_<sha1 hex>` — the timestamp travels so the
      // other end can recompute the digest.
      expect(
        headers['Authorization'],
        matches(RegExp(r'^SAPISIDHASH \d{10}_[0-9a-f]{40}$')),
      );
    });

    test('the first- and third-party hashes are sent when present', () {
      final headers = sessionWith([
        line('SAPISID', 'value'),
        line('__Secure-1PAPISID', 'one'),
        line('__Secure-3PAPISID', 'three'),
      ]).headers();

      final authorization = headers['Authorization']!;
      expect(authorization, contains('SAPISIDHASH '));
      expect(authorization, contains('SAPISID1PHASH '));
      expect(authorization, contains('SAPISID3PHASH '));
    });

    test('an origin is declared, because Google checks it', () {
      final headers = sessionWith([line('SAPISID', 'value')]).headers();
      expect(headers['Origin'], 'https://www.youtube.com');
      expect(headers['X-Goog-AuthUser'], '0');
    });

    test('the authorisation is stamped with the current time', () {
      final session = sessionWith([line('SAPISID', 'value')]);
      final stamp = RegExp(r'SAPISIDHASH (\d+)_')
          .firstMatch(session.headers()['Authorization']!)!
          .group(1)!;

      // The hash ages out, so it has to be built per request rather than once.
      // Proving the stamp is current is what says it was.
      final age = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000 -
          int.parse(stamp);
      expect(age, inInclusiveRange(0, 5));
    });

    test('an older export still works but is marked as older', () {
      expect(sessionWith([line('SAPISID', 'value')]).isModern, isFalse);
      expect(
        sessionWith([
          line('SAPISID', 'value'),
          line('__Secure-1PAPISID', 'one'),
        ]).isModern,
        isTrue,
      );
    });
  });

  group('the store the source reads through', () {
    test('it starts empty when nothing is configured', () {
      final store = YoutubeSessionStore();
      expect(store.session, isNull);
      expect(store.status, YoutubeSessionStatus.none);
    });

    test('pointing it at an unreadable file drops the old session', () {
      final store = YoutubeSessionStore()..load('no/such/file.txt');
      // Carrying on with cookies the user thinks they have replaced is the
      // kind of thing that gets debugged for an hour.
      expect(store.session, isNull);
      expect(store.status, YoutubeSessionStatus.unreadable);
    });
  });
}
