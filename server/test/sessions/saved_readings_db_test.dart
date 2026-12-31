import 'dart:convert';
import 'dart:io';

import 'package:agent_cli/descriptors.dart';
import 'package:karmashala_host/src/sessions/saved_readings_db.dart';
import 'package:karmashala_host/src/sessions/session_record_worker.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// The file record readings are kept in between the server's runs.
void main() {
  late Directory root;
  late String file;
  setUp(() {
    root = Directory.systemTemp.createTempSync('saved_readings_db');
    file = savedReadingsFile(root.path);
  });
  // A killed worker lets go of its file a moment after the kill, and Windows
  // refuses to delete it until then.
  tearDown(() async {
    for (var tries = 0; ; tries++) {
      try {
        return root.deleteSync(recursive: true);
      } on FileSystemException {
        if (tries == 100) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });

  test('what was written is there after a reopen, by reader', () {
    SavedReadingsDb.open(file)!
      ..write('a', '/x', {'n': 1})
      ..write('a', '/x', {'n': 2})
      ..close();
    final again = SavedReadingsDb.open(file)!;
    addTearDown(again.close);
    expect(again.load('a', '/x'), {'n': 2});
    expect(again.load('b', '/x'), isNull);
  });

  test('a WSL record is the same one by either share name', () {
    final db = SavedReadingsDb.open(file)!;
    addTearDown(db.close);
    db.write('a', r'\\wsl$\arch\home\s.jsonl', {'n': 1});
    expect(db.load('a', r'\\wsl.localhost\arch\home\s.jsonl'), {'n': 1});
  });

  test('a file that is no database is started again', () {
    File(file).writeAsStringSync('not a database, ' * 400);
    final db = SavedReadingsDb.open(file)!;
    addTearDown(db.close);
    db.write('a', '/x', {'n': 1});
    expect(db.load('a', '/x'), {'n': 1});
  });

  test('two isolates\' connections share it', () {
    final one = SavedReadingsDb.open(file)!, two = SavedReadingsDb.open(file)!;
    addTearDown(one.close);
    addTearDown(two.close);
    one.write('a', '/x', {'n': 1});
    expect(two.load('a', '/x'), {'n': 1});
  });

  test('a restarted worker carries on from the last one\'s counts', () async {
    final record = File(p.join(root.path, 's1.jsonl'));
    String edit(int n) =>
        '${jsonEncode({
          'type': 'assistant',
          'message': {
            'id': 'm$n',
            'role': 'assistant',
            'content': [
              {
                'type': 'tool_use',
                'name': 'Edit',
                'input': {'file_path': '/f$n', 'old_string': 'a', 'new_string': 'b'},
              },
            ],
            'usage': {'input_tokens': 100, 'output_tokens': 20},
          },
        })}\n';
    Future<(int?, List<String>)> run() async {
      final worker = SessionRecordWorker(savedReadings: file);
      final stats = await worker.stats(AgentIds.claudeCode, record.path);
      final edits = await worker.edits(AgentIds.claudeCode, record.path);
      worker.close();
      return (stats?.tokens.total, [for (final e in edits) e.path]);
    }

    record.writeAsStringSync(edit(1));
    final (firstTotal, firstEdits) = await run();
    expect(firstTotal, 120);
    expect(firstEdits, ['/f1']);
    final db = SavedReadingsDb.open(file)!;
    expect(db.load('claude.1', record.path), isNotNull);
    expect(db.load('edits.1', record.path), isNotNull);
    db.close();
    record.writeAsStringSync(edit(2), mode: FileMode.append);
    final (total, edits) = await run();
    expect(total, 240);
    expect(edits, ['/f1', '/f2']);
  });
}
