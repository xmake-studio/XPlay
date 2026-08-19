/// One definition of "the same text, as far as searching is concerned".
///
/// Shared rather than written per layer, because the library is searched in
/// two places that must agree: SQL, where this is registered as a function the
/// query calls, and [LibraryQuery.matches], which filters a playlist in
/// memory. Two spellings of the rule would mean a playlist and the library
/// disagreeing about whether the same track matches the same word.
abstract final class TextSearch {
  /// The form two strings are compared in.
  ///
  /// Case first: SQLite ships an ASCII-only `lower()` and an ASCII-only
  /// `NOCASE` collation, so "ЦЕЛУЙ" and "целуй" are different strings to both
  /// of them. Dart's `toLowerCase` knows the whole Unicode case table.
  ///
  /// Then ё → е, because in written Russian the two are the same letter with
  /// the dots optional: "Ёлка" and "Елка" are one artist, "Все" and "Всё" are
  /// one word as far as anybody typing into a search box is concerned, and
  /// which of them a title was tagged with is an accident of whoever typed it.
  /// Folded both sides, either spelling finds either. This is what a Russian
  /// collation does; SQLite has none, so it is done here.
  static String fold(String input) => input.toLowerCase().replaceAll('ё', 'е');
}
