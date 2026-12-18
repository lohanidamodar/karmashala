import 'dart:convert';
import 'dart:io';

import 'package:agent_cli/descriptors.dart';
import 'package:agent_cli/read.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  const call = {
    'type': 'PLANNER_RESPONSE',
    'step_index': 4,
    'created_at': '2026-09-09T10:00:01Z',
    'thinking': 'Check the folder',
    'tool_calls': [
      {'name': 'run_command'},
    ],
  };
  const result = {
    'type': 'GENERIC',
    'step_index': 5,
    'created_at': '2026-09-09T10:00:03Z',
    'content': 'a.txt',
  };

  Future<List<TranscriptMessage>> read(List<Object> records) async {
    final dir = Directory.systemTemp.createTempSync('agy-transcript-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File(p.join(dir.path, 'transcript.jsonl'))
      ..writeAsStringSync(records.map(jsonEncode).join('\n'));
    return readCliTranscript(file.path, AgentIds.antigravity);
  }

  test('a result supplies the end time and keeps the original call', () async {
    final row = (await read([call, result])).single;
    expect(row.at, DateTime.utc(2026, 9, 9, 10, 0, 1));
    expect(row.thinking, 'Check the folder');
    expect(row.tool?.output, 'a.txt');
    expect(row.tool?.endedAt, DateTime.utc(2026, 9, 9, 10, 0, 3));
  });

  test('a run error is visible without exposing injected context', () async {
    final rows = await read([
      {'source': 'SYSTEM', 'type': 'SYSTEM_MESSAGE', 'content': 'metadata'},
      {
        'type': 'ERROR_MESSAGE',
        'source': 'SYSTEM',
        'created_at': '2026-09-09T10:00:03Z',
        'content': '  Invocation limit reached  ',
      },
      {'type': 'ERROR_MESSAGE', 'content': '  '},
      {'type': 'ERROR_MESSAGE', 'content': 42},
    ]);
    expect(rows.single.role, 'error');
    expect(rows.single.text, 'Invocation limit reached');
    expect(rows.single.at, DateTime.utc(2026, 9, 9, 10, 0, 3));
  });

  test('a hidden step breaks the positional result match', () async {
    final rows = await read([
      call,
      {'type': 'CHECKPOINT'},
      result,
    ]);
    expect(rows, hasLength(2));
    expect(rows.first.tool?.output, isNull);
    expect(rows.first.tool?.endedAt, isNull);
    expect(rows.last.tool, isNull);
    expect(rows.last.text, 'a.txt');
  });

  test('view_file keeps the decoded image path after the result', () async {
    const path = r'C:\workspace\draft 1.PNG';
    final rows = await read([
      {
        ...call,
        'tool_calls': [
          {
            'name': 'view_file',
            'args': {
              'AbsolutePath': jsonEncode(path),
              'toolSummary': '"Review the draft"',
            },
          },
        ],
      },
      result,
    ]);
    expect(rows.single.tool?.imagePath, path);
    expect(rows.single.tool?.subject, 'Review the draft');
  });

  test('only a view_file image path supplies a preview', () async {
    final rows = await read([
      {
        ...call,
        'tool_calls': [
          {
            'name': 'view_file',
            'args': {'AbsolutePath': '/tmp/plain.txt'},
          },
          {
            'name': 'run_command',
            'args': {'AbsolutePath': '/tmp/picture.png'},
          },
          {
            'name': 'view_file',
            'args': {'AbsolutePath': '/tmp/picture.webp'},
          },
        ],
      },
    ]);
    expect(rows.map((r) => r.tool?.imagePath), [
      null,
      null,
      '/tmp/picture.webp',
    ]);
    expect(rows.first.tool?.subject, '/tmp/plain.txt');
  });

  test('a missing step leaves the result on its own', () async {
    final rows = await read([
      call,
      {...result, 'step_index': 6},
    ]);
    expect(rows, hasLength(2));
    expect(rows.first.tool?.output, isNull);
    expect(rows.last.text, 'a.txt');
  });

  test('adjacent records without step numbers still match', () async {
    final rows = await read([
      {...call}..remove('step_index'),
      {...result}..remove('step_index'),
    ]);
    expect(rows.single.tool?.output, 'a.txt');
  });
}
