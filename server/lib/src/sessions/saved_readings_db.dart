import 'dart:convert';
import 'dart:io';

import 'package:agent_cli/read.dart' show SavedReadings;
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

/// The file [SavedReadingsDb] keeps, in the server's data directory. Not the
/// server's store: it holds nothing the agents' records do not, and may be
/// deleted at any time.
String savedReadingsFile(String dataDirectory) =>
    p.join(dataDirectory, 'record-readings.sqlite');

/// [SavedReadings] in a SQLite file every reading isolate opens for itself.
class SavedReadingsDb extends SavedReadings {
  SavedReadingsDb._(this._db, this._load, this._write);

  /// Entries unread for this long are records that are gone.
  static const Duration _forgetAfter = Duration(days: 60);

  final Database _db;
  final PreparedStatement _load;
  final PreparedStatement _write;

  /// Opens [file], starting it again when it cannot be read; null when it
  /// cannot be kept at all, and then nothing is.
  static SavedReadingsDb? open(String file) {
    for (final fresh in const [false, true]) {
      Database? db;
      try {
        if (fresh) {
          for (final end in const ['', '-wal', '-shm']) {
            final part = File('$file$end');
            if (part.existsSync()) part.deleteSync();
          }
        }
        db = sqlite3.open(file);
        db
          ..execute('PRAGMA busy_timeout = 2000')
          ..execute('PRAGMA journal_mode = WAL')
          ..execute('PRAGMA synchronous = NORMAL')
          ..execute(
            'CREATE TABLE IF NOT EXISTS readings ('
            'reader TEXT NOT NULL, path TEXT NOT NULL, value TEXT NOT NULL, '
            'used_at INTEGER NOT NULL, PRIMARY KEY (reader, path)) '
            'WITHOUT ROWID',
          )
          ..execute('DELETE FROM readings WHERE used_at < ?', [
            DateTime.now().subtract(_forgetAfter).millisecondsSinceEpoch,
          ]);
        return SavedReadingsDb._(
          db,
          db.prepare(
            'UPDATE readings SET used_at = ? WHERE reader = ? AND path = ? '
            'RETURNING value',
          ),
          db.prepare(
            'INSERT INTO readings (reader, path, value, used_at) '
            'VALUES (?, ?, ?, ?) ON CONFLICT (reader, path) DO UPDATE SET '
            'value = excluded.value, used_at = excluded.used_at',
          ),
        );
      } on SqliteException catch (error) {
        db?.close();
        // Damaged, or no database: started again. Anything else — another
        // isolate holding it — leaves it as it is.
        if (error.resultCode != SqlError.SQLITE_CORRUPT &&
            error.resultCode != SqlError.SQLITE_NOTADB) {
          return null;
        }
      } on Object {
        db?.close();
        return null;
      }
    }
    return null;
  }

  @override
  Map<String, Object?>? load(String reader, String path) {
    try {
      final rows = _load.select([
        DateTime.now().millisecondsSinceEpoch,
        reader,
        _keyOf(path),
      ]);
      if (rows.isEmpty) return null;
      return jsonDecode(rows.first['value'] as String) as Map<String, Object?>;
    } on Object {
      return null;
    }
  }

  @override
  void write(String reader, String path, Map<String, Object?> value) {
    try {
      _write.execute([
        reader,
        _keyOf(path),
        jsonEncode(value),
        DateTime.now().millisecondsSinceEpoch,
      ]);
    } on Object {
      // Not kept: the record is read again after the next restart.
    }
  }

  /// One record, whichever of a distribution's two share names reached it.
  static String _keyOf(String path) => path.startsWith(r'\\wsl$\')
      ? r'\\wsl.localhost\' + path.substring(r'\\wsl$\'.length)
      : path;

  void close() {
    _load.close();
    _write.close();
    _db.close();
  }
}
