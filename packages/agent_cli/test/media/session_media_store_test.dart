import 'dart:convert';
import 'dart:io';

import 'package:agent_cli/descriptors.dart';
import 'package:agent_cli/read.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';

void main() {
  late Directory dir;
  late Directory cache;
  late File transcript;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('session_media_store_');
    cache = Directory(p.join(dir.path, 'cache'))..createSync();
    transcript = File(p.join(dir.path, 'a.jsonl'));
  });
  tearDown(() => removeTempDirectory(dir));

  String read(String id) =>
      '${jsonEncode({
        'type': 'assistant',
        'timestamp': '2026-09-01T10:00:00.000Z',
        'message': {
          'role': 'assistant',
          'content': [
            {
              'type': 'tool_use',
              'id': id,
              'name': 'Read',
              'input': {'file_path': '/work/$id.png'},
            },
          ],
        },
      })}\n';

  test('a manifest write cut short leaves the one before it', () async {
    transcript.writeAsStringSync(read('one'));
    final store = SessionMediaStore(cache);
    await store.refresh(transcript.path, AgentIds.claudeCode);
    final before = await store.load(transcript.path);
    expect(before!.items, hasLength(1));

    transcript.writeAsStringSync(read('two'), mode: FileMode.append);
    await IOOverrides.runWithIOOverrides(
      () => store.refresh(transcript.path, AgentIds.claudeCode),
      _TornWrites(),
    );

    final after = await store.load(transcript.path);
    expect(after?.scannedBytes, before.scannedBytes);
    expect(after?.items, hasLength(1));
    expect(cache.listSync(), hasLength(1), reason: 'nothing staged');
  });
}

/// Every text write lands half its bytes and fails, as a killed app or a full
/// disk leaves it.
final class _TornWrites extends IOOverrides {
  @override
  File createFile(String path) => _TornFile(super.createFile(path));
}

class _TornFile implements File {
  _TornFile(this._inner);
  final File _inner;

  @override
  String get path => _inner.path;
  @override
  Directory get parent => _inner.parent;
  @override
  Future<bool> exists() => _inner.exists();
  @override
  Future<FileStat> stat() => _inner.stat();
  @override
  Future<String> readAsString({Encoding encoding = utf8}) =>
      _inner.readAsString(encoding: encoding);
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) =>
      _inner.open(mode: mode);
  @override
  Stream<List<int>> openRead([int? start, int? end]) =>
      _inner.openRead(start, end);
  @override
  Future<File> rename(String newPath) => _inner.rename(newPath);
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      _inner.delete(recursive: recursive);

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    await _inner.writeAsString(contents.substring(0, contents.length ~/ 2));
    throw FileSystemException('disk full', path);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
