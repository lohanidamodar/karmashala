import 'dart:convert';
import 'dart:io';

import 'package:agent_cli/descriptors.dart';
import 'package:agent_cli/read.dart' show TranscriptTurnsRead;
import 'package:karmashala_conversations/store.dart';
import 'package:karmashala_core/util.dart';
import 'package:karmashala_store/database.dart';
import 'package:sqlite3/sqlite3.dart' hide Session;
import 'package:test/test.dart';

import 'support/seed.dart';

/// A clock that only moves when a test moves it.
class _FixedClock implements Clock {
  _FixedClock(this.now);

  DateTime now;

  @override
  DateTime nowUtc() => now;
}

/// An [AppDatabase] that records every statement it is asked to run.
///
/// The same shape `store_slot_cost_test.dart` uses, and for the same reason:
/// `package:sqlite3` is synchronous and on the isolate that draws, so a
/// statement is frame time. Counted, never timed.
class _CountingDatabase extends AppDatabase {
  _CountingDatabase() : super(sqlite3.openInMemory());

  final List<String> statements = [];

  void reset() => statements.clear();

  @override
  List<Map<String, Object?>> query(
    String sql, [
    List<Object?> params = const [],
  ]) {
    statements.add(sql);
    return super.query(sql, params);
  }

  @override
  void execute(String sql, [List<Object?> params = const []]) {
    statements.add(sql);
    super.execute(sql, params);
  }
}

String _line(Map<String, Object?> json) => '${jsonEncode(json)}\n';

