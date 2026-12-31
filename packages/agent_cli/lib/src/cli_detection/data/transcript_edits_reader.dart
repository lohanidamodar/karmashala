import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../agents/domain/file_edit.dart';
import '../../util/bounded_lines.dart';
import 'saved_readings.dart';

/// Reads the edits one decoded transcript line records.
typedef EditsOnLine = List<FileEditRecord> Function(Map<String, Object?> json);

/// The files a transcript's edits name, for a record read again and again as
/// it grows: each [read] parses only what was appended since the last one.
///
/// A record that shrank, or whose bytes before the resume point changed, is
/// read whole again — the rule `CliTranscriptTail` follows.
class TranscriptEditsReader {
  TranscriptEditsReader(this.filePath, this.editsOnLine);

  final String filePath;
  final EditsOnLine editsOnLine;

  final _seen = <(String, FileEditKind)>{};
  int _end = 0;
  Uint8List _anchor = Uint8List(0);
  var _asked = false;

  /// Names what [_toSaved] wrote. **Raise it whenever what an adapter's
  /// `editsOnLine` finds changes**, or old answers are carried on.
  static const String _savedAs = 'edits.1';

  /// Bytes pulled off the disk, over every read. The cost claim.
  int bytesRead = 0;

  /// Each (path, kind) edited, in the order first recorded. Throws when the
  /// record cannot be read.
  Future<List<({String path, FileEditKind kind})>> read() async {
    final file = File(filePath);
    final length = await file.length();
    if (!_asked) {
      _asked = true;
      _restore(SavedReadings.here?.load(_savedAs, filePath));
    }
    if (_end == 0 || length < _end || !await anchorHolds(file, _end, _anchor)) {
      _seen.clear();
      _end = 0;
      _anchor = Uint8List(0);
    }
    bytesRead += length - _end;
    final step = await readBoundedLinesFrom(
      file,
      _end,
      (line) => _add(line, _seen),
      before: _anchor,
    );
    _end = step.end;
    _anchor = step.anchor;
    SavedReadings.here?.save(_savedAs, filePath, _end, _toSaved);
    // A last line with no newline yet is counted for this answer alone: the
    // next read sees it whole.
    final answer = {..._seen};
    if (step.rest case final rest?) _add(rest, answer);
    return [for (final (path, kind) in answer) (path: path, kind: kind)];
  }

  Map<String, Object?> _toSaved() => {
    'end': _end,
    'anchor': savedBytes(_anchor),
    'seen': [
      for (final (path, kind) in _seen) [path, kind.name],
    ],
  };

  void _restore(Map<String, Object?>? saved) {
    if (saved == null) return;
    try {
      final seen = [
        for (final each in saved['seen']! as List)
          if (each case [final String path, final String kind])
            (path, FileEditKind.values.byName(kind)),
      ];
      _anchor = bytesSaved(saved['anchor']);
      _end = saved['end']! as int;
      _seen.addAll(seen);
    } on Object {
      _end = 0;
    }
  }

  void _add(String line, Set<(String, FileEditKind)> into) {
    if (line.isEmpty) return;
    final Object? decoded;
    try {
      decoded = jsonDecode(line);
    } on FormatException {
      return;
    }
    if (decoded is! Map<String, Object?>) return;
    for (final edit in editsOnLine(decoded)) {
      into.add((edit.path, edit.kind));
    }
  }
}
