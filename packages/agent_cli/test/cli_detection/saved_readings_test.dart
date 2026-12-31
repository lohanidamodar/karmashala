import 'dart:convert';
import 'dart:io';

import 'package:agent_cli/read.dart';
import 'package:agent_cli/usage.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Kept as JSON text, as the server's file keeps it.
class _Saved extends SavedReadings {
  final Map<(String, String), String> rows;
  _Saved(this.rows);

  @override
  Map<String, Object?>? load(String reader, String path) =>
      switch (rows[(reader, path)]) {
        final value? => jsonDecode(value) as Map<String, Object?>,
        null => null,
      };

  @override
  void write(String reader, String path, Map<String, Object?> value) =>
      rows[(reader, path)] = jsonEncode(value);
}

/// What a reader made of a record outlives the process: after a restart only
/// what was appended is read, and the answer is a whole read's.
void main() {
  late Directory root;
  late File record;
  late Map<(String, String), String> rows;

  setUp(() {
    root = Directory.systemTemp.createTempSync('saved_readings');
    record = File(p.join(root.path, 's1.jsonl'));
    rows = {};
  });
  tearDown(() => root.deleteSync(recursive: true));

  void append(String text) =>
      record.writeAsStringSync(text, mode: FileMode.append);

  String claudeTurn(int n) => [
    {
      'type': 'user',
      'cwd': '/work',
      'entrypoint': 'cli',
      'timestamp': '2026-12-31T03:0$n:00Z',
      'message': {'role': 'user', 'content': 'ask $n'},
    },
    {
      'type': 'assistant',
      'timestamp': '2026-12-31T03:0$n:30Z',
      'message': {
        'id': 'm$n',
        'model': 'claude-${n.isEven ? 'a' : 'b'}',
        'content': [
          {'type': 'tool_use', 'name': 'Read', 'input': <String, Object?>{}},
        ],
        'usage': {
          'input_tokens': 10 + n,
          'output_tokens': 20 + n,
          'cache_creation_input_tokens': 3,
          'cache_read_input_tokens': 4,
          'output_tokens_details': {'thinking_tokens': 5},
        },
      },
    },
    {'type': 'ai-title', 'aiTitle': 'title $n'},
  ].map((line) => '${jsonEncode(line)}\n').join();

  String codexTurn(int n) => [
    {
      'timestamp': '2026-12-31T03:0$n:00Z',
      'type': 'event_msg',
      'payload': {'type': 'user_message', 'message': 'ask $n'},
    },
    {
      'timestamp': '2026-12-31T03:0$n:10Z',
      'type': 'response_item',
      'payload': {'type': 'function_call', 'name': 'shell'},
    },
    {
      'timestamp': '2026-12-31T03:0$n:30Z',
      'type': 'event_msg',
      'payload': {
        'type': 'token_count',
        'info': {
          'total_token_usage': {
            'input_tokens': 100 * n,
            'cached_input_tokens': 40 * n,
            'output_tokens': 10 * n,
            'reasoning_output_tokens': 2 * n,
          },
          'last_token_usage': {'input_tokens': 100},
          'model_context_window': 200000,
        },
      },
    },
  ].map((line) => '${jsonEncode(line)}\n').join();

  final readers =
      <
        String,
        (
          String Function(int n),
          Future<(SessionStats?, int)> Function(String path, SavedReadings?),
        )
      >{
        'Claude Code': (
          claudeTurn,
          (path, saved) async {
            final reader = ClaudeStoreReader(
              cache: ClaudeStoreCache(saved: () => saved),
            );
            final stats = await reader.readSessionStats(path);
            return (stats, reader.bytesRead);
          },
        ),
        'Codex': (
          codexTurn,
          (path, saved) async {
            final reader = CodexStatsReader(
              cache: CodexStatsCache(saved: () => saved),
            );
            final stats = await reader.readSessionStats(path);
            return (stats, reader.bytesRead);
          },
        ),
      };

  for (final MapEntry(key: agent, value: (turn, read)) in readers.entries) {
    group(agent, () {
      Future<Object?> whole() async =>
          jsonEncode((await read(record.path, null)).$1!.toJson());

      test('an untouched record is not opened after a restart', () async {
        append(turn(1) + turn(2));
        await read(record.path, _Saved(rows));
        final (stats, bytes) = await read(record.path, _Saved(rows));
        expect(bytes, 0);
        expect(jsonEncode(stats!.toJson()), await whole());
      });

      test('a record that grew costs what was appended', () async {
        append(turn(1) + turn(2));
        await read(record.path, _Saved(rows));
        append(turn(3));
        final (stats, bytes) = await read(record.path, _Saved(rows));
        expect(bytes, utf8.encode(turn(3)).length);
        expect(stats!.turns, 3);
        expect(jsonEncode(stats.toJson()), await whole());
      });

      test('a record rewritten meanwhile is read whole', () async {
        append(turn(1));
        await read(record.path, _Saved(rows));
        record.writeAsStringSync(turn(4) + turn(5) + turn(6));
        final (stats, _) = await read(record.path, _Saved(rows));
        expect(stats!.turns, 3);
        expect(jsonEncode(stats.toJson()), await whole());
      });

      test('a saved entry that cannot be read is no entry', () async {
        append(turn(1));
        await read(record.path, _Saved(rows));
        rows.updateAll((_, _) => '{"size": "?"}');
        final (stats, _) = await read(record.path, _Saved(rows));
        expect(jsonEncode(stats!.toJson()), await whole());
      });
    });
  }

  test(
    'a store scan after a restart finds the same sessions, unread',
    () async {
      final folder = Directory(p.join(root.path, 'projects', '-work'))
        ..createSync(recursive: true);
      File(
        p.join(folder.path, 'c1.jsonl'),
      ).writeAsStringSync(claudeTurn(1) + claudeTurn(2));
      Future<(DetectedSession, int)> scan() async {
        final reader = ClaudeStoreReader(
          cache: ClaudeStoreCache(saved: () => _Saved(rows)),
        );
        final found = await reader.read(root.path, 'env');
        return (found.single, reader.bytesRead);
      }

      final (first, _) = await scan();
      final (again, bytes) = await scan();
      expect(bytes, 0);
      expect(again.title, 'title 2');
      expect(
        (again.title, again.preview, again.cwd.path, again.modifiedAt),
        (first.title, first.preview, first.cwd.path, first.modifiedAt),
      );
      expect(again.entrypoint, first.entrypoint);
    },
  );
}
