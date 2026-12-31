import 'dart:async';
import 'dart:convert';

import 'package:agent_cli/descriptors.dart';
import 'package:karmashala_agent_status/karmashala_agent_status.dart'
    show SessionMessageTypist;
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart'
    show DataRefused;
import 'package:karmashala_host/karmashala_host.dart';
import 'package:karmashala_host/src/sessions/session_input.dart';
import 'package:karmashala_host/src/sessions/session_queue.dart';
import 'package:karmashala_host/src/status/daemon_agent_status.dart';
import 'package:karmashala_host/src/status/daemon_prompt_answers.dart';
import 'package:karmashala_session/session.dart';
import 'package:karmashala_session_engine/store.dart';
import 'package:karmashala_store/database.dart';
import 'package:test/test.dart';

/// Claude Code's composer as 2.1.358 was seen to work it: Ctrl+S sets the
/// draft aside, and the next send brings it back.
class _Claude {
  _Claude(this.handle);

  final FakePtyHandle handle;
  final sent = <String>[];
  var stashWorks = true;
  String? _stashed;
  var _read = 0;
  var _field = '';

  String get field {
    final text = utf8.decode([for (final w in handle.writes) ...w]);
    for (final key in text.substring(_read).split('')) {
      switch (key) {
        case '\x13' when !stashWorks:
          break;
        case '\x13' when _field.isEmpty:
          _field = _stashed ?? '';
          _stashed = null;
        case '\x13':
          _stashed = _field;
          _field = '';
        case '\r':
          sent.add(_field);
          _field = _stashed ?? '';
          _stashed = null;
        default:
          _field += key;
      }
    }
    _read = text.length;
    return _field;
  }

  set stashed(String text) => _stashed = text;

  List<String> get rows {
    final text = field;
    return [
      if (_stashed != null) '  medium · /effort · draft stashed',
      '─' * 40,
      text.isEmpty ? '❯' : '❯ $text',
      '─' * 40,
      '  ⏵⏵ auto mode on (shift+tab to cycle)',
    ];
  }
}

/// A person's Send now goes past text left unsent in the agent's terminal,
/// which is set aside for it and comes back.
void main() {
  final t0 = DateTime.utc(2026, 12, 31, 12);
  late AppDatabase database;
  late SessionRegistry registry;
  late FakePtyLauncher launcher;
  late DaemonAgentStatus status;
  late SessionQueue queue;
  late SessionInput input;
  late _Claude claude;

  setUp(() async {
    database = AppDatabase.memory();
    database.execute('PRAGMA foreign_keys = OFF;');
    database.execute(
      'INSERT INTO agent_installations (id, agent_kind, environment_id, '
      'executable_path, created_at, executable_by_user) '
      'VALUES (?, ?, ?, ?, ?, ?);',
      ['a1', AgentIds.claudeCode, 'local', '/bin/claude', '$t0', 1],
    );
    SessionDao(database).insert(
      Session(
        id: 's1',
        repositoryId: 'r1',
        agentInstallationId: 'a1',
        title: 'Fix the cart',
        useWorktree: false,
        status: SessionStatus.running,
        createdAt: t0,
      ),
    );
    launcher = FakePtyLauncher();
    registry = SessionRegistry(launcher: launcher);
    status = DaemonAgentStatus(
      registry: registry,
      database: database,
      publish: (_, _) {},
      interval: const Duration(hours: 1),
    );
    registry.open(
      'karmashala_s1',
      PtySpawnRequest(
        argv: const ['claude'],
        workingDirectory: '/src/shop/api',
        environment: const {},
        columns: 120,
        rows: 30,
      ),
    );
    claude = _Claude(launcher.handles.last);
    status.tick();
    final typist = SessionMessageTypist(
      readScreen: (_) => claude.rows,
      markersFor: (_) => const ['❯'],
      type: (id, text) => status.typeAsServer(id, utf8.encode(text)),
      press: (id, keys) => status.typeAsServer(id, utf8.encode(keys)),
      poll: const Duration(milliseconds: 1),
      settle: const Duration(milliseconds: 2),
    );
    String? held(String id) => heldTypedInput(
      status.runningSessionOf(id)!.input.unsent,
      rows: typist.readScreen(id),
      markers: typist.markersFor(id),
    );
    var n = 0;
    queue = SessionQueue(
      dao: SessionQueueDao(database),
      status: status,
      inputHeld: held,
      inputRecheck: const Duration(milliseconds: 5),
      newId: () => 'q${++n}',
      now: () => t0,
    );
    input = SessionInput(
      prompts: DaemonPromptAnswers(status: status, database: database),
      typist: typist,
      queue: queue,
      inputHeld: held,
      draftPatience: const Duration(milliseconds: 100),
    );
    queue.start();
  });

  tearDown(() async {
    await queue.close();
    await status.close();
    for (final handle in launcher.handles) {
      handle.finish(0);
    }
    await registry.shutdown();
    database.close();
  });

  void typedByPerson(String text) {
    final session = status.runningSessionOf('s1')!;
    session.input.typed(utf8.encode(text));
    claude.handle.write(utf8.encode(text));
  }

  Future<String> queued(String text) async {
    queue.admit('s1', text, origin: QueuedMessageOrigin.app, asTyping: true);
    await pumpEventQueue();
    final waiting = queue.list('s1').last;
    expect(waiting.hold?.kind, QueueHoldKind.typedInput);
    return waiting.id;
  }

  test('Send now goes past a draft, which is back after it and still '
      'holds what is sent on its own', () async {
    typedByPerson('half a thought');
    final id = await queued('run the tests');

    final row = await queue.sendNow('s1', id);

    expect(row.state, QueuedMessageState.delivered);
    expect(claude.sent, ['run the tests']);
    expect(claude.field, 'half a thought');
    await queued('and the next one');
    expect(claude.sent, ['run the tests']);
  });

  test('Send all goes past it too, as one message', () async {
    typedByPerson('half a thought');
    await queued('first');
    await queued('second');
    await queue.sendAll('s1');
    expect(claude.sent, ['first\n\nsecond']);
    expect(claude.field, 'half a thought');
  });

  test('an agent that keeps the draft refuses the send, nothing typed over '
      'it', () async {
    claude.stashWorks = false;
    typedByPerson('half a thought');
    final id = await queued('run the tests');
    await expectLater(queue.sendNow('s1', id), throwsA(isA<DataRefused>()));
    expect(claude.sent, isEmpty);
    expect(claude.field, 'half a thought');
  });

  test('a draft the person set aside themselves is never replaced', () async {
    claude.stashed = 'an older draft';
    typedByPerson('half a thought');
    final id = await queued('run the tests');
    await expectLater(queue.sendNow('s1', id), throwsA(isA<DataRefused>()));
    expect(claude.field, 'half a thought');
    expect(claude._stashed, 'an older draft');
  });

  test(
    'a send refused before anything is typed brings the draft back',
    () async {
      typedByPerson('half a thought');
      final id = await queued('run the tests');
      queue.deliver = (_, _) async => throw const DataRefused.notFound('gone');
      await expectLater(queue.sendNow('s1', id), throwsA(isA<DataRefused>()));
      expect(claude.field, 'half a thought');
    },
  );
}
