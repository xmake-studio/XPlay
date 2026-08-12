import 'package:test/test.dart';
import 'package:xplay_core/xplay_core.dart';

void main() {
  group('SourceFailure', () {
    /// YouTube answers the anonymous player request for some public videos
    /// with "sign in to confirm you're not a bot". Reported as
    /// [SourceFailure.unavailable] it told the user the video had been deleted
    /// or made private and sent them hunting for another upload of something
    /// that was fine — and, being non-retryable, the download queue gave up on
    /// the spot and dropped the track.
    group('a bot check', () {
      final failure = SourceFailure.signInRequired(title: '81kxfF08bOA');

      test('is its own code, not "unavailable"', () {
        expect(failure.code, 'source.sign_in_required');
        expect(
          SourceFailure.unavailable(title: 'x').code,
          isNot(failure.code),
        );
      });

      test('does not claim the video was deleted or made private', () {
        expect(failure.message, isNot(contains('no longer available')));
        expect(failure.hint, isNot(contains('deleted')));
        expect(failure.hint, isNot(contains('made private')));
      });

      test('names the video it was about', () {
        expect(failure.message, contains('81kxfF08bOA'));
      });

      test('is retryable, because the wall lifts on its own', () {
        expect(failure.isRetryable, isTrue);
      });
    });

    test('a genuinely missing video is still not retryable', () {
      expect(SourceFailure.unavailable(title: 'x').isRetryable, isFalse);
      expect(SourceFailure.regionBlocked(title: 'x').isRetryable, isFalse);
      expect(SourceFailure.ageRestricted(title: 'x').isRetryable, isFalse);
    });

    test('an extractor break is retryable', () {
      expect(
        SourceFailure.extractorBroken(source: 'YouTube').isRetryable,
        isTrue,
      );
    });
  });
}
