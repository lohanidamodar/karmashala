import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agent_cli/descriptors.dart'
    show
        AcpLaunchSpec,
        AgentActivityStatus,
        AgentStatusSource,
        AgentWaitKind,
        PermissionRisk;
import 'package:karmashala_acp/karmashala_acp.dart'
    show
        AcpMethods,
        AcpRpcError,
        AgentMessageChunk,
        AuthMethod,
        ConfigOption,
        ConfigOptionUpdate,
        ConfigSelectOption,
        ContentBlock,
        JsonRpcErrorCodes,
        PermissionCancelled,
        PermissionOutcome,
        PermissionSelected,
        SessionMode,
        SessionModeState,
        StopReason,
        ToolCallStatus,
        ToolCallUpdate,
        ToolCallLocation,
        ToolKind;
import 'package:karmashala_acp/testing.dart';
import 'package:karmashala_agent_status/karmashala_agent_status.dart'
    show SessionPromptRefusal;
import 'package:karmashala_host/src/acp/acp_extensions.dart';
import 'package:karmashala_host/src/acp/acp_login_required.dart';
import 'package:karmashala_host/src/acp/acp_path_scope.dart';
import 'package:karmashala_host/src/acp/acp_session_runtime.dart';
import 'package:karmashala_host/src/acp/acp_transport.dart';
import 'package:karmashala_host/src/acp/acp_usage_limit.dart'
    show kProtocolUsageLimitReason;
import 'package:karmashala_host_protocol/protocol.dart';
import 'package:karmashala_session_engine/store.dart';
import 'package:karmashala_store/database.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'acp_fixture.dart';

