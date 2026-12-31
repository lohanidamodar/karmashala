import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'migrations.dart';

/// The SQLite this build is linked against. Read, never assumed: the library is
/// chosen by the build hook rather than by this package, so a host binary and
/// the app can be carrying different ones.
String get sqliteLibraryVersion => sqlite3.version.libVersion;

/// The store's file name inside its data directory.
const String kStoreFileName = 'karmashala.sqlite';

/// A store migrated by a newer build than this one: its `user_version` is past
/// the highest step this build carries.
class StoreSchemaTooNew implements Exception {
  const StoreSchemaTooNew({required this.stored, required this.known});

  /// The file's `PRAGMA user_version`.
  final int stored;

  /// The newest schema this build knows.
  final int known;

  @override
  String toString() =>
      'the store is at schema v$stored and this build knows only v$known — '
      'a newer Karmashala migrated it; install a matching build';
}

/// The app's SQLite database: hand-written SQL, no code generation. Owns the
/// connection and the typed helpers, so `sqlite3` never leaks into features.
class AppDatabase {
  /// [refuseNewerSchema] throws [StoreSchemaTooNew] — before any statement
  /// that writes — when the file was migrated past what this build carries.
  /// The session host passes it: a daemon older than the app that migrated its
  /// store would otherwise read and write tables it does not know the shape
  /// of. The app does not: it is the newest writer by construction.
  AppDatabase(this._db, {bool refuseNewerSchema = false}) {
    if (refuseNewerSchema) {
      final stored = _userVersion;
      if (stored > schemaVersion) {
        _db.close();
        throw StoreSchemaTooNew(stored: stored, known: schemaVersion);
      }
    }
    _configure();
    _migrate();
  }

  final Database _db;

  /// Current schema version: the highest key in [schemaMigrations], not
  /// `.length` — a branch may legitimately hold a migration numbered above a gap.
  int get schemaVersion =>
      schemaMigrations.keys.fold(0, (a, b) => a > b ? a : b);

  /// Opens the database backed by a file in [directory]. The caller supplies it
  /// so `path_provider`, and with it Flutter, stays out of this file.
  static AppDatabase open(
    Directory directory, {
    bool refuseNewerSchema = false,
  }) => AppDatabase(
    sqlite3.open(p.join(directory.path, kStoreFileName)),
    refuseNewerSchema: refuseNewerSchema,
  );

  /// Opens an ephemeral in-memory database, for tests.
  factory AppDatabase.memory() => AppDatabase(sqlite3.openInMemory());

  /// Connection settings, applied once before any other statement. WAL, and
  /// `synchronous = NORMAL` only once WAL is in effect.
  void _configure() {
    _db.execute('PRAGMA foreign_keys = ON;');
    // A second writer (a debug build beside the installed app) waits instead
    // of throwing SQLITE_BUSY out of whatever menu handler it lands in.
    _db.execute('PRAGMA busy_timeout = 5000;');
    try {
      _db.execute('PRAGMA journal_mode = WAL;');
    } on SqliteException {
      // Locked by another connection, or a filesystem with no shared memory.
      // The rollback journal is slower, not wrong.
      return;
    }
    if (journalMode != 'wal') return;
    _db.execute('PRAGMA synchronous = NORMAL;');
  }

  /// The journal mode this connection actually got, lower-cased. Read rather
  /// than assumed: [_configure] asks for WAL and SQLite is entitled to say no.
  String get journalMode =>
      (_db.select('PRAGMA journal_mode;').first.values.first! as String)
          .toLowerCase();

  /// Applies every step above the stored `PRAGMA user_version` in ascending
  /// order, each in its own transaction. Driven by the keys, so a gap is fine.
  void _migrate() {
    final current = _userVersion;
    final pending = schemaMigrations.keys.where((v) => v > current).toList()
      ..sort();
    for (final version in pending) {
      // A table rebuild must not cascade its DROP into the rows that point
      // at it, and the switch only takes effect outside a transaction.
      final rebuilds = kMigrationsRebuildingTables.contains(version);
      if (rebuilds) _db.execute('PRAGMA foreign_keys = OFF;');
      try {
        transaction(() {
          // Another process opening the same store may have run this step
          // while this one waited for the lock.
          if (_userVersion >= version) return;
          schemaMigrations[version]!(_db);
          _db.execute('PRAGMA user_version = $version;');
        });
      } finally {
        if (rebuilds) _db.execute('PRAGMA foreign_keys = ON;');
      }
    }
  }

  int get _userVersion =>
      _db.select('PRAGMA user_version;').first.values.first! as int;

  /// Runs a SELECT and returns rows as plain column-name → value maps, which
  /// keeps the `sqlite3` types out of feature code.
  List<Map<String, Object?>> query(
    String sql, [
    List<Object?> params = const [],
  ]) {
    final result = _db.select(sql, params);
    final columns = result.columnNames;
    return [
      for (final row in result)
        {for (final column in columns) column: row[column]},
    ];
  }

  /// Runs a non-SELECT statement (INSERT/UPDATE/DELETE/DDL).
  void execute(String sql, [List<Object?> params = const []]) {
    _db.execute(sql, params);
  }

  /// Rowid generated by the most recent INSERT on this connection.
  int get lastInsertRowId => _db.lastInsertRowId;

  /// Runs [action] inside a transaction, rolling back if it throws.
  ///
  /// It takes the write lock first: one that read before it wrote would be
  /// refused at the write, with no wait, if another process wrote in between.
  T transaction<T>(T Function() action) {
    _db.execute('BEGIN IMMEDIATE;');
    try {
      final result = action();
      _db.execute('COMMIT;');
      return result;
    } catch (_) {
      // SQLite ends the transaction itself on some errors; a second ROLLBACK
      // would throw over the one that matters.
      if (!_db.autocommit) _db.execute('ROLLBACK;');
      rethrow;
    }
  }

  /// Reads a metadata value by [key], or `null` if absent.
  String? readMetadata(String key) {
    final rows = query('SELECT value FROM app_metadata WHERE key = ?;', [key]);
    if (rows.isEmpty) return null;
    return rows.first['value'] as String;
  }

  /// Inserts or updates a metadata [key] with [value], stamping `updated_at`.
  void writeMetadata(String key, String value) {
    execute(
      'INSERT INTO app_metadata (key, value, updated_at) VALUES (?, ?, ?) '
      'ON CONFLICT(key) DO UPDATE SET '
      'value = excluded.value, updated_at = excluded.updated_at;',
      [key, value, DateTime.now().toUtc().toIso8601String()],
    );
  }

  /// Releases the underlying database handle.
  void close() => _db.close();
}
