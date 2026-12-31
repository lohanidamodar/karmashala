import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../util/bounded_lines.dart';

/// Where what a reader made of a session record outlives the process, so a
/// restart reads what was appended since rather than the whole store again.
///
/// A cache: an entry may be missing, and nothing here throws.
abstract class SavedReadings {
  /// This isolate's, which the readers' shared caches use; null keeps
  /// nothing. Set by whoever starts the isolate.
  static SavedReadings? here;

  /// How much a record grows before what was made of it is written again.
  static const int _saveEveryBytes = 256 * 1024;

  final _savedAt = <(String, String), int>{};

  /// What [reader] last wrote for the record at [path], or null.
  Map<String, Object?>? load(String reader, String path);

  void write(String reader, String path, Map<String, Object?> value);

  /// Writes [value] once [consumed] is well past what was written before.
  void save(
    String reader,
    String path,
    int consumed,
    Map<String, Object?> Function() value,
  ) {
    final before = _savedAt[(reader, path)];
    if (before != null &&
        consumed >= before &&
        consumed - before < _saveEveryBytes) {
      return;
    }
    _savedAt[(reader, path)] = consumed;
    write(reader, path, value());
  }
}

/// The bytes of [file] just before [end], which a resume from [end] compares:
/// a record replaced or rewritten under its name is read whole again.
Future<Uint8List> anchorBefore(File file, int end) async {
  final length = end < kBoundedLinesAnchorBytes
      ? end
      : kBoundedLinesAnchorBytes;
  if (length == 0) return Uint8List(0);
  final open = await file.open();
  try {
    await open.setPosition(end - length);
    return await open.read(length);
  } finally {
    await open.close();
  }
}

/// Whether [file] still holds [anchor] ending at [end].
Future<bool> anchorHolds(File file, int end, Uint8List anchor) async {
  try {
    final now = await anchorBefore(file, end);
    if (now.length != anchor.length) return false;
    for (var i = 0; i < now.length; i++) {
      if (now[i] != anchor[i]) return false;
    }
    return true;
  } on FileSystemException {
    return false;
  }
}

String savedBytes(Uint8List bytes) => base64Encode(bytes);

Uint8List bytesSaved(Object? value) => base64Decode(value! as String);

int? savedTime(DateTime? at) => at?.microsecondsSinceEpoch;

/// [value] as a file's own time, or as UTC.
DateTime? timeSaved(Object? value, {bool utc = false}) => value == null
    ? null
    : DateTime.fromMicrosecondsSinceEpoch(value as int, isUtc: utc);

Map<String, int> countsSaved(Object? value) => {
  for (final MapEntry(:key, :value) in (value! as Map).entries)
    key as String: value as int,
};