/// The server's ACP runtime against a scripted agent over in-memory streams
/// (design C4): the conversation as rows, the status as the agent's word,
/// permissions and files answered as the client.
void main() {
  late AppDatabase database;
  late Directory temp;
  late RecordingHost host;

  setUp(() {
    database = AppDatabase.memory();
    database.execute('PRAGMA foreign_keys = OFF;');
    temp = Directory.systemTemp.createTempSync('acp_runtime_test');
    host = RecordingHost();
  });

  tearDown(() {
    database.close();
    temp.deleteSync(recursive: true);
  });

  List<SessionMessage> rows() => SessionMessageDao(database).listAfter('s1');

  List<AgentActivityStatus> statuses() => [
    for (final report in host.statuses) report.status,
  ];

  test('a new session writes the user row and coalesces chunks into one '
      'agent row, told to the transcripts after every write', () async {
    final process = FakeAcpProcess(
      FakeAcpAgent(
        turns: [
          const FakeTurn([
            FakeStep.thought('Let me look.', messageId: 'a1'),
            FakeStep.message('Hello', messageId: 'a1'),
            FakeStep.message(' there.', messageId: 'a1'),
          ]),
        ],
      ),
    );
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: temp.path,
      host: host,
      mcpUrl: 'http://127.0.0.1:1234/mcp/tok',
    );
    final outcome = await runtime.start();
    expect(outcome.agentSessionId, 'fake-session');
    expect(outcome.resumed, isFalse);
    expect(outcome.notices, isEmpty);
    // What `initialize` announced, and what `session/new` was handed.
    expect(process.agent.initializeParams!['clientInfo'], {
      'name': 'Karmashala',
      'version': kHostVersion,
    });
    expect(process.agent.initializeParams!['clientCapabilities'], {
      'fs': {'readTextFile': true, 'writeTextFile': true},
      'terminal': false,
      'auth': {'terminal': true},
    });
    final created = process.agent.newSessionParams.single;
    expect(created['cwd'], temp.path);
    expect(created['mcpServers'], [
      {
        'type': 'http',
        'name': 'karmashala',
        'url': 'http://127.0.0.1:1234/mcp/tok',
        'headers': <Object?>[],
      },
    ]);

    await runtime.send('Say hello');
    expect(await runtime.awaitTurn(), StopReason.endTurn);

    final written = rows();
    expect(written.map((r) => r.role), [
      SessionMessageRole.user,
      SessionMessageRole.agent,
    ]);
    expect(written[0].text, 'Say hello');
    expect(written[1].text, 'Hello there.');
    expect(written[1].thinking, 'Let me look.');
    expect(written[1].messageId, 'a1');
    expect(host.messagesChangedCount, greaterThanOrEqualTo(2));
    expect(host.prompts, ['Say hello']);
    expect(statuses(), [
      AgentActivityStatus.idle,
      AgentActivityStatus.working,
      AgentActivityStatus.idle,
    ]);
    expect(host.statuses.last.source, AgentStatusSource.protocol);
    expect(host.statuses.last.sessionId, 'fake-session');
    expect(runtime.tailText(10), ['You: Say hello', 'Agent: Hello there.']);
    await runtime.stop();
  });

  test('a tool call becomes a tool row, patched by id to completed', () async {
    final process = FakeAcpProcess(
      FakeAcpAgent(
        turns: [
          const FakeTurn([
            FakeStep.message('Reading.'),
            FakeStep.toolCall(
              toolCallId: 'c1',
              title: 'Read notes.txt',
              kind: ToolKind.read,
              rawInput: {'path': 'notes.txt'},
              rawOutput: 'the notes',
            ),
            FakeStep.message('Done.'),
          ]),
        ],
      ),
    );
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: temp.path,
      host: host,
    );
    await runtime.start();
    await runtime.send('Read it');
    await runtime.awaitTurn();

    final written = rows();
    expect(written.map((r) => r.role), [
      SessionMessageRole.user,
      SessionMessageRole.agent,
      SessionMessageRole.tool,
      SessionMessageRole.agent,
    ]);
    final tool = jsonDecode(written[2].toolJson!) as Map;
    expect(tool['toolCallId'], 'c1');
    expect(tool['title'], 'Read notes.txt');
    expect(tool['kind'], 'read');
    expect(tool['status'], 'completed');
    expect(tool['rawInput'], {'path': 'notes.txt'});
    expect(tool['rawOutput'], 'the notes');
    // The tool call closed the first agent row; the second is a new row.
    expect(written[1].text, 'Reading.');
    expect(written[3].text, 'Done.');
    await runtime.stop();
  });

  test('a permission request is a waiting status naming the call; the '
      'approval answers the agent, and the turn runs on to idle', () async {
    final process = FakeAcpProcess(
      FakeAcpAgent(
        turns: [
          const FakeTurn([
            FakeStep.toolCall(
              toolCallId: 'c1',
              title: 'Edit main.dart',
              kind: ToolKind.edit,
              rawInput: {'file_path': 'lib/main.dart'},
              locations: [ToolCallLocation('lib/main.dart', line: 3)],
              permissionOptions: fakePermissionOptions,
            ),
            FakeStep.message('Edited.'),
          ]),
        ],
      ),
    );
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: temp.path,
      host: host,
      risk: PermissionRisk.ask,
    );
    await runtime.start();
    await runtime.send('Fix it');
    await pump();
    expect(runtime.hasOpenPermission, isTrue);
    expect(runtime.pendingToolCallId, 'c1');
    final waiting = host.statuses.last;
    expect(waiting.status, AgentActivityStatus.awaitingApproval);
    expect(waiting.waiting, AgentWaitKind.approval);
    expect(waiting.hasOpenPrompt, isTrue);
    expect(waiting.toolAsk?.toolName, 'Edit main.dart');
    expect(waiting.toolAsk?.toolUseId, 'c1');
    expect(waiting.toolAsk?.input, {'file_path': 'lib/main.dart'});
    expect(waiting.waitingSince, isNotNull);
    // The edit's checkpoint was noted as the call was announced.
    expect(host.touched, ['lib/main.dart']);

    final answer = await runtime.answerPermission(approve: true);
    expect(answer.answered, 'Allow');
    expect(answer.granted, isTrue);
    expect(answer.effect, contains('Edit main.dart'));
    expect(host.settledCalls, 1);
    expect(host.statuses.last.status, AgentActivityStatus.working);
    expect(await runtime.awaitTurn(), StopReason.endTurn);
    expect(process.agent.permissionOutcomes, [
      const PermissionSelected('allow'),
    ]);
    expect(statuses(), [
      AgentActivityStatus.idle,
      AgentActivityStatus.working,
      AgentActivityStatus.awaitingApproval,
      AgentActivityStatus.working,
      AgentActivityStatus.idle,
    ]);
    final tool = jsonDecode(rows()[1].toolJson!) as Map;
    expect(tool['status'], 'completed');
    await runtime.stop();
  });

  test('a rejection chooses the reject option, and an answer with nothing '
      'open is refused', () async {
    final process = FakeAcpProcess(
      FakeAcpAgent(
        turns: [
          const FakeTurn([
            FakeStep.toolCall(
              toolCallId: 'c1',
              title: 'Run rm -rf',
              kind: ToolKind.execute,
              permissionOptions: fakePermissionOptions,
            ),
          ]),
        ],
      ),
    );
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: temp.path,
      host: host,
    );
    await runtime.start();
    await expectLater(
      runtime.answerPermission(approve: true),
      throwsA(isA<SessionPromptRefusal>()),
    );
    await runtime.send('Clean up');
    await pump();
    final answer = await runtime.answerPermission(approve: false);
    expect(answer.answered, 'Reject');
    expect(answer.granted, isFalse);
    await runtime.awaitTurn();
    expect(process.agent.permissionOutcomes, [
      const PermissionSelected('reject'),
    ]);
    final tool = jsonDecode(rows()[1].toolJson!) as Map;
    expect(tool['status'], 'failed');
    await runtime.stop();
  });

  group('concurrent permission requests', () {
    late FakeAcpProcess process;
    late AcpSessionRuntime runtime;

    Future<PermissionOutcome> ask(
      String toolCallId, {
      ToolKind kind = ToolKind.edit,
      Future<void>? withdrawn,
    }) async {
      final answer = await process.agent.peer.call(
        AcpMethods.sessionRequestPermission,
        {
          'sessionId': 'fake-session',
          'toolCall': ToolCallUpdate(
            toolCallId: toolCallId,
            isNew: true,
            title: 'Tool $toolCallId',
            kind: kind,
            status: ToolCallStatus.pending,
          ).toToolCallJson(),
          'options': [for (final o in fakePermissionOptions) o.toJson()],
        },
        withdrawn: withdrawn,
      );
      return PermissionOutcome.fromJson(
        Map<String, Object?>.from((answer! as Map)['outcome'] as Map),
      );
    }

    setUp(() async {
      process = FakeAcpProcess(
        FakeAcpAgent(
          turns: const [
            FakeTurn([FakeStep.waitForCancel()]),
          ],
        ),
      );
      runtime = runtimeOver(
        process,
        database: database,
        workingDirectory: temp.path,
        host: host,
        risk: PermissionRisk.ask,
      );
      await runtime.start();
      await runtime.send('Go');
      await pump();
    });

    tearDown(() => runtime.stop());

    test('two asks are answered in order, the second shown once the first '
        'is answered', () async {
      final a = ask('a');
      final b = ask('b');
      await pump();
      expect(runtime.pendingToolCallId, 'a');
      expect(host.statuses.last.toolAsk?.toolUseId, 'a');

      await runtime.answerPermission(approve: true);
      expect(await a, const PermissionSelected('allow'));
      expect(runtime.pendingToolCallId, 'b');
      expect(host.statuses.last.status, AgentActivityStatus.awaitingApproval);
      expect(host.statuses.last.toolAsk?.toolUseId, 'b');

      await runtime.answerPermission(approve: false, toolCallId: 'b');
      expect(await b, const PermissionSelected('reject'));
      expect(runtime.hasOpenPermission, isFalse);
      expect(host.statuses.last.status, AgentActivityStatus.working);
    });

    test('answering by tool call id picks the queued one', () async {
      final a = ask('a');
      final b = ask('b');
      await pump();
      await runtime.answerPermission(approve: true, toolCallId: 'b');
      expect(await b, const PermissionSelected('allow'));
      expect(runtime.pendingToolCallId, 'a');
      await runtime.answerPermission(approve: true);
      expect(await a, const PermissionSelected('allow'));
    });

    test('a withdrawal of the queued ask leaves the shown one open', () async {
      final withdraw = Completer<void>();
      final a = ask('a');
      final b = ask('b', withdrawn: withdraw.future);
      await pump();
      final shown = host.statuses.length;
      withdraw.complete();
      // The peer ends a withdrawn call as cancelled.
      await expectLater(b, throwsA(isA<AcpRpcError>()));
      await pump();
      expect(runtime.pendingToolCallId, 'a');
      expect(host.statuses.length, shown);
      await runtime.answerPermission(approve: true);
      expect(await a, const PermissionSelected('allow'));
      expect(runtime.hasOpenPermission, isFalse);
    });

    test(
      'an auto-answered read beside an open ask does not disturb it',
      () async {
        final a = ask('a');
        await pump();
        final shown = host.statuses.length;
        expect(
          await ask('r', kind: ToolKind.read),
          const PermissionSelected('allow'),
        );
        expect(runtime.pendingToolCallId, 'a');
        expect(host.statuses.length, shown);
        await runtime.answerPermission(approve: true);
        expect(await a, const PermissionSelected('allow'));
      },
    );

    test('background updates keep the open approval visible', () async {
      runtime.cancel();
      await runtime.awaitTurn();
      Future<void> background(List<String> work) async {
        process.agent.peer.notify(AcpMethods.sessionUpdate, {
          'sessionId': 'fake-session',
          'update': {
            'sessionUpdate': AcpExtensions.agentTurn,
            'state': work.isEmpty ? 'ended' : 'started',
            'inFlight': work,
          },
        });
        await pump();
      }

      await background(['build', 'test']);
      final answer = ask('edit');
      await pump();
      expect(host.statuses.last.toolAsk?.toolUseId, 'edit');
      await background(['test']);
      expect(runtime.pendingToolCallId, 'edit');
      expect(host.statuses.last.toolAsk?.toolUseId, 'edit');
      await background([]);
      expect(host.statuses.last.toolAsk?.toolUseId, 'edit');
      await runtime.answerPermission(approve: false);
      expect(await answer, const PermissionSelected('reject'));
      expect(host.statuses.last.status, AgentActivityStatus.idle);
    });

    test('a cancel answers every open ask', () async {
      final a = ask('a');
      final b = ask('b');
      await pump();
      runtime.cancel();
      expect(host.statuses.last.toolAsk, isNull);
      expect(host.statuses.last.status, AgentActivityStatus.working);
      expect(await a, isA<PermissionCancelled>());
      expect(await b, isA<PermissionCancelled>());
      expect(runtime.hasOpenPermission, isFalse);
      await runtime.awaitTurn();
    });
  });

  test('under autoRun an allow_once option is answered at once', () async {
    final process = FakeAcpProcess(
      FakeAcpAgent(
        turns: [
          const FakeTurn([
            FakeStep.toolCall(
              toolCallId: 'c1',
              title: 'Write out.txt',
              kind: ToolKind.edit,
              permissionOptions: fakePermissionOptions,
            ),
          ]),
        ],
      ),
    );
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: temp.path,
      host: host,
      risk: PermissionRisk.autoRun,
    );
    await runtime.start();
    await runtime.send('Go');
    expect(await runtime.awaitTurn(), StopReason.endTurn);
    expect(process.agent.permissionOutcomes, [
      const PermissionSelected('allow'),
    ]);
    expect(statuses(), isNot(contains(AgentActivityStatus.awaitingApproval)));
    // The edit still waited for its checkpoint.
    expect(host.settledCalls, 1);
    await runtime.stop();
  });

  test(
    'a refusal stop reason is a failed status carrying the reason',
    () async {
      final process = FakeAcpProcess(
        FakeAcpAgent(
          turns: [
            const FakeTurn([
              FakeStep.message('No.'),
            ], stopReason: StopReason.refusal),
          ],
        ),
      );
      final runtime = runtimeOver(
        process,
        database: database,
        workingDirectory: temp.path,
        host: host,
      );
      await runtime.start();
      await runtime.send('Do something bad');
      expect(await runtime.awaitTurn(), StopReason.refusal);
      final last = host.statuses.last;
      expect(last.status, AgentActivityStatus.failed);
      expect(last.failureReason, 'refusal');
      expect(last.evidence.single, contains('refusal'));
      await runtime.stop();
    },
  );

  test('a prompt refused on a usage limit fails with that reason, carrying '
      'only the agent\'s words', () async {
    final process = FakeAcpProcess(
      FakeAcpAgent(
        turns: [
          const FakeTurn(
            [FakeStep.message('Working…')],
            error: FakeTurnError(
              JsonRpcErrorCodes.internalError,
              "You've hit your usage limit. Try again in 2h 5m.",
              data: {'resetsAt': '2026-10-03T14:05:00Z'},
            ),
          ),
          const FakeTurn([], error: FakeTurnError(-32603, 'tool crashed')),
        ],
      ),
    );
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: temp.path,
      host: host,
    );
    await runtime.start();
    await runtime.send('Go on');
    await runtime.awaitTurn();
    final limited = host.statuses.last;
    expect(limited.status, AgentActivityStatus.failed);
    expect(limited.source, AgentStatusSource.protocol);
    expect(limited.failureReason, kProtocolUsageLimitReason);
    expect(limited.evidence, [
      "You've hit your usage limit. Try again in 2h 5m.",
      '{"resetsAt":"2026-10-03T14:05:00Z"}',
    ]);

    // Any other error is the failure it always was.
    await runtime.send('Again');
    await runtime.awaitTurn();
    expect(host.statuses.last.failureReason, 'error -32603');
    await runtime.stop();
  });

  test('a cancel ends the turn cancelled and idle, answering an open '
      'permission request cancelled', () async {
    final process = FakeAcpProcess(
      FakeAcpAgent(
        turns: [
          const FakeTurn([
            FakeStep.message('Working...'),
            FakeStep.toolCall(
              toolCallId: 'c1',
              title: 'Edit a.txt',
              kind: ToolKind.edit,
              permissionOptions: fakePermissionOptions,
            ),
            FakeStep.message('never sent'),
          ]),
        ],
      ),
    );
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: temp.path,
      host: host,
    );
    await runtime.start();
    await runtime.send('Edit');
    await pump();
    expect(runtime.hasOpenPermission, isTrue);
    runtime.cancel();
    expect(await runtime.awaitTurn(), StopReason.cancelled);
    expect(runtime.hasOpenPermission, isFalse);
    expect(runtime.inTurn, isFalse);
    expect(process.agent.cancels, 1);
    expect(host.statuses.last.status, AgentActivityStatus.idle);
    expect(host.statuses.last.detail, 'cancelled');
    expect(rows().map((r) => r.text), ['Edit', 'Working...', '']);
    await runtime.stop();
  });

  test('a cancel the agent ignores ends the turn here after the patience, '
      'says so, and its late answer ends no later turn', () async {
    final stuck = Completer<void>();
    final second = Completer<void>();
    final process = FakeAcpProcess(
      FakeAcpAgent(
        turns: [
          FakeTurn([
            const FakeStep.message('Working...'),
            FakeStep.waitFor(stuck.future),
          ]),
          FakeTurn([
            FakeStep.waitFor(second.future),
            const FakeStep.message('Again.'),
          ]),
        ],
      ),
    );
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: temp.path,
      host: host,
      cancelPatience: const Duration(milliseconds: 100),
    );
    await runtime.start();
    await runtime.send('Go');
    await pump();
    expect(runtime.cancel(), isTrue);
    expect(await runtime.awaitTurn(), StopReason.cancelled);
    expect(process.agent.cancels, 1);
    expect(runtime.inTurn, isFalse);
    expect(host.statuses.last.status, AgentActivityStatus.idle);
    expect(
      rows().where((r) => r.role == SessionMessageRole.notice).single.text,
      contains('did not confirm the stop'),
    );

    await runtime.send('Next');
    await pump();
    stuck.complete();
    await pump();
    expect(runtime.inTurn, isTrue, reason: 'the late answer was the old turn');
    second.complete();
    expect(await runtime.awaitTurn(), StopReason.endTurn);
    expect(rows().any((r) => r.text == 'Again.'), isTrue);
    await runtime.stop();
  });

  test('the process exiting mid-turn fails the turn with its exit code and '
      'stderr, and ends the runtime with that code', () async {
    final process = FakeAcpProcess(
      FakeAcpAgent(
        turns: [
          const FakeTurn([
            FakeStep.message('Starting'),
            FakeStep.waitForCancel(),
          ]),
        ],
      ),
    );
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: temp.path,
      host: host,
    );
    await runtime.start();
    await runtime.send('Go');
    await pump();
    await process.die(3);
    await runtime.awaitTurn();
    final last = host.statuses.last;
    expect(last.status, AgentActivityStatus.failed);
    expect(last.evidence.single, contains('exit code 3'));
    final end = await runtime.ended;
    expect(end, isA<SessionExited>().having((e) => e.exitCode, 'code', 3));
    expect(runtime.lifecycle.hasEnded, isTrue);
    expect(rows().map((r) => r.text), ['Go', 'Starting']);
    await expectLater(
      runtime.send('again'),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('ended'),
        ),
      ),
    );
  });

  test('a second message during a turn is refused in words', () async {
    final process = FakeAcpProcess(
      FakeAcpAgent(
        turns: const [
          FakeTurn([FakeStep.waitForCancel()]),
        ],
      ),
    );
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: temp.path,
      host: host,
    );
    await runtime.start();
    await runtime.send('First');
    await expectLater(
      runtime.send('Second'),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('still working on the last message'),
        ),
      ),
    );
    runtime.cancel();
    await runtime.awaitTurn();
    await runtime.stop();
  });

  test('fs/write_text_file waits for the checkpoint hold, notes the path and '
      'writes under the working directory', () async {
    final process = FakeAcpProcess(
      FakeAcpAgent(
        turns: const [
          FakeTurn([FakeStep.writeFile('out/notes.txt', 'written by agent')]),
        ],
      ),
    );
    host.hold = Completer<void>();
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: temp.path,
      host: host,
    );
    await runtime.start();
    await runtime.send('Write it');
    await settle(const Duration(milliseconds: 50));
    final file = File(p.join(temp.path, 'out', 'notes.txt'));
    expect(file.existsSync(), isFalse, reason: 'held for the checkpoint');
    expect(host.settledCalls, 1);
    host.hold!.complete();
    expect(await runtime.awaitTurn(), StopReason.endTurn);
    expect(file.readAsStringSync(), 'written by agent');
    expect(host.touched, [p.normalize(file.path)]);
    expect(process.agent.fsErrors, isEmpty);
    await runtime.stop();
  });

  test('fs/read_text_file reads under the working directory, by line and '
      'limit, and refuses a path outside it with -32602', () async {
    File(p.join(temp.path, 'a.txt')).writeAsStringSync('one\ntwo\nthree\n');
    final outside = p.join(temp.path, '..', 'elsewhere.txt');
    final process = FakeAcpProcess(
      FakeAcpAgent(
        turns: [
          FakeTurn([
            const FakeStep.readFile('a.txt'),
            const FakeStep.readFile('a.txt', line: 2, limit: 1),
            FakeStep.readFile(outside),
          ]),
        ],
      ),
    );
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: temp.path,
      host: host,
    );
    await runtime.start();
    await runtime.send('Read');
    await runtime.awaitTurn();
    expect(process.agent.readFileResults, ['one\ntwo\nthree\n', 'two']);
    expect(process.agent.fsErrors, hasLength(1));
    final refusal = process.agent.fsErrors.single as AcpRpcError;
    expect(refusal.code, JsonRpcErrorCodes.invalidParams);
    expect(
      refusal.message,
      contains('outside the session\'s working directory'),
    );
    await runtime.stop();
  });

  test('the mode the risk maps to is set after session/new and announced; '
      'a current_mode_update is announced too', () async {
    const modes = SessionModeState(
      currentModeId: 'default',
      availableModes: [
        SessionMode(id: 'plan', name: 'Plan'),
        SessionMode(id: 'default', name: 'Ask'),
        SessionMode(id: 'acceptEdits', name: 'Accept edits'),
      ],
    );
    final process = FakeAcpProcess(
      FakeAcpAgent(
        modes: modes,
        turns: const [
          FakeTurn([FakeStep.mode('plan')]),
        ],
      ),
    );
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: temp.path,
      host: host,
      spec: const AcpLaunchSpec(
        modeNames: {
          PermissionRisk.acceptEdits: ['acceptedits'],
        },
      ),
      risk: PermissionRisk.acceptEdits,
      mcpUrl: 'http://127.0.0.1:1/mcp/t',
    );
    final outcome = await runtime.start();
    expect(outcome.notices, isEmpty);
    expect(process.agent.modeChanges, ['acceptEdits']);
    expect(host.modes.last.currentModeId, 'acceptEdits');
    expect(host.modes.last.availableModes.map((m) => m.id), [
      'plan',
      'default',
      'acceptEdits',
    ]);
    expect(runtime.modes?.currentModeId, 'acceptEdits');

    await runtime.send('Plan instead');
    await runtime.awaitTurn();
    expect(host.modes.last.currentModeId, 'plan');

    await runtime.setMode('default');
    expect(process.agent.modeChanges.last, 'default');
    expect(runtime.modes?.currentModeId, 'default');
    await expectLater(
      runtime.setMode('yolo'),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('offers no mode "yolo"'),
        ),
      ),
    );
    await runtime.stop();
  });

  test(
    'a risk the agent has no mode for leaves its default and says so',
    () async {
      const modes = SessionModeState(
        currentModeId: 'default',
        availableModes: [SessionMode(id: 'default', name: 'Ask')],
      );
      final process = FakeAcpProcess(FakeAcpAgent(modes: modes));
      final runtime = runtimeOver(
        process,
        database: database,
        workingDirectory: temp.path,
        host: host,
        spec: const AcpLaunchSpec(
          modeNames: {
            PermissionRisk.readOnly: ['plan'],
          },
        ),
        risk: PermissionRisk.readOnly,
        mcpUrl: 'http://127.0.0.1:1/mcp/t',
      );
      final outcome = await runtime.start();
      expect(
        outcome.notices.single,
        contains('offers no mode for "Read-only"'),
      );
      expect(process.agent.modeChanges, isEmpty);
      expect(host.modes.single.currentModeId, 'default');
      await runtime.stop();
    },
  );

  group('config options', () {
    const options = [
      ConfigOption(
        id: 'model',
        name: 'Model',
        type: 'select',
        category: 'model',
        currentValue: 'claude-sonnet-5',
        options: [
          ConfigSelectOption(
            value: 'claude-sonnet-5',
            name: 'Claude Sonnet 5',
            description: 'Fast and capable.',
          ),
          ConfigSelectOption(value: 'gpt-6', name: 'GPT-6', group: 'OpenAI'),
        ],
      ),
      ConfigOption(
        id: 'thinking',
        name: 'Extended thinking',
        type: 'boolean',
        currentValue: false,
      ),
    ];

    test('session/new\'s options are announced whole; a set moves the value, '
        'the agent\'s answer is announced, and a value or option not '
        'offered is refused in words', () async {
      final process = FakeAcpProcess(FakeAcpAgent(configOptions: options));
      final runtime = runtimeOver(
        process,
        database: database,
        workingDirectory: temp.path,
        host: host,
        mcpUrl: 'http://127.0.0.1:1/mcp/t',
      );
      await runtime.start();
      final announced = host.configOptions.single;
      expect(announced.sessionId, 's1');
      expect(announced.options.map((o) => o.id), ['model', 'thinking']);
      final model = announced.option('model')!;
      expect(model.isSelect, isTrue);
      expect(model.currentValue, 'claude-sonnet-5');
      expect(model.current?.name, 'Claude Sonnet 5');
      expect(model.choices.map((c) => c.value), ['claude-sonnet-5', 'gpt-6']);
      expect(announced.option('thinking')?.currentValue, false);
      expect(runtime.configOptions, isNotNull);

      await runtime.setConfigOption('model', 'gpt-6');
      expect(process.agent.configChanges.single, {
        'sessionId': 'fake-session',
        'configId': 'model',
        'value': 'gpt-6',
      });
      expect(host.configOptions.last.option('model')?.currentValue, 'gpt-6');
      expect(runtime.configOptions?.option('model')?.currentValue, 'gpt-6');

      await runtime.setConfigOption('thinking', true);
      expect(process.agent.configChanges.last['type'], 'boolean');
      expect(host.configOptions.last.option('thinking')?.currentValue, true);

      Matcher refused(String words) => throwsA(
        isA<StateError>().having((e) => e.message, 'message', contains(words)),
      );
      await expectLater(
        runtime.setConfigOption('model', 'haiku'),
        refused('offers no "haiku" for "Model"'),
      );
      await expectLater(
        runtime.setConfigOption('thinking', 'yes'),
        refused('takes true or false'),
      );
      await expectLater(
        runtime.setConfigOption('temperature', '1'),
        refused('exposes no config option "temperature"'),
      );
      await expectLater(
        runtime.setConfigOption('model', true),
        refused('takes one of its choices'),
      );
      await runtime.stop();
    });

    test('a config_option_update mid-turn replaces the list, and the end of '
        'the agent announces nothing to set', () async {
      const moved = ConfigOption(
        id: 'model',
        name: 'Model',
        type: 'select',
        currentValue: 'gpt-6',
        options: [
          ConfigSelectOption(value: 'claude-sonnet-5', name: 'Claude Sonnet 5'),
          ConfigSelectOption(value: 'gpt-6', name: 'GPT-6'),
        ],
      );
      final process = FakeAcpProcess(
        FakeAcpAgent(
          configOptions: options,
          turns: const [
            FakeTurn([
              FakeStep.update(ConfigOptionUpdate([moved])),
            ]),
          ],
        ),
      );
      final runtime = runtimeOver(
        process,
        database: database,
        workingDirectory: temp.path,
        host: host,
        mcpUrl: 'http://127.0.0.1:1/mcp/t',
      );
      await runtime.start();
      await runtime.send('Switch model');
      await runtime.awaitTurn();
      expect(host.configOptions.last.options.map((o) => o.id), ['model']);
      expect(host.configOptions.last.option('model')?.currentValue, 'gpt-6');

      await runtime.stop();
      expect(host.configOptions.last.options, isEmpty);
      expect(host.modes.last.availableModes, isEmpty);
      expect(host.modes.last.currentModeId, isNull);
    });

    test('an agent with no options announces an empty list, and a set is '
        'refused in words', () async {
      final process = FakeAcpProcess(FakeAcpAgent());
      final runtime = runtimeOver(
        process,
        database: database,
        workingDirectory: temp.path,
        host: host,
        mcpUrl: 'http://127.0.0.1:1/mcp/t',
      );
      await runtime.start();
      expect(host.configOptions.single.options, isEmpty);
      await expectLater(
        runtime.setConfigOption('model', 'x'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('exposes no config options to set'),
          ),
        ),
      );
      await runtime.stop();
    });

    test('session/load announces the loaded modes and options', () async {
      const modes = SessionModeState(
        currentModeId: 'agent',
        availableModes: [
          SessionMode(id: 'agent', name: 'Agent'),
          SessionMode(id: 'plan', name: 'Plan'),
        ],
      );
      final process = FakeAcpProcess(
        FakeAcpAgent(
          supportsLoadSession: true,
          modes: modes,
          configOptions: options,
        ),
      );
      final runtime = runtimeOver(
        process,
        database: database,
        workingDirectory: temp.path,
        host: host,
        resumeSessionId: 'old-conversation',
        mcpUrl: 'http://127.0.0.1:1/mcp/t',
      );
      final outcome = await runtime.start();
      expect(outcome.resumed, isTrue);
      expect(host.modes.single.currentModeId, 'agent');
      expect(host.modes.single.availableModes.map((m) => m.id), [
        'agent',
        'plan',
      ]);
      expect(
        host.configOptions.single.option('model')?.currentValue,
        'claude-sonnet-5',
      );
      await runtime.stop();
    });
  });

  test('session/load continues the row\'s conversation when the agent '
      'advertises it, and its replay writes no rows', () async {
    final process = FakeAcpProcess(
      FakeAcpAgent(
        supportsLoadSession: true,
        loadReplay: const [AgentMessageChunk(ContentBlock.text('old words'))],
      ),
    );
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: temp.path,
      host: host,
      resumeSessionId: 'earlier-session',
      mcpUrl: 'http://127.0.0.1:1/mcp/t',
    );
    final outcome = await runtime.start();
    expect(outcome.resumed, isTrue);
    expect(outcome.agentSessionId, 'earlier-session');
    expect(
      process.agent.loadSessionParams.single['sessionId'],
      'earlier-session',
    );
    expect(process.agent.loadSessionParams.single['cwd'], temp.path);
    expect(process.agent.newSessionParams, isEmpty);
    expect(rows(), isEmpty);
    await runtime.stop();
  });

  test(
    'without loadSession a resume is a fresh conversation, said in words',
    () async {
      final process = FakeAcpProcess(FakeAcpAgent(supportsLoadSession: false));
      final runtime = runtimeOver(
        process,
        database: database,
        workingDirectory: temp.path,
        host: host,
        resumeSessionId: 'earlier-session',
      );
      final outcome = await runtime.start();
      expect(outcome.resumed, isFalse);
      expect(outcome.agentSessionId, 'fake-session');
      expect(outcome.notices, [
        contains("Karmashala's tools were not handed"),
        contains('cannot reload a conversation over ACP'),
      ]);
      await runtime.stop();
    },
  );

  for (final (why, agent) in [
    (
      'holds no such conversation',
      () => FakeAcpAgent(holdsNoConversations: true),
    ),
    ('cannot load one', () => FakeAcpAgent(supportsLoadSession: false)),
  ]) {
    test('a start that must resume fails, opening nothing, when the agent '
        '$why', () async {
      final process = FakeAcpProcess(agent());
      final runtime = runtimeOver(
        process,
        database: database,
        workingDirectory: temp.path,
        host: host,
        resumeSessionId: 'earlier-session',
        mustResume: true,
      );
      await expectLater(
        runtime.start(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('conversation'),
          ),
        ),
      );
      expect(process.agent.newSessionParams, isEmpty);
      expect(runtime.lifecycle.hasEnded, isTrue);
    });
  }

  test('an agent demanding authentication is authenticated with the one '
      'method it advertises, and session/new retried', () async {
    final process = FakeAcpProcess(
      FakeAcpAgent(
        requireAuthentication: true,
        authMethods: const [AuthMethod(id: 'login', name: 'Log in')],
      ),
    );
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: temp.path,
      host: host,
    );
    await runtime.start();
    expect(process.agent.authenticatedWith, 'login');
    expect(process.agent.receivedMethods, [
      'initialize',
      'session/new',
      'authenticate',
      'session/new',
    ]);
    await runtime.stop();
  });

  test('several methods and no preference refuse the start in words, and '
      'the runtime ends', () async {
    final process = FakeAcpProcess(
      FakeAcpAgent(
        requireAuthentication: true,
        authMethods: const [
          AuthMethod(id: 'a', name: 'A'),
          AuthMethod(id: 'b', name: 'B'),
        ],
      ),
    );
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: temp.path,
      host: host,
    );
    await expectLater(
      runtime.start(),
      throwsA(
        isA<AcpLoginRequired>().having(
          (e) => e.message,
          'message',
          allOf(contains('logged in first'), contains('A, B')),
        ),
      ),
    );
    expect(runtime.lifecycle.hasEnded, isTrue);
    await pump();
    expect(process.killed, isTrue);
  });

  test("the spec's chosen method is the one authenticated with, among "
      'several', () async {
    final process = FakeAcpProcess(
      FakeAcpAgent(
        requireAuthentication: true,
        authMethods: const [
          AuthMethod(id: 'a', name: 'A'),
          AuthMethod(id: 'b', name: 'B'),
        ],
      ),
    );
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: temp.path,
      host: host,
      spec: const AcpLaunchSpec(authMethodId: 'b'),
    );
    await runtime.start();
    expect(process.agent.authenticatedWith, 'b');
    await runtime.stop();
  });

  test('a terminal method is never passed to authenticate: chosen or sole, '
      'the start asks for a login instead', () async {
    final process = FakeAcpProcess(
      FakeAcpAgent(
        requireAuthentication: true,
        authMethods: const [
          AuthMethod(id: 'login', name: 'Log in', type: 'terminal'),
        ],
      ),
    );
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: temp.path,
      host: host,
      spec: const AcpLaunchSpec(authMethodId: 'login'),
    );
    await expectLater(runtime.start(), throwsA(isA<AcpLoginRequired>()));
    expect(process.agent.receivedMethods, isNot(contains('authenticate')));
  });

  test('an authenticate the agent refuses fails the start in its words, as '
      'a login required', () async {
    final process = FakeAcpProcess(
      FakeAcpAgent(
        requireAuthentication: true,
        authenticateRefusal: 'the key was rejected',
        authMethods: const [AuthMethod(id: 'key', name: 'Key')],
      ),
    );
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: temp.path,
      host: host,
    );
    await expectLater(
      runtime.start(),
      throwsA(
        isA<AcpLoginRequired>().having(
          (e) => e.message,
          'message',
          contains('the key was rejected'),
        ),
      ),
    );
  });

  test('stop cancels the open turn, closes the peer and kills a process '
      'that does not exit', () async {
    final process = FakeAcpProcess(
      FakeAcpAgent(
        turns: const [
          FakeTurn([FakeStep.waitForCancel()]),
        ],
      ),
    );
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: temp.path,
      host: host,
    );
    await runtime.start();
    await runtime.send('Go');
    await pump();
    runtime.markCloseRequested();
    final end = await runtime.stop();
    expect(process.killed, isTrue);
    expect(end, isA<SessionExited>().having((e) => e.exitCode, 'code', 137));
    expect(runtime.closeRequested, isTrue);
  });

  test('a second stop while the first waits for the exit records the same '
      'clean ending', () async {
    final process = FakeAcpProcess(FakeAcpAgent());
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: temp.path,
      host: host,
    );
    await runtime.start();
    Timer(const Duration(milliseconds: 100), () => process.die(0));
    final first = runtime.stop();
    final second = runtime.stop();
    final ends = await Future.wait([first, second]);
    expect(process.killed, isFalse);
    for (final end in ends) {
      expect(end, isA<SessionExited>().having((e) => e.exitCode, 'code', 0));
    }
  });

  test('a stop mid-turn is no failure of the turn, even when the agent is '
      'killed before it answers the cancel', () async {
    final agent = FakeAcpAgent(
      turns: const [
        FakeTurn([FakeStep.waitForCancel()]),
      ],
    );
    // An agent deaf to `session/cancel`: the stop has to kill it.
    final toAgent = StreamController<List<int>>();
    toAgent.stream
        .where((bytes) => !utf8.decode(bytes).contains('session/cancel'))
        .listen(agent.fromClient.add, onDone: agent.fromClient.close);
    final exit = Completer<int>();
    final runtime = AcpSessionRuntime(
      id: 'karmashala_s1',
      sessionId: 's1',
      agentId: 'claude-acp',
      agentName: 'Fake agent',
      spec: const AcpLaunchSpec(),
      workingDirectory: temp.path,
      spawn: () async => AcpTransport.streams(
        output: agent.toClient,
        input: toAgent.sink,
        exitCode: exit.future,
        kill: () async {
          if (!exit.isCompleted) exit.complete(137);
          await agent.close();
        },
      ),
      messages: SessionMessageDao(database),
      host: host,
      stopPatience: const Duration(milliseconds: 200),
    );
    await runtime.start();
    await runtime.send('Go');
    await pump();
    runtime.markCloseRequested();
    await runtime.stop();
    await runtime.awaitTurn();
    await pump();
    expect(statuses(), isNot(contains(AgentActivityStatus.failed)));
  });

  test('a stop while the agent is still being spawned kills it once it '
      'arrives, and the start is refused in words', () async {
    final process = FakeAcpProcess(FakeAcpAgent());
    final spawned = Completer<void>();
    final runtime = AcpSessionRuntime(
      id: 'karmashala_s1',
      sessionId: 's1',
      agentId: 'claude-acp',
      agentName: 'Fake agent',
      spec: const AcpLaunchSpec(),
      workingDirectory: temp.path,
      spawn: () async {
        await spawned.future;
        return process.spawn();
      },
      messages: SessionMessageDao(database),
      host: host,
      stopPatience: const Duration(milliseconds: 200),
    );
    final starting = runtime.start();
    await pump();
    final stopped = runtime.stop();
    spawned.complete();
    await expectLater(
      starting,
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('stopped while it was starting'),
        ),
      ),
    );
    await stopped;
    expect(process.killed, isTrue);
    expect(
      runtime.lifecycle,
      isA<SessionEndedWithoutCode>().having(
        (e) => e.reason,
        'reason',
        contains('before its process had started'),
      ),
    );
    expect(process.agent.newSessionParams, isEmpty);
  });

  test('an edit whose kind and file arrive on a later tool_call_update still '
      'reaches the checkpoint, once', () async {
    final process = FakeAcpProcess(
      FakeAcpAgent(
        turns: const [
          FakeTurn([
            FakeStep.update(
              ToolCallUpdate(
                toolCallId: 'c1',
                isNew: true,
                title: 'Write',
                status: ToolCallStatus.pending,
              ),
            ),
            FakeStep.update(
              ToolCallUpdate(
                toolCallId: 'c1',
                kind: ToolKind.edit,
                status: ToolCallStatus.inProgress,
                locations: [ToolCallLocation('/tmp/work/note.txt')],
              ),
            ),
            FakeStep.update(
              ToolCallUpdate(
                toolCallId: 'c1',
                status: ToolCallStatus.completed,
                locations: [ToolCallLocation('/tmp/work/note.txt')],
              ),
            ),
          ]),
        ],
      ),
    );
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: '/tmp/work',
      host: host,
    );
    await runtime.start();
    await runtime.send('Write it');
    expect(await runtime.awaitTurn(), StopReason.endTurn);
    expect(host.touched, ['/tmp/work/note.txt']);
    final tool = jsonDecode(rows()[1].toolJson!) as Map;
    expect(tool['kind'], 'edit');
    expect(tool['status'], 'completed');
    await runtime.stop();
  });

  test('a WSL agent\'s fs/* paths are checked in POSIX spelling and reach '
      'this machine through the environment\'s mapping; the checkpoint hears '
      'the agent\'s spelling', () async {
    File(p.join(temp.path, 'a.txt')).writeAsStringSync('alpha');
    final process = FakeAcpProcess(
      FakeAcpAgent(
        turns: const [
          FakeTurn([
            FakeStep.readFile('/tmp/work/a.txt'),
            FakeStep.writeFile('out/b.txt', 'beta'),
            FakeStep.readFile('/etc/passwd'),
          ]),
        ],
      ),
    );
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: '/tmp/work',
      host: host,
      files: AcpPathScope(
        root: '/tmp/work',
        context: p.posix,
        toHost: (path) =>
            p.join(temp.path, p.posix.relative(path, from: '/tmp/work')),
      ),
    );
    await runtime.start();
    await runtime.send('Go');
    expect(await runtime.awaitTurn(), StopReason.endTurn);
    expect(process.agent.readFileResults, ['alpha']);
    expect(File(p.join(temp.path, 'out', 'b.txt')).readAsStringSync(), 'beta');
    expect(host.touched, ['/tmp/work/out/b.txt']);
    expect(process.agent.fsErrors, hasLength(1));
    final refusal = process.agent.fsErrors.single as AcpRpcError;
    expect(refusal.code, JsonRpcErrorCodes.invalidParams);
    expect(refusal.message, contains('/tmp/work'));
    await runtime.stop();
  });
}