void main() {
  late Directory dir;
  late _CountingDatabase db;
  late ConversationIndexDao dao;
  late _FixedClock clock;
  late ConversationIndexer indexer;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('conversation_indexer_');
    db = _CountingDatabase();
    dao = ConversationIndexDao(db);
    clock = _FixedClock(DateTime.utc(2026, 9, 8, 12));
    indexer = ConversationIndexer(dao: dao, clock: clock);
  });
  tearDown(() {
    db.close();
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows keeps a handle on a file a failing test left open.
    }
  });

  String claudeTranscript(String name, List<String> lines) {
    final path = '${dir.path}/$name';
    File(path).writeAsStringSync(lines.join());
    return path;
  }

  Future<bool> index(String path, {String id = 'c1'}) =>
      indexer.indexConversation(
        conversationId: id,
        cli: AgentIds.claudeCode,
        filePath: path,
      );

  group('what is searchable', () {
    test('a user turn and an agent turn, and nothing else', () async {
      final path = claudeTranscript('c1.jsonl', [
        _line({
          'type': 'user',
          'message': {'role': 'user', 'content': 'should we memoise parsing'},
        }),
        _line({
          'type': 'assistant',
          'message': {
            'content': [
              {'type': 'text', 'text': 'yes, keyed on the transcript mtime'},
            ],
          },
        }),
      ]);

      await index(path);

      expect(dao.search('memoise').single.role, 'user');
      expect(dao.search('mtime').single.role, 'agent');
    });

    test('a tool call and its output are NOT searchable', () async {
      // The requirement, and the reason this beats grep: searching a filename
      // must return the messages that *discussed* it, not every run that
      // touched it. Both halves of a call are checked — the command line the
      // model wrote, and the bytes the tool answered with.
      final path = claudeTranscript('c1.jsonl', [
        _line({
          'type': 'assistant',
          'message': {
            'content': [
              {
                'type': 'tool_use',
                'id': 't1',
                'name': 'Bash',
                'input': {'command': 'grep -rn caramelise lib/'},
              },
            ],
          },
        }),
        _line({
          'type': 'user',
          'message': {
            'content': [
              {
                'type': 'tool_result',
                'tool_use_id': 't1',
                'content': 'lib/pudding.dart:3: caramelise the sugar',
              },
            ],
          },
        }),
      ]);

      await index(path);

      expect(dao.search('caramelise'), isEmpty);
      expect(dao.search('pudding.dart'), isEmpty);
      expect(dao.turnCountFor('c1'), 0);
    });

    test('a thinking block is NOT searchable', () async {
      // The model working, not anybody's decision. Two gates hold this:
      // `readCliTranscript` never emits a thinking block as a turn, and
      // `kIndexedTranscriptRoles` would exclude it if it ever did.
      final path = claudeTranscript('c1.jsonl', [
        _line({
          'type': 'assistant',
          'message': {
            'content': [
              {'type': 'thinking', 'thinking': 'perhaps blancmange instead'},
              {'type': 'text', 'text': 'the answer is a trifle'},
            ],
          },
        }),
      ]);

      await index(path);

      expect(dao.search('blancmange'), isEmpty);
      expect(dao.search('trifle'), hasLength(1));
    });

    test('the ordinal is the position in the parsed transcript', () async {
      final path = claudeTranscript('c1.jsonl', [
        _line({
          'type': 'user',
          'message': {'role': 'user', 'content': 'first'},
        }),
        _line({
          'type': 'assistant',
          'message': {
            'content': [
              {'type': 'tool_use', 'id': 't1', 'name': 'Bash'},
            ],
          },
        }),
        _line({
          'type': 'assistant',
          'message': {
            'content': [
              {'type': 'text', 'text': 'afterwards'},
            ],
          },
        }),
      ]);

      await index(path);

      // 2, not 1: the tool row is counted, so the number lines up with what the
      // chat view renders rather than with the rows the index happens to hold.
      expect(dao.search('afterwards').single.ordinal, 2);
    });

    test("Antigravity's store yields nothing, and does not throw", () async {
      final path = claudeTranscript('agy.db', ['not a transcript at all']);
      final wrote = await indexer.indexConversation(
        conversationId: 'c1',
        cli: AgentIds.antigravity,
        filePath: path,
      );
      expect(wrote, isTrue);
      expect(dao.turnCountFor('c1'), 0);
    });
  });

  group('cost', () {
    test('an idle indexer does nothing, and asks for no store', () async {
      var scans = 0;
      expect(indexer.hasWork, isFalse);
      db.reset();

      expect(
        await indexer.drain((cli, id) async {
          scans++;
          return null;
        }),
        0,
      );

      expect(scans, 0, reason: 'nothing wanted must not buy a store walk');
      expect(db.statements, isEmpty, reason: 'and no statement either');
      expect(indexer.parses, 0);
    });

    test('a transcript that has not moved costs one SELECT, no read', () async {
      final path = claudeTranscript('c1.jsonl', [
        _line({
          'type': 'user',
          'message': {'role': 'user', 'content': 'the decision'},
        }),
      ]);
      await index(path);

      db.reset();
      indexer.parses = 0;
      expect(await index(path), isFalse);

      expect(indexer.skips, 1);
      expect(indexer.parses, 0, reason: 'the watermark answered');
      expect(db.statements, hasLength(1));
      expect(db.statements.single, startsWith('SELECT'));
    });

    test('a transcript that grew adds its new rows to the old', () async {
      final first = _line({
        'type': 'user',
        'message': {'role': 'user', 'content': 'the first thing'},
      });
      final path = claudeTranscript('c1.jsonl', [first]);
      await index(path);

      File(path).writeAsStringSync(
        first +
            _line({
              'type': 'assistant',
              'message': {
                'content': [
                  {'type': 'text', 'text': 'the second thing'},
                ],
              },
            }),
      );
      expect(await index(path), isTrue);

      expect(dao.turnCountFor('c1'), 2);
      expect(dao.search('second'), hasLength(1));
      expect(dao.search('first'), hasLength(1), reason: 'kept, not doubled');
      expect(indexer.appends, 1);
    });

    test('a want is one map entry until it is drained', () async {
      final path = claudeTranscript('c1.jsonl', [
        _line({
          'type': 'user',
          'message': {'role': 'user', 'content': 'queued'},
        }),
      ]);
      db.reset();
      indexer.want('c1', cli: AgentIds.claudeCode, filePath: path);

      expect(db.statements, isEmpty, reason: 'wanting costs nothing');
      expect(indexer.hasWork, isTrue);

      var scans = 0;
      await indexer.drain((cli, id) async {
        scans++;
        return null;
      });

      expect(scans, 0, reason: 'a want with its own path needs no store');
      expect(dao.search('queued'), hasLength(1));
      expect(indexer.hasWork, isFalse, reason: 'and the queue is empty after');
    });

    test('a want with an agent and no path asks its store once', () async {
      final path = claudeTranscript('c1.jsonl', [
        _line({
          'type': 'user',
          'message': {'role': 'user', 'content': 'adopted just now'},
        }),
      ]);
      indexer.want('c1', cli: AgentIds.claudeCode);

      final asked = <String>[];
      await indexer.drain((cli, id) async {
        asked.add('$cli/$id');
        return path;
      });

      expect(asked, ['${AgentIds.claudeCode}/c1']);
      expect(dao.search('adopted'), hasLength(1));
    });

    test('a bare want takes its agent from the session row', () async {
      Seed(db)
        ..workspace()
        ..session('s1', externalSessionId: 'c1');
      final path = claudeTranscript('c1.jsonl', [
        _line({
          'type': 'user',
          'message': {'role': 'user', 'content': 'launched here'},
        }),
      ]);
      indexer.want('c1');

      final asked = <String>[];
      await indexer.drain((cli, id) async {
        asked.add('$cli/$id');
        return path;
      });

      expect(asked, ['${AgentIds.claudeCode}/c1']);
      expect(dao.search('launched'), hasLength(1));
    });

    test('a path the imported history recorded needs no store', () async {
      final path = claudeTranscript('c1.jsonl', [
        _line({
          'type': 'user',
          'message': {'role': 'user', 'content': 'imported earlier'},
        }),
      ]);
      Seed(db)
        ..workspace()
        ..importedSession('c1', path);
      indexer.want('c1');

      var scans = 0;
      await indexer.drain((cli, id) async {
        scans++;
        return null;
      });

      expect(scans, 0, reason: 'the record already says where it is');
      expect(dao.search('imported'), hasLength(1));
    });

    test('a want nothing names an agent for is dropped unasked', () async {
      indexer.want('stranger');

      var scans = 0;
      await indexer.drain((cli, id) async {
        scans++;
        return null;
      });

      expect(scans, 0);
      expect(indexer.hasWork, isFalse);
    });

    test('a want the store cannot name is dropped, not retried', () async {
      indexer.want('gone', cli: AgentIds.claudeCode);

      var scans = 0;
      Future<String?> locate(String cli, String id) async {
        scans++;
        return null;
      }

      await indexer.drain(locate);
      await indexer.drain(locate);

      // One look, not two: keeping the want would make every later drain walk
      // the stores for a conversation they may never name.
      expect(scans, 1);
      expect(indexer.hasWork, isFalse);
    });

    test('a store that cannot be read drops the want too', () async {
      indexer.want('gone', cli: AgentIds.claudeCode);

      var scans = 0;
      Future<String?> locate(String cli, String id) async {
        scans++;
        throw const FileSystemException('unreachable share');
      }

      expect(await indexer.drain(locate), 0);
      await indexer.drain(locate);

      expect(scans, 1);
      expect(indexer.hasWork, isFalse);
      // Dropped, but not forgotten as a gap: search says it could not read.
      expect(indexer.unreadable, {'gone'});
    });
  });

  group('degrading the way the reader does', () {
    test('a transcript whose lines stop parsing yields fewer rows', () async {
      final path = claudeTranscript('c1.jsonl', [
        _line({
          'type': 'user',
          'message': {'role': 'user', 'content': 'still readable'},
        }),
        'a line from a format we do not know\n',
        '{"type":"user","message":{"content":\n',
        _line({
          'type': 'user',
          'message': {'role': 'user', 'content': 'also'},
        }),
      ]);

      await index(path);

      expect(dao.turnCountFor('c1'), 2);
      expect(dao.search('readable'), hasLength(1));
    });

    test('a transcript that stops parsing keeps yesterday rows', () async {
      final path = claudeTranscript('c1.jsonl', [
        _line({
          'type': 'user',
          'message': {'role': 'user', 'content': 'the old decision'},
        }),
      ]);
      await index(path);

      // The version bump this file exists for: the format changed and nothing
      // parses any more. Yesterday's rows are a better answer than none.
      File(path).writeAsStringSync('{"v":2,"turns":[{"kind":"say"}]}\n');
      clock.now = clock.now.add(const Duration(hours: 3));
      expect(await index(path), isFalse);

      expect(dao.search('decision'), hasLength(1));
      // And the reading is re-dated, so nothing re-parses it to learn the
      // same nothing.
      expect(dao.stateFor('c1')!.indexedAt, clock.now);
      indexer.parses = 0;
      await index(path);
      expect(indexer.parses, 0);
    });

    test('a transcript that is gone keeps its rows', () async {
      final path = claudeTranscript('c1.jsonl', [
        _line({
          'type': 'user',
          'message': {'role': 'user', 'content': 'the worktree decision'},
        }),
      ]);
      await index(path);
      File(path).deleteSync();

      expect(await index(path), isFalse);

      // §20: the stored path is state, whether it resolves is a measurement,
      // and a conversation does not leave the index because a measurement
      // failed today.
      expect(dao.search('worktree'), hasLength(1));
    });

    test('an unreadable transcript is an empty parse, not a throw', () async {
      indexer = ConversationIndexer(
        dao: dao,
        clock: clock,
        read: (path, cli, {from}) =>
            Future.error(const FileSystemException('locked')),
      );

      expect(
        await indexer.indexConversation(
          conversationId: 'c1',
          cli: AgentIds.claudeCode,
          filePath: '${dir.path}/never.jsonl',
        ),
        isTrue,
      );
      expect(dao.turnCountFor('c1'), 0);
      expect(indexer.unreadable, {'c1'});
    });

    test(
      'a read that works again clears the conversation as unreadable',
      () async {
        var fail = true;
        indexer = ConversationIndexer(
          dao: dao,
          clock: clock,
          read: (path, cli, {from}) => fail
              ? Future.error(const FileSystemException('locked'))
              : Future.value(TranscriptTurnsRead.nothing),
          stat: (_) async => (modifiedAt: null, size: null),
        );
        Future<bool> read() => indexer.indexConversation(
          conversationId: 'c1',
          cli: AgentIds.claudeCode,
          filePath: '${dir.path}/c1.jsonl',
        );
        await read();
        expect(indexer.unreadable, {'c1'});
        fail = false;
        await read();
        expect(indexer.unreadable, isEmpty);
      },
    );

    for (final throws in [true, false]) {
      test('a read that fails (${throws ? 'thrown' : 'empty'}) is tried '
          'again though the file has not moved since', () async {
        String said(String text) => _line({
          'type': 'user',
          'message': {'role': 'user', 'content': text},
        });
        final old = claudeTranscript('c1.jsonl', [said('the first word')]);
        final fresh = claudeTranscript('c2.jsonl', [said('the only word')]);
        await index(old);
        File(
          old,
        ).writeAsStringSync(said('a later word'), mode: FileMode.append);

        final locked = ConversationIndexer(
          dao: dao,
          clock: clock,
          read: (path, cli, {from}) async => throws
              ? throw const FileSystemException('locked')
              : TranscriptTurnsRead.nothing,
        );
        for (final (id, path) in [('c1', old), ('c2', fresh)]) {
          await locked.indexConversation(
            conversationId: id,
            cli: AgentIds.claudeCode,
            filePath: path,
          );
        }
        expect(dao.search('first'), hasLength(1));

        for (final (id, path) in [('c1', old), ('c2', fresh)]) {
          await indexer.indexConversation(
            conversationId: id,
            cli: AgentIds.claudeCode,
            filePath: path,
          );
        }
        expect(dao.search('later'), hasLength(1));
        expect(dao.search('only'), hasLength(1));
        expect(indexer.appends, 1, reason: 'the resume point still stood');
      });
    }

    test('a stat that cannot answer leaves no watermark', () async {
      final path = claudeTranscript('c1.jsonl', [
        _line({
          'type': 'user',
          'message': {'role': 'user', 'content': 'unstattable'},
        }),
      ]);
      indexer = ConversationIndexer(
        dao: dao,
        clock: clock,
        stat: (_) async => (modifiedAt: null, size: null),
      );

      await index(path);
      await index(path);

      // Both passes open the file: an unknown watermark is not a match, so a
      // transcript we cannot measure is looked at rather than assumed
      // unchanged. The second only from where the first stopped, though.
      expect(indexer.parses, 1);
      expect(indexer.appends, 1);
      expect(indexer.skips, 0);
      expect(dao.search('unstattable'), hasLength(1));
    });
  });

  group('incremental', () {
    String userLine(String text) => _line({
      'type': 'user',
      'message': {'role': 'user', 'content': text},
    });
    String toolLines(int i) =>
        _line({
          'type': 'assistant',
          'message': {
            'content': [
              {
                'type': 'tool_use',
                'id': 't$i',
                'name': 'Bash',
                'input': {'command': 'cat big-$i.log'},
              },
            ],
          },
        }) +
        _line({
          'type': 'user',
          'message': {
            'content': [
              {
                'type': 'tool_result',
                'tool_use_id': 't$i',
                'content': 'x' * 4000,
              },
            ],
          },
        });

    test('a grown transcript is read only past where it stopped', () async {
      final history = [
        for (var i = 0; i < 50; i++) userLine('turn $i') + toolLines(i),
      ].join();
      final path = claudeTranscript('c1.jsonl', [history]);
      await index(path);
      final before = indexer.bytesRead;
      expect(before, File(path).lengthSync());

      final appended = userLine('the stripe webhook decision');
      File(path).writeAsStringSync(appended, mode: FileMode.append);
      expect(await index(path), isTrue);

      // The whole claim in one number: the second read cost the append, not
      // the 200 KB of history before it.
      expect(indexer.bytesRead - before, utf8.encode(appended).length);
      expect(indexer.parses, 1);
      expect(indexer.appends, 1);
      expect(dao.search('stripe').single.ordinal, 100);
      expect(dao.turnCountFor('c1'), 51);
    });

    test('the resume point outlives the indexer that wrote it', () async {
      final path = claudeTranscript('c1.jsonl', [userLine('before restart')]);
      await index(path);
      File(
        path,
      ).writeAsStringSync(userLine('after restart'), mode: FileMode.append);

      // A fresh indexer on the same database: what an app restart is.
      final restarted = ConversationIndexer(dao: dao, clock: clock);
      await restarted.indexConversation(
        conversationId: 'c1',
        cli: AgentIds.claudeCode,
        filePath: path,
      );

      expect(restarted.parses, 0);
      expect(restarted.appends, 1);
      expect(dao.turnCountFor('c1'), 2);
    });

    test('a rewritten transcript is read whole and replaces', () async {
      final path = claudeTranscript('c1.jsonl', [
        userLine('the abandoned plan'),
        userLine('more of it'),
      ]);
      await index(path);

      // Longer than before and different from its first byte: only the
      // identifying bytes can tell this from an append.
      File(path).writeAsStringSync(
        userLine('a completely different conversation') +
            userLine('with its own history') +
            userLine('and a third turn'),
      );
      expect(await index(path), isTrue);

      expect(indexer.parses, 2);
      expect(indexer.appends, 0);
      expect(dao.search('abandoned'), isEmpty);
      expect(dao.turnCountFor('c1'), 3);
    });

    test('a conversation read from a new path starts over', () async {
      final old = claudeTranscript('old.jsonl', [
        userLine('one'),
        userLine('two'),
      ]);
      await index(old);
      final moved = claudeTranscript('moved.jsonl', [
        userLine('one'),
        userLine('two'),
        userLine('three'),
      ]);

      await index(moved);

      // An offset into one file says nothing about another, even one that
      // happens to begin the same way.
      expect(indexer.parses, 2);
      expect(indexer.appends, 0);
      expect(dao.turnCountFor('c1'), 3);
    });

    test('each turn keeps the time its line was written', () async {
      final path = claudeTranscript('c1.jsonl', [
        _line({
          'type': 'user',
          'timestamp': '2026-09-20T08:30:00Z',
          'message': {'role': 'user', 'content': 'dated turn'},
        }),
      ]);
      await index(path);

      final hits = dao.rankConversations(
        '"dated"',
        filter: SessionSearchFilter(after: DateTime.utc(2026, 9, 20)),
        limit: 5,
      );
      // No session row names c1, so the rank query drops it; the stored time
      // is read straight off the table instead.
      expect(hits, isEmpty);
      final at = db.query(
        "SELECT at FROM conversation_turns WHERE session_id = 'c1';",
      );
      expect(at.single['at'], '2026-09-20T08:30:00.000Z');
    });
  });
}
