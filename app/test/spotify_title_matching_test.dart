import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/sources/source_models.dart';
import 'package:xplay/sources/title_parser.dart';
import 'package:xplay/sources/track_matcher.dart';
import 'package:xplay_core/xplay_core.dart';

/// Tracks a real library had given up on, and the uploads that were sitting in
/// the search results all along.
///
/// Every candidate here is what the sources really return, parsed the way the
/// sources parse it. The refusals matter as much as the matches: each rule that
/// lets one of these through has a near neighbour it must still keep out.
void main() {
  SourceTrack upload(String raw, String channel, int seconds) {
    final parsed = TitleParser.parse(raw, uploader: channel);
    return SourceTrack(
      ref: const SourceRef(provider: 'youtube', id: 'x'),
      title: parsed.title,
      artist: parsed.artist,
      variant: parsed.variant,
      uploaderName: channel,
      duration: Duration(seconds: seconds),
    );
  }

  int score(String artist, String title, int seconds, SourceTrack candidate) =>
      TrackMatcher.scoreCandidate(
        candidate,
        title: title,
        artist: artist,
        duration: Duration(seconds: seconds),
      );

  final accepted = greaterThanOrEqualTo(TrackMatcher.acceptThreshold);
  final refused = lessThan(TrackMatcher.acceptThreshold);

  group('a version written after a dash', () {
    test('matches the same version written in brackets', () {
      expect(
        score('auritni', 'Diamond Veil - Slowed', 147,
            upload('Diamond Veil (Slowed)', 'auritni', 148)),
        accepted,
      );
      expect(
        score('Le Castle Vania', 'LED Spirals - Extended Version', 195,
            upload(
                'Le Castle Vania - LED Spirals [Extended Full Length Version] '
                'from the movie John Wick',
                'Le Castle Vania', 196)),
        accepted,
      );
    });

    test('does not match a heavier slow, nor the plain song', () {
      expect(
        score('auritni', 'Diamond Veil - Slowed', 147,
            upload('Diamond Veil (Super Slowed)', 'auritni', 186)),
        refused,
      );
      expect(
        score('Baltra', 'Never Let Go (Of Me) - Slowed', 94,
            upload('Baltra - Never Let Go Of Me (SUPER SLOWED, EDIT)', 'LUXER',
                90)),
        refused,
      );
      expect(
        score('fam0uz', 'Kerosene - Slowed', 142,
            upload('fam0uz - Kerosene', 'leviathan', 140)),
        refused,
      );
    });

    test('does not match another kind of edit of the right length', () {
      expect(
        score('Baltra', 'Never Let Go (Of Me) - Slowed', 94,
            upload("Never Let Go (Of Me) [Heist Edit 'Extended' Mix] - Baltra",
                'JosephSerk', 95)),
        refused,
      );
    });

    test('does not make every remix of a song the same remix', () {
      expect(
        score('Aaron Smith', 'Dancin - Krono Remix', 198,
            upload('Somebody - Dancin (Other Remix)', 'Somebody', 199)),
        refused,
      );
    });
  });

  group('a speed edit by nobody in particular', () {
    test('is matched on title, version and length to a second', () {
      expect(
        score('QUARETIA', 'Solitude Velocity - slowed reverb', 179,
            upload('solitude velocity ( slowed + reverb )', 'Harlem', 180)),
        accepted,
      );
    });

    test('but not two seconds away, and not for an ordinary song', () {
      expect(
        score('QUARETIA', 'Solitude Velocity - slowed reverb', 179,
            upload('solitude velocity ( slowed + reverb )', 'Harlem', 181)),
        refused,
      );
      expect(
        score('Gaijin Entertainment', 'Dancing on the Edge', 200,
            upload('Dancing on the Edge', 'OpalROSE', 199)),
        refused,
      );
    });
  });

  group('an artist spelled another way', () {
    test('in the other alphabet', () {
      for (final (latin, cyrillic) in [
        ('Aleksandr Ivanov', 'Александр Иванов'),
        ('Yulia Savicheva', 'Юлия Савичева'),
      ]) {
        expect(
          score(latin, 'Боже, Какой Пустяк', 327,
              upload('$cyrillic - Боже, Какой Пустяк', 'Any', 325)),
          accepted,
          reason: latin,
        );
      }
      expect(
        score('Aleksandr Ivanov', 'Боже, Какой Пустяк', 327,
            upload('Ирина Петрова - Боже, Какой Пустяк', 'Any', 325)),
        refused,
      );
    });

    test('with a space in it', () {
      expect(
        score('TommyMuzzic', 'Kerosene - Ultra Slowed', 275,
            upload('Kerosene (Ultra Slowed)', 'Tommy Muzzic', 276)),
        accepted,
      );
    });
  });

  test('"extended" on an upload of the right length is not another version',
      () {
    SourceTrack kafka(int seconds) => upload(
        'Kafka Theme Music EXTENDED - A Dramatic Irony (tnbee mix) '
        '| Honkai: Star Rail',
        'tnbee',
        seconds);
    const title = 'A Dramatic Irony (From "Honkai: Star Rail") - Kafka Theme';
    expect(score('tnbee', title, 226, kafka(230)), accepted);
    expect(score('tnbee', title, 226, kafka(250)), refused);
  });

  test('a title and artist the parser read the wrong way round', () {
    SourceTrack swapped(String channel) => upload(
        'Hai Phut Hon | Phiên bản bìa tiếng Nga (Lenpaca)', channel, 210);
    const title = 'Hai Phút Hơn - Russian Cover';
    expect(score('Oxygen1um', title, 208, swapped('Oxygen1um and Lenpaca')),
        accepted);
    expect(score('Oxygen1um', title, 208, swapped('Somebody')), refused);
  });

  test('a quoted film name inside a bracket is not the song', () {
    final parsed = TitleParser.parse(
      'Chikatto Chika Chika (From “Kaguya-sama: Love is War”) '
      '(English Version)',
      uploader: 'Lizz Robinett',
    );
    expect(parsed.artist, 'Lizz Robinett');
    expect(parsed.title, startsWith('Chikatto Chika Chika'));
  });
}
