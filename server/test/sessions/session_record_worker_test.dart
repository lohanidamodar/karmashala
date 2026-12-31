import 'dart:convert';
import 'dart:io';

import 'package:agent_cli/descriptors.dart';
import 'package:agent_cli/read.dart';
import 'package:karmashala_host/src/sessions/session_record_worker.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Whole-record reads: resumed where the last one stopped, and off the
/// server's own isolate, which carries every terminal.
void main() {
  late Directory root;
  late File record;

  String edit(String path, {String tool = 'Edit'}) =>
      '${jsonEncode({
        'type': 'assistant',
        'timestamp': '2026-12-31T03:00:00Z',
        'message': {
          'id': 'm-$path',
          'role': 'assistant',
          'model': 'claude-haiku',
          'content': [
            {
              'type': 'tool_use',
              'id': 't-$path',
              'name': tool,
              'input': {'file_path': path, 'old_string': 'a', 'new_string': 'b'},
            },
          ],
          'usage': {'input_tokens': 100, 'output_tokens': 20},
        },
      })}\n';

  void append(String text) =>
      record.writeAsStringSync(text, mode: FileMode.append);

  setUp(() {
    root = Directory.systemTemp.createTempSync('record_worker');
    record = File(p.join(root.path, 's1.jsonl'))..createSync();
  });
  tearDown(() => root.deleteSync(recursive: true));

  final editsOnLine =
      (AgentRegistry.builtIn.adapterFor(AgentIds.claudeCode)!.fileChanges!
              as TranscriptFileEdits)
          .editsOnLine;

  group('the edits of a growing record', () {
    test('a second read costs what was appended', () async {
      append(edit('/a.dart') * 200);
      final reader = TranscriptEditsReader(record.path, editsOnLine);
      expect((await reader.read()).map((e) => e.path), ['/a.dart']);
      final first = reader.bytesRead;
      final added = edit('/b.dart');
      append(added);
      expect((await reader.read()).map((e) => e.path), ['/a.dart', '/b.dart']);
      expect(reader.bytesRead - first, added.length);
    });

    test('a last line still being written counts once it is whole', () async {
      append(edit('/a.dart'));
      final half = edit('/b.dart');
      append(half.substring(0, 40));
      final reader = TranscriptEditsReader(record.path, editsOnLine);
      expect((await reader.read()).map((e) => e.path), ['/a.dart']);
      append(half.substring(40));
      expect((await reader.read()).map((e) => e.path), ['/a.dart', '/b.dart']);
    });

    test('a record replaced under the same name is read whole', () async {
      append(edit('/a.dart'));
      final reader = TranscriptEditsReader(record.path, editsOnLine);
      await reader.read();
      record.writeAsStringSync(edit('/c.dart') + edit('/d.dart'));
      expect((await reader.read()).map((e) => e.path), ['/c.dart', '/d.dart']);
    });
  });

  group('the worker', () {
    test('answers as the readers on this isolate do', () async {
      append(edit('/a.dart') + edit('/b.dart'));
      final worker = SessionRecordWorker();
      addTearDown(worker.close);
      final counted = await worker.stats(AgentIds.claudeCode, record.path);
      expect(counted?.tokens.total, 240);
      final changed = await worker.edits(AgentIds.claudeCode, record.path);
      expect(changed.map((e) => e.path), ['/a.dart', '/b.dart']);
    });

    test('says a record it cannot read, and goes on answering', () async {
      append(edit('/a.dart'));
      final worker = SessionRecordWorker();
      addTearDown(worker.close);
      await expectLater(
        worker.edits(AgentIds.claudeCode, p.join(root.path, 'gone.jsonl')),
        throwsStateError,
      );
      final changed = await worker.edits(AgentIds.claudeCode, record.path);
      expect(changed.single.path, '/a.dart');
    });

    test('leaves this isolate free while it reads a long record', () async {
      final sink = record.openSync(mode: FileMode.append);
      final block = utf8.encode(edit('/a.dart') * 4000);
      for (var i = 0; i < 40; i++) {
        sink.writeFromSync(block);
      }
      sink.closeSync();
      final worker = SessionRecordWorker();
      addTearDown(worker.close);
      await worker.stats(AgentIds.claudeCode, p.join(root.path, 'none'));

      final clock = Stopwatch()..start();
      var reading = true;
      var worst = Duration.zero;
      final read = worker
          .stats(AgentIds.claudeCode, record.path)
          .whenComplete(() => reading = false);
      while (reading) {
        final before = clock.elapsed;
        await Future<void>.delayed(const Duration(milliseconds: 1));
        final gap = clock.elapsed - before;
        if (gap > worst) worst = gap;
      }
      expect((await read)?.tokens.total, isNotNull);
      final whole = clock.elapsed;
      printOnFailure('read ${whole.inMilliseconds}ms, worst gap $worst');
      expect(worst, lessThan(whole ~/ 2));
    });
  });
}
