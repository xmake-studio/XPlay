import 'package:sqlite3/sqlite3.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/app_log.dart';
import '../../core/ids.dart';
import 'schema.dart';

/// Owns the SQLite connection and keeps the schema at [Schema.targetVersion].
///
/// Deliberately thin: it opens, configures and migrates. All querying lives in
/// the DAOs, so this file stays stable as features are added.
class AppDatabase {
  AppDatabase._(this._db, this.path);

  final Database _db;

  /// Absolute path on disk, surfaced in diagnostics and error messages.
  final String path;

  static const String _tag = 'db';

  /// Raw handle for the DAOs. Nothing outside `data/db` should touch this.
  Database get raw => _db;

  /// Opens (creating if needed) the database at [path] and migrates it.
  ///
  /// Throws [StorageFailure] rather than a raw [SqliteException] so callers
  /// have something they can show the user.
  static AppDatabase open(String path) {
    Database database;
    try {
      database = sqlite3.open(path);
    } on SqliteException catch (error, stackTrace) {
      throw StorageFailure.io(
        operation: 'open the music library database',
        cause: error,
        stackTrace: stackTrace,
      );
    }

    try {
      _configure(database);
      final instance = AppDatabase._(database, path);
      instance._migrate();
      return instance;
    } catch (_) {
      database.close();
      rethrow;
    }
  }

  /// Opens an in-memory database. Used by tests.
  static AppDatabase openInMemory() {
    final database = sqlite3.openInMemory();
    _configure(database);
    final instance = AppDatabase._(database, ':memory:');
    instance._migrate();
    return instance;
  }

  static void _configure(Database database) {
    // WAL lets the UI read while a download writes, which is the difference
    // between a smooth list and one that stutters during a big import.
    database.execute('PRAGMA journal_mode = WAL');
    // NORMAL is the right trade for a media library: still crash-safe with
    // WAL, without an fsync on every single commit.
    database.execute('PRAGMA synchronous = NORMAL');
    database.execute('PRAGMA foreign_keys = ON');
    // Wait rather than failing immediately if another connection holds a lock.
    database.execute('PRAGMA busy_timeout = 5000');
    database.execute('PRAGMA temp_store = MEMORY');
    _registerFunctions(database);
  }

  /// Name of the SQL function that lowercases text of any script.
  ///
  /// SQLite ships an ASCII-only `lower()` and an ASCII-only `NOCASE`
  /// collation, so "ЦЕЛУЙ" and "целуй" are different strings to both of them
  /// and searching a library with Russian, Greek or Turkish titles in it was
  /// case-sensitive for exactly those titles. Dart's `toLowerCase` knows the
  /// whole Unicode case table, so it is handed to SQLite as a function the
  /// queries can call.
  static const String foldFunction = 'xfold';

  static void _registerFunctions(Database database) {
    database.createFunction(
      functionName: foldFunction,
      argumentCount: const AllowedArgumentCount(1),
      // Same input, same output, forever — which is what lets SQLite hoist the
      // call out of a loop when it can. `directOnly` is left at its default:
      // this is only ever called from a query the DAOs write, so there is no
      // reason to let a view or a trigger in a database file reach it.
      deterministic: true,
      function: (args) {
        final value = args.first;
        return value is String ? Ids.fold(value) : value;
      },
    );
  }

  void _migrate() {
    final current = _userVersion;
    final target = Schema.targetVersion;

    if (current > target) {
      throw StorageFailure.io(
        operation: 'open your library, which was created by a newer version '
            'of XPlay',
      );
    }
    if (current == target) {
      log.debug(_tag, 'schema up to date at v$current');
      return;
    }

    log.info(_tag, 'migrating database from v$current to v$target');

    for (var version = current; version < target; version++) {
      final statements = Schema.migrations[version];
      _db.execute('BEGIN');
      try {
        for (final statement in statements) {
          _db.execute(statement);
        }
        _db.execute('PRAGMA user_version = ${version + 1}');
        _db.execute('COMMIT');
        log.info(_tag, 'applied migration v${version + 1}');
      } on SqliteException catch (error, stackTrace) {
        _db.execute('ROLLBACK');
        log.error(_tag, 'migration v${version + 1} failed', error, stackTrace);
        throw StorageFailure.io(
          operation: 'upgrade your library to a newer format',
          cause: error,
          stackTrace: stackTrace,
        );
      }
    }
  }

  int get _userVersion {
    final result = _db.select('PRAGMA user_version');
    return result.isEmpty ? 0 : result.first.values.first! as int;
  }

  /// Runs [body] inside a transaction, rolling back on any error.
  ///
  /// Nested calls are flattened: SQLite has no nested transactions, and a
  /// savepoint here would only hide bugs where two writers overlap.
  T transaction<T>(T Function() body) {
    if (_inTransaction) return body();
    _db.execute('BEGIN');
    _inTransaction = true;
    try {
      final result = body();
      _db.execute('COMMIT');
      return result;
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    } finally {
      _inTransaction = false;
    }
  }

  bool _inTransaction = false;

  /// Reclaims space after a large deletion. Called from Settings, not on a
  /// schedule: it rewrites the whole file and is not cheap.
  void compact() {
    log.info(_tag, 'compacting database');
    _db.execute('VACUUM');
  }

  /// Rough on-disk size in bytes.
  int get sizeBytes {
    final pageCount = _db.select('PRAGMA page_count').first.values.first! as int;
    final pageSize = _db.select('PRAGMA page_size').first.values.first! as int;
    return pageCount * pageSize;
  }

  void close() {
    log.debug(_tag, 'closing database');
    _db.close();
  }
}

/// Small helpers shared by the DAOs for translating between SQLite's limited
/// type system and Dart's.
extension RowReading on Row {
  String string(String column) => this[column]! as String;

  String? stringOrNull(String column) => this[column] as String?;

  int integer(String column) => (this[column] as int?) ?? 0;

  int? integerOrNull(String column) => this[column] as int?;

  /// A REAL column, which SQLite hands back as an `int` when the value it was
  /// given happened to be whole — so a loudness of exactly −14 arrives typed
  /// differently from one of −14.2, and a plain cast throws on the first.
  double? doubleOrNull(String column) => (this[column] as num?)?.toDouble();

  /// SQLite has no boolean type; 0/1 integers are the convention.
  bool boolean(String column) => integer(column) != 0;

  /// Timestamps are stored as ISO-8601 UTC strings so the file stays readable
  /// with any SQLite browser and sorts correctly as text.
  DateTime dateTime(String column) =>
      DateTime.parse(string(column)).toUtc();

  DateTime? dateTimeOrNull(String column) {
    final raw = stringOrNull(column);
    return raw == null ? null : DateTime.parse(raw).toUtc();
  }
}

/// Formats a [DateTime] the way the database expects.
String sqlTime(DateTime value) => value.toUtc().toIso8601String();

/// Formats a nullable [DateTime].
String? sqlTimeOrNull(DateTime? value) =>
    value == null ? null : sqlTime(value);
