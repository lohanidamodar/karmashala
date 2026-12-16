import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agent_cli/descriptors.dart'
    show
        AcpLaunchSpec,
        AcpNativeBridge,
        AgentActivityStatus,
        AgentQuestionAnswer,
        PermissionRisk;
import 'package:agent_cli/process.dart' show EnvironmentKind;
import 'package:karmashala_acp/karmashala_acp.dart';
import 'package:karmashala_agent_status/karmashala_agent_status.dart'
    show SessionPromptRefusal;
import 'package:karmashala_host/src/acp/acp_login_link.dart';
import 'package:karmashala_host/src/acp/acp_native_bridge.dart';
import 'package:karmashala_host/src/acp/acp_session_runtime.dart';
import 'package:karmashala_host/src/acp/acp_transport.dart';
import 'package:karmashala_host/src/acp/acp_usage_limit.dart'
    show kProtocolUsageLimitReason;
import 'package:karmashala_host/src/acp/acp_version_probe.dart';
import 'package:karmashala_host/src/acp/codex/codex_acp_mapping.dart'
    show kCodexFileDecisions;
import 'package:karmashala_host/src/acp/codex/codex_app_server_bridge.dart';
import 'package:karmashala_host/src/sessions/session_message_transcripts.dart'
    show SessionMessageTranscriptSource;
import 'package:karmashala_host_protocol/protocol.dart' show SessionExited;
import 'package:karmashala_session_engine/store.dart';
import 'package:karmashala_store/database.dart';
import 'package:test/test.dart';

import 'acp_fixture.dart';
import 'fake_codex_app_server.dart';

const _spec = AcpLaunchSpec(
  arguments: ['app-server'],
  nativeBridge: AcpNativeBridge.codexAppServer,
  modeNames: {
    PermissionRisk.readOnly: ['read-only', 'plan'],
    PermissionRisk.ask: ['workspace-write'],
    PermissionRisk.acceptEdits: ['workspace-write'],
    PermissionRisk.autoRun: ['auto'],
    PermissionRisk.bypass: ['agent-full-access'],
  },
  screenedModes: {'auto'},
);

/// Codex's app-server, translated to ACP in-process, under the real session
/// runtime: a fake app-server peer stands in for `codex app-server`.
void main() {
  late AppDatabase database;
  late Directory temp;
  late RecordingHost host;

  setUp(() {
    database = AppDatabase.memory();
    database.execute('PRAGMA foreign_keys = OFF;');
    temp = Directory.systemTemp.createTempSync('codex_bridge_test');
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

  AcpSessionRuntime runtimeOver(
    FakeCodexAppServer codex, {
    PermissionRisk? risk,
    String? resumeSessionId,
    String? mcpUrl,
    Duration? interruptPatience,
  }) {
    var ids = 0;
    return AcpSessionRuntime(
      id: 'karmashala_s1',
      sessionId: 's1',
      agentId: 'codex-acp',
      agentName: 'Codex',
      spec: _spec,
      workingDirectory: temp.path,
      spawn: () async => bridgedAcpTransport(
        _spec,
        codex.transport,
        bridges: {
          AcpNativeBridge.codexAppServer: (raw) => CodexAppServerBridge(
            raw,
            interruptPatience: interruptPatience ?? const Duration(seconds: 10),
          ),
        },
      ),
      messages: SessionMessageDao(database),
      usage: SessionUsageDao(database),
      host: host,
      mcpUrl: mcpUrl,
      risk: risk,
      resumeSessionId: resumeSessionId,
      newId: () => 'm${++ids}',
      coalesce: const Duration(milliseconds: 20),
      stopPatience: const Duration(milliseconds: 200),
    );
  }

  test('the build carries the bridge for codexAppServer', () {
    expect(kAcpNativeBridges[AcpNativeBridge.codexAppServer], isNotNull);
  });

  test('initialize: Codex\'s version, load support, and its login as the '
      'auth method', () async {
    final codex = FakeCodexAppServer();
    final version = await readAcpAgentVersion(
      () async => codexAppServerBridge(codex.transport),
      clientName: 'Karmashala',
      clientVersion: '9.9.9',
    );
    expect(version, '0.160.0');
    expect(codex.callsTo('initialize').single['clientInfo'], {
      'name': 'Karmashala',
      'title': null,
      'version': '9.9.9',
    });
    // What Codex's own TUI offers (Plan, its decisions) is experimental API.
    expect(codex.callsTo('initialize').single['capabilities'], {
      'experimentalApi': true,
      'requestAttestation': false,
      // MCP servers are told their apps can be shown.
      'extensions': {
        'io.modelcontextprotocol/ui': {
          'mimeTypes': ['text/html;profile=mcp-app'],
        },
      },
    });
    expect(codex.notifications, contains('initialized'));

    final again = FakeCodexAppServer();
    final init = await talkToAcpAgent(
      () async => codexAppServerBridge(again.transport),
      (_, init) async => init,
    );
    expect(init.protocolVersion, 1);
    expect(init.agentInfo?.name, 'codex');
    expect(init.agentCapabilities.loadSession, isTrue);
    expect(init.agentCapabilities.promptCapabilities.image, isTrue);
    expect(init.agentCapabilities.mcpCapabilities.http, isTrue);
    expect(init.agentCapabilities.supportsLogout, isTrue);
    expect(init.authMethods.map((m) => m.id), ['chatgpt']);
    expect(init.authMethods.single.isTerminal, isFalse);
    expect(init.authMethods.single.description, contains('plus'));
    // The account's email is not repeated anywhere ACP carries.
    expect(jsonEncode(init.toJson()), isNot(contains('someone@example.com')));
  });

  test('Codex asking the time is answered in whole Unix seconds', () async {
    late Future<Object?> answered;
    final codex = FakeCodexAppServer(
      onTurn: (turn) async {
        answered = turn.server.request('currentTime/read', {
          'threadId': turn.threadId,
        });
        await answered;
        turn.end('completed');
      },
    );
    final runtime = runtimeOver(codex);
    await runtime.start();
    final before = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await runtime.send('What time is it?');
    await runtime.awaitTurn();
    final at = ((await answered)! as Map)['currentTimeAt']! as int;
    expect(at, inInclusiveRange(before, before + 60));
    await runtime.stop();
  });

  test(
    'a request the bridge does not answer is refused and named on stderr',
    () async {
      Object? refused;
      final codex = FakeCodexAppServer(
        onTurn: (turn) async {
          try {
            await turn.server.request('thread/trust/request', {
              'threadId': turn.threadId,
            });
          } on AcpRpcError catch (error) {
            refused = error.code;
          }
          turn.end('completed');
        },
      );
      final lines = <String>[];
      await talkToAcpAgent(() async => codexAppServerBridge(codex.transport), (
        peer,
        init,
      ) async {
        final created = await peer.call(AcpMethods.sessionNew, {
          'cwd': temp.path,
          'mcpServers': <Object?>[],
        });
        await peer.call(AcpMethods.sessionPrompt, {
          'sessionId': (created! as Map)['sessionId'],
          'prompt': [
            {'type': 'text', 'text': 'Go'},
          ],
        });
      }, onErrorLine: lines.add);
      expect(refused, JsonRpcErrorCodes.methodNotFound);
      expect(lines, contains(contains('thread/trust/request')));
    },
  );

  test('authenticate runs Codex\'s ChatGPT login, says its link on stderr, '
      'and answers once the login completed', () async {
    final codex = FakeCodexAppServer(account: null);
    final lines = <String>[];
    await talkToAcpAgent(() async => codexAppServerBridge(codex.transport), (
      peer,
      init,
    ) async {
      expect(init.authMethods.single.description, contains('browser'));
      // Not logged in: a session is refused as ACP's auth_required.
      await expectLater(
        peer.call(AcpMethods.sessionNew, {
          'cwd': temp.path,
          'mcpServers': <Object?>[],
        }),
        throwsA(isA<AcpAuthenticationRequired>()),
      );
      await peer.call(AcpMethods.authenticate, {'methodId': 'chatgpt'});
      final created = await peer.call(AcpMethods.sessionNew, {
        'cwd': temp.path,
        'mcpServers': <Object?>[],
      });
      expect((created! as Map)['sessionId'], 'thr-new');
    }, onErrorLine: lines.add);
    expect(codex.callsTo('account/login/start').single, {'type': 'chatgpt'});
    expect(
      lines.join('\n'),
      contains('https://auth.example.com/oauth?state=1'),
    );
  });

  test(
    'session/new starts a thread with Karmashala\'s MCP server, offers '
    'Codex\'s modes, models and efforts, and a mode is sent with the turn',
    () async {
      final codex = FakeCodexAppServer(
        onTurn: (turn) async => turn.end('completed'),
      );
      final runtime = runtimeOver(
        codex,
        risk: PermissionRisk.readOnly,
        mcpUrl: 'http://127.0.0.1:1234/mcp/tok',
      );
      final outcome = await runtime.start();
      expect(outcome.agentSessionId, 'thr-new');
      expect(outcome.resumed, isFalse);
      final started = codex.callsTo('thread/start').single;
      expect(started['cwd'], temp.path);
      expect(started['config'], {
        'mcp_servers.karmashala.url': 'http://127.0.0.1:1234/mcp/tok',
      });

      final modes = runtime.modes!;
      expect(modes.availableModes.map((m) => m.id), [
        'plan',
        'read-only',
        'workspace-write',
        'auto',
        'agent-full-access',
      ]);
      // Codex's own names: its app's composer dropdown and 0.166.0's
      // /permissions.
      expect(modes.availableModes.map((m) => m.name), [
        'Plan',
        'Read only',
        'Ask for approval',
        'Approve for me',
        'Full access',
      ]);
      // The thread opened in workspace-write; the session's rung moved it.
      expect(modes.currentModeId, 'read-only');

      final options = runtime.configOptions!.options;
      final model = options.firstWhere((o) => o.id == 'model');
      expect(model.currentValue, 'gpt-fast');
      expect(model.choices.map((c) => c.value), ['gpt-fast', 'gpt-deep']);
      final effort = options.firstWhere((o) => o.id == 'reasoning_effort');
      expect(effort.currentValue, 'medium');
      expect(effort.choices.map((c) => c.value), ['low', 'medium']);

      await runtime.send('Look around');
      expect(await runtime.awaitTurn(), StopReason.endTurn);
      final turn = codex.callsTo('turn/start').single;
      expect(turn['threadId'], 'thr-new');
      expect(turn['input'], [
        {'type': 'text', 'text': 'Look around', 'text_elements': <Object?>[]},
      ]);
      expect(turn['approvalPolicy'], 'on-request');
      expect(turn['sandboxPolicy'], {
        'type': 'readOnly',
        'networkAccess': false,
      });
      // Nothing the person did not choose is overridden.
      expect(turn.containsKey('model'), isFalse);
      expect(turn.containsKey('effort'), isFalse);
      await runtime.stop();
    },
  );

  test('a model chosen moves the efforts offered, and both ride the next '
      'turn; a mode keeps the thread\'s own sandbox of its kind', () async {
    final codex = FakeCodexAppServer(
      onTurn: (turn) async => turn.end('completed'),
    );
    final runtime = runtimeOver(codex);
    await runtime.start();
    await runtime.setConfigOption('model', 'gpt-deep');
    final effort = runtime.configOptions!.options.firstWhere(
      (o) => o.id == 'reasoning_effort',
    );
    expect(effort.choices.map((c) => c.value), ['high', 'xhigh']);
    expect(effort.currentValue, 'high');
    await runtime.setConfigOption('reasoning_effort', 'xhigh');
    await runtime.setMode('auto');
    await runtime.send('Go deep');
    await runtime.awaitTurn();
    final turn = codex.callsTo('turn/start').single;
    expect(turn['model'], 'gpt-deep');
    expect(turn['effort'], 'xhigh');
    expect(turn['approvalPolicy'], 'on-request');
    expect((turn['sandboxPolicy']! as Map)['writableRoots'], ['/extra']);
    await runtime.stop();
  });

  group("the slash menu is Codex's own commands and its skills", () {
    test('compact, review and each enabled skill are offered, and read '
        'again when Codex says its skills changed', () async {
      final codex = FakeCodexAppServer();
      final runtime = runtimeOver(codex);
      await runtime.start();
      expect(codex.callsTo('skills/list').single['cwds'], ['/work']);
      final offered = runtime.commands!.commands;
      expect(offered.map((c) => c.name), ['compact', 'review', 'pdf:pdf']);
      expect(offered.last.description, 'Read and make PDFs');

      codex.skills = [
        {
          'name': 'deploy',
          'description': 'Ship it.',
          'path': '/home/someone/.codex/skills/deploy/SKILL.md',
          'enabled': true,
        },
      ];
      codex.notify('skills/changed', const {});
      await pump(40);
      expect(runtime.commands!.commands.map((c) => c.name), [
        'compact',
        'review',
        'deploy',
      ]);
      await runtime.stop();
    });

    test('/compact runs thread/compact/start, a turn of its own, and the '
        'prompt ends with it', () async {
      final codex = FakeCodexAppServer();
      final runtime = runtimeOver(codex);
      await runtime.start();
      await runtime.send('/compact');
      expect(await runtime.awaitTurn(), StopReason.endTurn);
      expect(codex.callsTo('thread/compact/start').single, {
        'threadId': 'thr-new',
      });
      expect(codex.callsTo('turn/start'), isEmpty);
      await runtime.stop();
    });

    test(
      '/review reviews the uncommitted changes, or what it is told',
      () async {
        final codex = FakeCodexAppServer();
        final runtime = runtimeOver(codex);
        await runtime.start();
        await runtime.send('/review');
        await runtime.awaitTurn();
        await runtime.send('/review the login code');
        await runtime.awaitTurn();
        expect(codex.callsTo('review/start').map((c) => c['target']), [
          {'type': 'uncommittedChanges'},
          {'type': 'custom', 'instructions': 'the login code'},
        ]);
        await runtime.stop();
      },
    );

    test('a skill rides the turn as Codex\'s skill input, its words after '
        'it', () async {
      final codex = FakeCodexAppServer(
        onTurn: (turn) async => turn.end('completed'),
      );
      final runtime = runtimeOver(codex);
      await runtime.start();
      await runtime.send('/pdf:pdf read the report');
      await runtime.awaitTurn();
      expect(codex.callsTo('turn/start').single['input'], [
        {
          'type': 'skill',
          'name': 'pdf:pdf',
          'path': '/home/someone/.codex/skills/pdf/SKILL.md',
        },
        {
          'type': 'text',
          'text': r'$pdf:pdf read the report',
          'text_elements': <Object?>[],
        },
      ]);
      // A slash nobody offered is only text.
      await runtime.send('/nope at all');
      await runtime.awaitTurn();
      expect(
        (codex.callsTo('turn/start').last['input']! as List).single,
        containsPair('text', '/nope at all'),
      );
      await runtime.stop();
    });
  });

  group("Plan is Codex's own collaboration mode", () {
    test('offered only where collaborationMode/list lists it', () async {
      final codex = FakeCodexAppServer()..presets = null;
      final runtime = runtimeOver(codex);
      await runtime.start();
      expect(codex.callsTo('collaborationMode/list'), hasLength(1));
      expect(
        runtime.modes!.availableModes.map((m) => m.id),
        isNot(contains('plan')),
      );
      await expectLater(runtime.setMode('plan'), throwsA(anything));
      await runtime.stop();
    });

    test('a plan turn carries collaborationMode plan with the preset\'s '
        'effort, in the read-only sandbox; a mode left goes back to '
        'default', () async {
      final codex = FakeCodexAppServer(
        onTurn: (turn) async => turn.end('completed'),
      );
      final runtime = runtimeOver(codex);
      await runtime.start();
      await runtime.setMode('plan');
      await runtime.send('Plan it');
      await runtime.awaitTurn();
      final plan = codex.callsTo('turn/start').last;
      expect(plan['collaborationMode'], {
        'mode': 'plan',
        'settings': {
          'model': 'gpt-fast',
          'reasoning_effort': 'low',
          'developer_instructions': null,
        },
      });
      expect((plan['sandboxPolicy']! as Map)['type'], 'readOnly');

      await runtime.setMode('workspace-write');
      await runtime.send('Now do it');
      await runtime.awaitTurn();
      expect(codex.callsTo('turn/start').last['collaborationMode'], {
        'mode': 'default',
        'settings': {
          'model': 'gpt-fast',
          'reasoning_effort': 'medium',
          'developer_instructions': null,
        },
      });
      await runtime.stop();
    });

    FakeCodexAppServer planning() => FakeCodexAppServer(
      onTurn: (turn) async {
        if (turn.id == 'turn-1') {
          turn.delta('item/plan/delta', 'plan-1', '1. Add a ');
          turn.delta('item/plan/delta', 'plan-1', 'table');
          turn.completed({
            'type': 'plan',
            'id': 'plan-1',
            'text': '1. Add a table\n2. Test it',
          });
        }
        turn.end('completed');
      },
    );

    test('a plan turn ending with a plan asks to implement it; a yes '
        'switches to the mode the rung allows and sends Codex\'s own '
        '"Implement the plan." in the same prompt', () async {
      final codex = planning();
      final runtime = runtimeOver(codex, risk: PermissionRisk.ask);
      await runtime.start();
      await runtime.setMode('plan');
      await runtime.send('Plan a table');
      await pump(40);
      final ask = host.statuses.last.toolAsk!;
      expect(ask.kind, 'switch_mode');
      expect(ask.toolName, 'Implement this plan?');
      expect(ask.input['plan'], '1. Add a table\n2. Test it');
      expect(ask.options.map((o) => (o.id, o.kind)), [
        ('workspace-write', 'allow_once'),
        ('auto', 'allow_once'),
        ('agent-full-access', 'allow_once'),
        ('plan', 'reject_once'),
      ]);
      final answer = await runtime.answerPermission(approve: true);
      expect(answer.answered, contains('Ask for approval'));
      expect(await runtime.awaitTurn(), StopReason.endTurn);
      final turns = codex.callsTo('turn/start');
      expect(turns, hasLength(2));
      expect(turns.last['input'], [
        {
          'type': 'text',
          'text': 'Implement the plan.',
          'text_elements': <Object?>[],
        },
      ]);
      expect((turns.last['collaborationMode']! as Map)['mode'], 'default');
      expect((turns.last['sandboxPolicy']! as Map)['type'], 'workspaceWrite');
      expect(runtime.modes!.currentModeId, 'workspace-write');
      await runtime.stop();
    });

    test('staying in Plan ends the prompt, still planning', () async {
      final codex = planning();
      final runtime = runtimeOver(codex, risk: PermissionRisk.ask);
      await runtime.start();
      await runtime.setMode('plan');
      await runtime.send('Plan a table');
      await pump(40);
      expect(host.statuses.last.toolAsk?.kind, 'switch_mode');
      await runtime.answerPermission(approve: false);
      expect(await runtime.awaitTurn(), StopReason.endTurn);
      expect(codex.callsTo('turn/start'), hasLength(1));
      expect(runtime.modes!.currentModeId, 'plan');
      await runtime.stop();
    });

    test('a thread Codex reports in Plan shows Plan', () async {
      final codex = FakeCodexAppServer();
      final runtime = runtimeOver(codex);
      await runtime.start();
      codex.notify('thread/settings/updated', {
        'threadId': 'thr-new',
        'threadSettings': {
          'approvalPolicy': 'on-request',
          'sandboxPolicy': {'type': 'workspaceWrite'},
          'collaborationMode': {
            'mode': 'plan',
            'settings': {'model': 'gpt-fast', 'reasoning_effort': 'low'},
          },
        },
      });
      await pump(40);
      expect(runtime.modes!.currentModeId, 'plan');
      await runtime.stop();
    });
  });

  test("Auto is Codex's own reviewer: it rides the turn as auto_review, a "
      'mode left hands asks back to the person, and a thread Codex reports '
      'under the reviewer shows Auto', () async {
    final codex = FakeCodexAppServer(
      onTurn: (turn) async => turn.end('completed'),
    );
    final runtime = runtimeOver(codex);
    await runtime.start();
    await runtime.setMode('auto');
    await runtime.send('Tidy up');
    await runtime.awaitTurn();
    final auto = codex.callsTo('turn/start').last;
    expect(auto['approvalPolicy'], 'on-request');
    expect(auto['approvalsReviewer'], 'auto_review');
    expect((auto['sandboxPolicy']! as Map)['type'], 'workspaceWrite');

    await runtime.setMode('workspace-write');
    await runtime.send('Again');
    await runtime.awaitTurn();
    expect(codex.callsTo('turn/start').last['approvalsReviewer'], 'user');

    codex.notify('thread/settings/updated', {
      'threadId': 'thr-new',
      'threadSettings': {
        'approvalPolicy': 'on-request',
        'approvalsReviewer': 'auto_review',
        'sandboxPolicy': {'type': 'workspaceWrite'},
      },
    });
    await pump(40);
    expect(runtime.modes!.currentModeId, 'auto');
    await runtime.stop();
  });

  test("a thread the Codex app put under its guardian_subagent reviewer "
      'shows Approve for me', () async {
    final codex = FakeCodexAppServer();
    final runtime = runtimeOver(codex);
    await runtime.start();
    addTearDown(runtime.stop);
    codex.notify('thread/settings/updated', {
      'threadId': 'thr-new',
      'threadSettings': {
        'approvalPolicy': 'on-request',
        'approvalsReviewer': 'guardian_subagent',
        'sandboxPolicy': {'type': 'workspaceWrite'},
      },
    });
    await pump(40);
    expect(runtime.modes!.currentModeId, 'auto');
  });

  test('a model and effort picked mid-turn survive settings and rerouting '
      'from the old turn', () async {
    final finish = Completer<void>();
    var turns = 0;
    final codex = FakeCodexAppServer(
      onTurn: (turn) async {
        if (++turns == 1) await finish.future;
        turn.end('completed');
      },
    );
    final runtime = runtimeOver(codex);
    await runtime.start();
    addTearDown(runtime.stop);
    await runtime.send('First');
    await pump(40);

    await runtime.setConfigOption('model', 'gpt-deep');
    await runtime.setConfigOption('reasoning_effort', 'xhigh');
    codex.notify('thread/settings/updated', {
      'threadId': 'thr-new',
      'threadSettings': {'model': 'gpt-fast', 'effort': 'low'},
    });
    codex.notify('model/rerouted', {
      'threadId': 'thr-new',
      'toModel': 'gpt-fast-fallback',
    });
    await pump(40);
    expect(runtime.configOptions!.option('model')!.currentValue, 'gpt-deep');
    expect(runtime.activeModelId, 'gpt-fast-fallback');
    finish.complete();
    await runtime.awaitTurn();

    await runtime.send('Second');
    await runtime.awaitTurn();
    final turn = codex.callsTo('turn/start').last;
    expect(turn['model'], 'gpt-deep');
    expect(turn['effort'], 'xhigh');
    expect(runtime.activeModelId, 'gpt-deep');
  });

  test('a model-only update keeps the selected mode and a custom policy '
      'is displayed without replacing it on the next turn', () async {
    final codex = FakeCodexAppServer(
      onTurn: (turn) async => turn.end('completed'),
    );
    final runtime = runtimeOver(codex);
    await runtime.start();
    addTearDown(runtime.stop);
    await runtime.setMode('auto');
    codex.notify('thread/settings/updated', {
      'threadId': 'thr-new',
      'threadSettings': {'model': 'gpt-fast', 'effort': 'low'},
    });
    await pump(40);
    expect(runtime.modes!.currentModeId, 'auto');

    codex.notify('thread/settings/updated', {
      'threadId': 'thr-new',
      'threadSettings': {
        'approvalPolicy': 'on-request',
        'sandboxPolicy': {'type': 'dangerFullAccess'},
      },
    });
    await pump(40);
    expect(runtime.modes!.currentModeId, 'Custom permissions (no sandbox)');
    expect(runtime.modes!.current, isNull);
    await runtime.send('Reply briefly');
    await runtime.awaitTurn();
    final turn = codex.callsTo('turn/start').last;
    expect(turn, isNot(contains('approvalPolicy')));
    expect(turn, isNot(contains('sandboxPolicy')));
  });

  test('a settings change Codex reports moves the mode and model shown, and '
      'a model the list lacks has the list read again', () async {
    final codex = FakeCodexAppServer();
    final runtime = runtimeOver(codex);
    await runtime.start();
    expect(codex.callsTo('model/list'), hasLength(1));

    codex.listedModels.add({
      'id': 'gpt-new',
      'model': 'gpt-new',
      'displayName': 'GPT New',
      'hidden': false,
      'supportedReasoningEfforts': <Object?>[],
      'isDefault': false,
    });
    codex.notify('thread/settings/updated', {
      'threadId': 'thr-new',
      'threadSettings': {
        'approvalPolicy': 'never',
        'sandboxPolicy': {'type': 'dangerFullAccess'},
        'model': 'gpt-new',
        'effort': null,
      },
    });
    await pump(40);

    expect(runtime.modes!.currentModeId, 'agent-full-access');
    final model = runtime.configOptions!.options.firstWhere(
      (o) => o.id == 'model',
    );
    expect(model.currentValue, 'gpt-new');
    expect(model.choices.map((c) => c.value), contains('gpt-new'));
    expect(codex.callsTo('model/list'), hasLength(2));
    expect(host.modes.last.currentModeId, 'agent-full-access');
    await runtime.stop();
  });

  test('a turn streams text and reasoning, tool calls with kind and input, '
      'command output, a file change as a diff, the plan, and usage', () async {
    final codex = FakeCodexAppServer(
      onTurn: (turn) async {
        turn.notify('item/reasoning/summaryTextDelta', {
          'itemId': 'r1',
          'delta': 'Thinking it over.',
          'summaryIndex': 0,
        });
        turn.notify('turn/plan/updated', {
          'explanation': 'Two steps',
          'plan': [
            {'step': 'Read the file', 'status': 'inProgress'},
            {'step': 'Fix it', 'status': 'pending'},
          ],
        });
        final read = {
          'type': 'commandExecution',
          'id': 'exec-1',
          'command': 'bash -lc "cat a.txt"',
          'cwd': temp.path,
          'status': 'inProgress',
          'commandActions': [
            {
              'type': 'read',
              'command': 'cat a.txt',
              'name': 'a.txt',
              'path': 'a.txt',
            },
          ],
          'aggregatedOutput': null,
          'exitCode': null,
        };
        turn.started(read);
        turn.delta('item/commandExecution/outputDelta', 'exec-1', 'one\n');
        turn.delta('item/commandExecution/outputDelta', 'exec-1', 'two\n');
        await settle(const Duration(milliseconds: 200));
        turn.completed({
          ...read,
          'status': 'completed',
          'aggregatedOutput': 'one\ntwo\n',
          'exitCode': 0,
          'durationMs': 12,
        });
        final edit = {
          'type': 'fileChange',
          'id': 'patch-1',
          'status': 'inProgress',
          'changes': [
            {
              'path': 'a.txt',
              'kind': {'type': 'update', 'move_path': null},
              'diff': '@@ -1,2 +1,2 @@\n one\n-two\n+three\n',
            },
            {
              'path': 'b.txt',
              'kind': {'type': 'add'},
              'diff': 'new file\n',
            },
          ],
        };
        turn.started(edit);
        turn.completed({...edit, 'status': 'completed'});
        turn.started({
          'type': 'mcpToolCall',
          'id': 'mcp-1',
          'server': 'karmashala',
          'tool': 'list_sessions',
          'status': 'inProgress',
          'arguments': {'limit': 1},
          'readOnlyHint': true,
        });
        turn.completed({
          'type': 'mcpToolCall',
          'id': 'mcp-1',
          'server': 'karmashala',
          'tool': 'list_sessions',
          'status': 'completed',
          'arguments': {'limit': 1},
          'readOnlyHint': true,
          'result': {
            'content': [
              {'type': 'text', 'text': 'no sessions'},
            ],
            'structuredContent': null,
          },
        });
        turn.delta('item/agentMessage/delta', 'msg-1', 'Changed ');
        turn.delta('item/agentMessage/delta', 'msg-1', 'two to three.');
        turn.notify('thread/tokenUsage/updated', {
          'tokenUsage': {
            'total': {'totalTokens': 5000},
            'last': {'totalTokens': 1800},
            'modelContextWindow': 200000,
          },
        });
        turn.server.notify('account/rateLimits/updated', {
          'rateLimits': {
            'primary': {
              'usedPercent': 12,
              'windowDurationMins': 300,
              'resetsAt': 1791128347,
            },
          },
        });
        turn.notify('turn/diff/updated', {'diff': 'diff --git a/a.txt'});
        turn.end('completed');
      },
    );
    final runtime = runtimeOver(codex, risk: PermissionRisk.acceptEdits);
    await runtime.start();
    await runtime.send('Fix a.txt');
    expect(await runtime.awaitTurn(), StopReason.endTurn);

    final written = rows();
    final agent = written.where((r) => r.role == SessionMessageRole.agent);
    expect(agent.where((r) => r.planJson != null), hasLength(1));
    final plan = jsonDecode(
      agent.firstWhere((r) => r.planJson != null).planJson!,
    );
    expect(plan['entries'], [
      {
        'content': 'Read the file',
        'priority': 'medium',
        'status': 'in_progress',
      },
      {'content': 'Fix it', 'priority': 'medium', 'status': 'pending'},
    ]);
    expect(
      agent.map((r) => r.thinking).whereType<String>().join(),
      'Thinking it over.',
    );
    expect(agent.last.text, 'Changed two to three.');
    expect(agent.last.messageId, 'msg-1');

    final tools = {
      for (final r in written.where((r) => r.role == SessionMessageRole.tool))
        (jsonDecode(r.toolJson!) as Map)['toolCallId']:
            jsonDecode(r.toolJson!) as Map,
    };
    final read = tools['exec-1']!;
    expect(read['kind'], 'read');
    expect(read['title'], 'cat a.txt');
    expect(read['status'], 'completed');
    expect((read['rawInput'] as Map)['command'], 'cat a.txt');
    expect((read['rawInput'] as Map)['commandLine'], 'bash -lc "cat a.txt"');
    expect(read['content'], [
      {
        'type': 'content',
        'content': {'type': 'text', 'text': 'one\ntwo\n'},
      },
    ]);
    expect(read['rawOutput'], {'exitCode': 0});
    expect((read['locations'] as List).single['path'], endsWith('a.txt'));

    final edit = tools['patch-1']!;
    expect(edit['kind'], 'edit');
    expect(edit['status'], 'completed');
    final diffs = (edit['content'] as List).cast<Map>();
    expect(diffs.map((d) => d['type']), ['diff', 'diff']);
    expect(diffs[0]['path'], endsWith('a.txt'));
    expect(diffs[0]['oldText'], 'one\ntwo');
    expect(diffs[0]['newText'], 'one\nthree');
    expect(diffs[1]['oldText'], isNull);
    expect(diffs[1]['newText'], 'new file\n');
    // The edit's files reached the checkpoint.
    expect(host.touched, containsAll([diffs[0]['path'], diffs[1]['path']]));

    final mcp = tools['mcp-1']!;
    expect(mcp['title'], 'karmashala: list_sessions');
    expect(mcp['kind'], 'read');
    expect(mcp['rawInput'], {'limit': 1});
    expect(((mcp['content'] as List).single as Map)['content'], {
      'type': 'text',
      'text': 'no sessions',
    });

    expect(host.usage.last.contextUsed, 1800);
    expect(host.usage.last.contextSize, 200000);
    // The turn over, nothing holds the session working.
    expect(statuses().last, AgentActivityStatus.idle);
    await runtime.stop();
  });

  test('a request for more access is an open ask; allowing it for the turn '
      'grants exactly what was asked', () async {
    late Future<Object?> answered;
    final codex = FakeCodexAppServer(
      onTurn: (turn) async {
        answered = turn.ask('item/permissions/requestApproval', {
          'itemId': 'perm-3',
          'reason': 'needs the network',
          'permissions': {
            'network': {'enabled': true},
          },
        });
        await answered;
        turn.end('completed');
      },
    );
    final runtime = runtimeOver(codex, risk: PermissionRisk.ask);
    await runtime.start();
    await runtime.send('Fetch it');
    await pump(40);
    final waiting = host.statuses.last;
    expect(waiting.status, AgentActivityStatus.awaitingApproval);
    expect(waiting.hasOpenPrompt, isTrue);
    expect(waiting.toolAsk?.options.map((o) => o.name), [
      'Allow for this turn',
      'Allow for this session',
      'Reject',
    ]);
    final answer = await runtime.answerPermission(approve: true);
    expect(answer.granted, isTrue);
    expect(await answered, {
      'permissions': {
        'network': {'enabled': true},
      },
      'scope': 'turn',
    });
    await runtime.awaitTurn();
    await runtime.stop();
  });

  test('a command approval asks the runtime, and an allow reaches Codex as '
      'accept', () async {
    late Future<Object?> answered;
    final codex = FakeCodexAppServer(
      onTurn: (turn) async {
        answered = turn.ask('item/commandExecution/requestApproval', {
          'itemId': 'exec-9',
          'kind': 'command',
          'reason': 'needs the network',
          'command': 'curl example.com',
          'cwd': temp.path,
          'commandActions': [
            {'type': 'unknown', 'command': 'curl example.com'},
          ],
        });
        await answered;
        turn.end('completed');
      },
    );
    final runtime = runtimeOver(codex, risk: PermissionRisk.ask);
    await runtime.start();
    await runtime.send('Fetch it');
    await pump(40);
    expect(runtime.hasOpenPermission, isTrue);
    expect(runtime.pendingToolCallId, 'exec-9');
    final waiting = host.statuses.last;
    expect(waiting.status, AgentActivityStatus.awaitingApproval);
    expect(waiting.toolAsk?.toolName, 'curl example.com');
    final answer = await runtime.answerPermission(approve: true);
    expect(answer.granted, isTrue);
    expect(await answered, {'decision': 'accept'});
    expect(await runtime.awaitTurn(), StopReason.endTurn);
    await runtime.stop();
  });

  test("a command approval offers exactly Codex's availableDecisions, its "
      'prefix rule worded, and the one picked goes back whole', () async {
    final amendment = {
      'acceptWithExecpolicyAmendment': {
        'execpolicy_amendment': ['git', 'status'],
      },
    };
    late Future<Object?> answered;
    final codex = FakeCodexAppServer(
      onTurn: (turn) async {
        answered = turn.ask('item/commandExecution/requestApproval', {
          'itemId': 'exec-4',
          'command': 'git status --short',
          'cwd': temp.path,
          'availableDecisions': [
            'accept',
            amendment,
            'cancel',
            {
              'applyNetworkPolicyAmendment': {
                'network_policy_amendment': {
                  'host': 'example.com',
                  'action': 'deny',
                },
              },
            },
            'decline',
            {'somethingNew': <String, Object?>{}},
          ],
        });
        await answered;
        turn.end('completed');
      },
    );
    final offered = <List<JsonMap>>[];
    await talkToAcpAgent(() async => codexAppServerBridge(codex.transport), (
      peer,
      init,
    ) async {
      peer.requests.listen((request) {
        final options = request.paramsMap['options']! as List;
        offered.add([for (final o in options) (o as Map).cast()]);
        request.respond({
          'outcome': {
            'outcome': 'selected',
            'optionId': 'acceptWithExecpolicyAmendment',
          },
        });
      });
      final created = await peer.call(AcpMethods.sessionNew, {
        'cwd': temp.path,
        'mcpServers': <Object?>[],
      });
      await peer.call(AcpMethods.sessionPrompt, {
        'sessionId': (created! as Map)['sessionId'],
        'prompt': [
          {'type': 'text', 'text': 'Check git'},
        ],
      });
    });
    // No "for this session": Codex did not list it. Cancel comes last.
    expect(offered.single.map((o) => (o['name'], o['kind'])), [
      ('Allow', 'allow_once'),
      ('Always allow commands starting with `git status`', 'allow_always'),
      ('Always block example.com', 'reject_always'),
      ('Reject', 'reject_once'),
      ('Reject and stop the turn', 'reject_once'),
    ]);
    expect(await answered, {'decision': amendment});
  });

  test('a file change offers Codex\'s four decisions, cancel among them', () {
    expect(kCodexFileDecisions.map((d) => d.decision), [
      'accept',
      'acceptForSession',
      'decline',
      'cancel',
    ]);
  });

  test('a refused file change reaches Codex as decline, with its diff shown '
      'in the request', () async {
    late Future<Object?> answered;
    final codex = FakeCodexAppServer(
      onTurn: (turn) async {
        final edit = {
          'type': 'fileChange',
          'id': 'patch-2',
          'status': 'inProgress',
          'changes': [
            {
              'path': 'c.txt',
              'kind': {'type': 'update', 'move_path': null},
              'diff': '@@ -1 +1 @@\n-old\n+new\n',
            },
          ],
        };
        turn.started(edit);
        answered = turn.ask('item/fileChange/requestApproval', {
          'itemId': 'patch-2',
          'reason': 'outside the workspace',
        });
        await answered;
        turn.completed({...edit, 'status': 'declined'});
        turn.end('completed');
      },
    );
    final runtime = runtimeOver(codex, risk: PermissionRisk.ask);
    await runtime.start();
    await runtime.send('Edit c');
    await pump(40);
    expect(runtime.hasOpenPermission, isTrue);
    expect(host.statuses.last.toolAsk?.toolName, 'Edit c.txt');
    final answer = await runtime.answerPermission(approve: false);
    expect(answer.granted, isFalse);
    expect(await answered, {'decision': 'decline'});
    await runtime.awaitTurn();
    final tool = jsonDecode(
      rows().firstWhere((r) => r.role == SessionMessageRole.tool).toolJson!,
    );
    expect(tool['status'], 'failed');
    await runtime.stop();
  });

  test('a cancel mid-turn interrupts Codex\'s turn, and the turn ends '
      'cancelled', () async {
    final codex = FakeCodexAppServer(
      onTurn: (turn) async {
        turn.delta('item/agentMessage/delta', 'msg-1', 'Working');
        // Seen live: an interrupted command gets no item/completed.
        turn.started({
          'type': 'commandExecution',
          'id': 'exec-sleep',
          'command': 'sleep 90',
          'cwd': temp.path,
          'status': 'inProgress',
          'commandActions': [
            {'type': 'unknown', 'command': 'sleep 90'},
          ],
        });
        await turn.interrupted.future;
        turn.end('interrupted');
      },
    );
    final runtime = runtimeOver(codex);
    await runtime.start();
    await runtime.send('Take your time');
    await pump(40);
    runtime.cancel();
    expect(await runtime.awaitTurn(), StopReason.cancelled);
    expect(codex.callsTo('turn/interrupt').single, {
      'threadId': 'thr-new',
      'turnId': 'turn-1',
    });
    expect(statuses().last, AgentActivityStatus.idle);
    final sleep = jsonDecode(
      rows().firstWhere((r) => r.role == SessionMessageRole.tool).toolJson!,
    );
    expect(sleep['status'], 'failed');
    await runtime.stop();
  });

  test('a refused interrupt is said; a turn Codex never ends after a cancel '
      'ends here, and its late end ends no later turn', () async {
    final stuck = Completer<void>();
    final second = Completer<void>();
    final codex = FakeCodexAppServer(
      onTurn: (turn) async {
        if (turn.id == 'turn-1') {
          turn.delta('item/agentMessage/delta', 'msg-1', 'Working');
          await stuck.future;
          turn.end('interrupted');
        } else {
          await second.future;
          turn.end('completed');
        }
      },
    )..refusesInterrupt = true;
    final runtime = runtimeOver(
      codex,
      interruptPatience: const Duration(milliseconds: 100),
    );
    await runtime.start();
    await runtime.send('Take your time');
    await pump(40);
    runtime.cancel();
    expect(await runtime.awaitTurn(), StopReason.cancelled);
    final said = rows().map((r) => r.text).join('\n');
    expect(said, contains('Codex refused the stop'));
    expect(said, contains('did not confirm the stop'));
    expect(statuses().last, AgentActivityStatus.idle);

    await runtime.send('Next');
    await pump(40);
    stuck.complete();
    await pump(40);
    expect(runtime.inTurn, isTrue, reason: 'the late end was turn-1');
    second.complete();
    expect(await runtime.awaitTurn(), StopReason.endTurn);
    await runtime.stop();
  });

  test('Codex dying mid-turn fails the turn and ends the session with its '
      'exit code', () async {
    final codex = FakeCodexAppServer(
      onTurn: (turn) async {
        turn.delta('item/agentMessage/delta', 'msg-1', 'Starting');
      },
    );
    final runtime = runtimeOver(codex);
    await runtime.start();
    await runtime.send('Go');
    await pump(40);
    await codex.die(3);
    await runtime.awaitTurn();
    expect(host.statuses.last.status, AgentActivityStatus.failed);
    final end = await runtime.ended;
    expect(end, isA<SessionExited>().having((e) => e.exitCode, 'code', 3));
  });

  test(
    'a usage limit fails the turn as a usage limit, with when it resets',
    () async {
      final codex = FakeCodexAppServer(
        onTurn: (turn) async {
          turn.server.notify('account/rateLimits/updated', {
            'rateLimits': {
              'primary': {
                'usedPercent': 100,
                'windowDurationMins': 300,
                'resetsAt': 1791128347,
              },
            },
          });
          turn.end(
            'failed',
            error: {
              'message': "You've hit your usage limit.",
              'codexErrorInfo': 'usageLimitExceeded',
              'additionalDetails': null,
            },
          );
        },
      );
      final runtime = runtimeOver(codex);
      await runtime.start();
      await runtime.send('More');
      await runtime.awaitTurn();
      final last = host.statuses.last;
      expect(last.status, AgentActivityStatus.failed);
      expect(last.failureReason, kProtocolUsageLimitReason);
      expect(last.evidence.join(' '), contains('1791128347'));
      await runtime.stop();
    },
  );

  test('a context window overflow ends the turn as max_tokens', () async {
    final codex = FakeCodexAppServer(
      onTurn: (turn) async => turn.end(
        'failed',
        error: {
          'message': 'The context window is full.',
          'codexErrorInfo': 'contextWindowExceeded',
        },
      ),
    );
    final runtime = runtimeOver(codex);
    await runtime.start();
    await runtime.send('Again');
    expect(await runtime.awaitTurn(), StopReason.maxTokens);
    await runtime.stop();
  });

  test('session/load resumes the Codex thread, replaying it without writing '
      'rows twice', () async {
    final codex = FakeCodexAppServer(threads: {});
    final old = codex.thread(
      'thr-old',
      name: 'Earlier work',
      turns: [
        {
          'id': 't0',
          'status': 'completed',
          'items': [
            {
              'type': 'userMessage',
              'id': 'u0',
              'content': [
                {'type': 'text', 'text': 'Hi', 'text_elements': <Object?>[]},
              ],
            },
            {'type': 'agentMessage', 'id': 'a0', 'text': 'Hello.'},
          ],
        },
      ],
    );
    final resumable = FakeCodexAppServer(threads: {'thr-old': old});
    final runtime = runtimeOver(resumable, resumeSessionId: 'thr-old');
    final outcome = await runtime.start();
    expect(outcome.resumed, isTrue);
    expect(outcome.agentSessionId, 'thr-old');
    expect(resumable.callsTo('thread/resume').single['threadId'], 'thr-old');
    expect(resumable.callsTo('thread/start'), isEmpty);
    expect(rows(), isEmpty);
    await runtime.stop();
    await codex.die(0);
  });

  for (final message in [
    'Model not found',
    'Working directory does not exist',
    'Method not found: thread/resume',
  ]) {
    test('resume preserves the thread when Codex reports "$message"', () async {
      final codex = FakeCodexAppServer()..resumeFailure = message;
      final runtime = runtimeOver(codex, resumeSessionId: 'thr-old');
      addTearDown(runtime.stop);
      await expectLater(
        runtime.start(),
        throwsA(predicate((e) => e.toString().contains(message))),
      );
      expect(codex.callsTo('thread/start'), isEmpty);
    });
  }

  test('a session the old adapter started, which Codex does not hold, goes '
      'on as a fresh thread and says so', () async {
    final codex = FakeCodexAppServer();
    final runtime = runtimeOver(codex, resumeSessionId: 'adapter-session');
    final outcome = await runtime.start();
    expect(outcome.resumed, isFalse);
    expect(outcome.agentSessionId, 'thr-new');
    expect(outcome.notices.join(' '), contains('no longer holds'));
    await runtime.stop();
  });

  test(
    'a stop closes Codex\'s stdin, and Codex ending ends the session',
    () async {
      final codex = FakeCodexAppServer();
      final runtime = runtimeOver(codex);
      await runtime.start();
      final stopped = runtime.stop();
      await pump();
      await codex.die(0);
      await stopped;
      expect(runtime.lifecycle.hasEnded, isTrue);
    },
  );

  test('a login needed at the start opens its link on this machine and says '
      'so in the chat, then the session starts', () async {
    final codex = FakeCodexAppServer(account: null);
    final opened = <Uri>[];
    var ids = 0;
    final runtime = AcpSessionRuntime(
      id: 'karmashala_s1',
      sessionId: 's1',
      agentId: 'codex-acp',
      agentName: 'Codex',
      spec: _spec,
      workingDirectory: temp.path,
      spawn: () async => openingLoginLinks(
        bridgedAcpTransport(_spec, codex.transport),
        open: opened.add,
        agentName: 'Codex',
      ),
      messages: SessionMessageDao(database),
      host: host,
      newId: () => 'm${++ids}',
      coalesce: const Duration(milliseconds: 20),
      stopPatience: const Duration(milliseconds: 200),
    );
    final outcome = await runtime.start();
    expect(outcome.agentSessionId, 'thr-new');
    expect(opened, [Uri.parse('https://auth.example.com/oauth?state=1')]);
    await settle(const Duration(milliseconds: 60));
    final said = rows().map((r) => r.text).join('\n');
    expect(said, contains('browser login was opened'));
    expect(said, contains('https://auth.example.com/oauth?state=1'));
    await runtime.stop();
  });

  test('the server opens a login link for an agent in WSL or behind a '
      'bridge; elsewhere the agent opens its own', () {
    const plain = AcpLaunchSpec();
    expect(serverOpensLoginLinks(EnvironmentKind.wsl, plain), isTrue);
    expect(serverOpensLoginLinks(EnvironmentKind.windowsNative, _spec), isTrue);
    expect(
      serverOpensLoginLinks(EnvironmentKind.windowsNative, plain),
      isFalse,
    );
    expect(serverOpensLoginLinks(null, plain), isFalse);
  });

  test('a line said into the chat waits for the end of a line the agent is '
      'still writing', () async {
    final out = StreamController<List<int>>();
    final errors = StreamController<String>();
    final wrapped = openingLoginLinks(
      AcpTransport.streams(
        output: out.stream,
        input: StreamController<List<int>>(),
        exitCode: Completer<int>().future,
        errorLines: errors.stream,
      ),
      open: (_) {},
      agentName: 'Agent',
    );
    final text = StringBuffer();
    wrapped.output.listen((bytes) => text.write(utf8.decode(bytes)));
    wrapped.errorLines.listen((_) {});
    out.add(utf8.encode('{"a":'));
    await pump();
    errors.add('Open https://login.example.com/x to log in');
    await pump();
    out.add(utf8.encode('1}\n'));
    await pump();
    final lines = const LineSplitter().convert(text.toString());
    expect(lines.first, '{"a":1}');
    expect(lines[1], contains('login.example.com'));
    expect(jsonDecode(lines[1]), isA<Map<String, Object?>>());
  });

  // Measured 2026-10-07: Codex out of credits prints its upgrade page on
  // stderr, and that link was opened as a login and the chat told the owner
  // to sign in.
  test('a usage limit that carries a link is not a login', () async {
    final out = StreamController<List<int>>();
    final errors = StreamController<String>();
    final opened = <Uri>[];
    final wrapped = openingLoginLinks(
      AcpTransport.streams(
        output: out.stream,
        input: StreamController<List<int>>(),
        exitCode: Completer<int>().future,
        errorLines: errors.stream,
      ),
      open: opened.add,
      agentName: 'Agent',
    );
    final text = StringBuffer();
    wrapped.output.listen((bytes) => text.write(utf8.decode(bytes)));
    wrapped.errorLines.listen((_) {});
    errors.add(
      'You’ve hit your usage limit. Upgrade to Pro '
      '(https://chatgpt.com/explore/pro), visit '
      'https://chatgpt.com/codex/settings/usage to purchase more credits or '
      'try again at 3:20 PM.',
    );
    await pump();
    expect(opened, isEmpty);
    expect(text.toString(), isNot(contains('log in')));

    // A real login after it is still opened.
    errors.add('Open https://login.example.com/x to log in');
    await pump();
    expect(opened, [Uri.parse('https://login.example.com/x')]);
  });

  JsonMap question(String id, String text, [List<String>? choices]) => {
    'id': id,
    'header': 'Choose',
    'question': text,
    'isOther': false,
    'isSecret': false,
    'options': choices == null
        ? null
        : [
            for (final c in choices) {'label': c, 'description': 'about $c'},
          ],
  };

  /// A turn asking [questions] once, its answer kept in [answered].
  FakeCodexAppServer asking(
    List<JsonMap> questions,
    void Function(Future<Object?>) answered,
  ) => FakeCodexAppServer(
    onTurn: (turn) async {
      final answer = turn.ask('item/tool/requestUserInput', {
        'itemId': 'ask-o',
        'questions': questions,
        'isBlocking': true,
      });
      answered(answer);
      await answer;
      turn.end('completed');
    },
  );

  // Codex's own TUI adds "None of the above" with a notes field only where
  // the question says `isOther`, and its CLI sends a free-form answer as
  // `user_note: <words>` (both read from codex-cli 0.160.0's strings).
  test("own words are offered where Codex says isOther, and go back as "
      'its user_note', () async {
    late Future<Object?> answered;
    final codex = asking([
      {
        ...question('q1', 'Which database?', ['sqlite', 'postgres']),
        'isOther': true,
      },
    ], (a) => answered = a);
    final runtime = runtimeOver(codex, risk: PermissionRisk.ask);
    await runtime.start();
    await runtime.send('Set it up');
    await pump(40);
    final open = runtime.openQuestion!;
    expect(open.questions.single.ownWords, isTrue);
    expect(open.questions.single.options.map((o) => o.label), [
      'sqlite',
      'postgres',
    ]);
    await runtime.answerQuestion(
      toolUseId: open.toolUseId,
      answers: const [AgentQuestionAnswer.text('duckdb')],
    );
    expect(await answered, {
      'answers': {
        'q1': {
          'answers': ['user_note: duckdb'],
        },
      },
    });
    await runtime.awaitTurn();
    await runtime.stop();
  });

  test('without isOther a question takes no own words, and a choice made '
      'on the card is the one sent', () async {
    late Future<Object?> answered;
    final codex = asking([
      question('q1', 'Which database?', ['sqlite', 'postgres']),
    ], (a) => answered = a);
    final runtime = runtimeOver(codex, risk: PermissionRisk.ask);
    await runtime.start();
    await runtime.send('Set it up');
    await pump(40);
    final open = runtime.openQuestion!;
    expect(open.questions.single.ownWords, isFalse);
    await expectLater(
      runtime.answerQuestion(
        toolUseId: open.toolUseId,
        answers: const [AgentQuestionAnswer.text('duckdb')],
      ),
      throwsA(isA<SessionPromptRefusal>()),
    );
    expect(runtime.hasOpenPermission, isTrue);
    await runtime.answerQuestion(
      toolUseId: open.toolUseId,
      answers: const [AgentQuestionAnswer.option(1)],
    );
    expect(await answered, {
      'answers': {
        'q1': {
          'answers': ['postgres'],
        },
      },
    });
    await runtime.awaitTurn();
    await runtime.stop();
  });

  test('a question with choices asks the person, even under autoRun, and '
      'the choice reaches Codex', () async {
    late Future<Object?> answered;
    final codex = FakeCodexAppServer(
      onTurn: (turn) async {
        answered = turn.ask('item/tool/requestUserInput', {
          'itemId': 'ask-1',
          'questions': [
            question('q1', 'Which database?', ['sqlite', 'postgres']),
          ],
          'isBlocking': true,
          'autoResolutionMs': null,
        });
        await answered;
        turn.end('completed');
      },
    );
    final runtime = runtimeOver(codex, risk: PermissionRisk.autoRun);
    await runtime.start();
    await runtime.send('Set it up');
    await pump(40);
    // Answering for the person would pick a choice they never saw.
    expect(runtime.hasOpenPermission, isTrue);
    expect(host.statuses.last.toolAsk?.toolName, 'Which database?');
    await runtime.answerPermission(approve: true);
    expect(await answered, {
      'answers': {
        'q1': {
          'answers': ['sqlite'],
        },
      },
    });
    await runtime.awaitTurn();
    await runtime.stop();
  });

  test('every choice is an option a client can pick, and the one picked is '
      'sent back', () async {
    late Future<Object?> answered;
    final codex = FakeCodexAppServer(
      onTurn: (turn) async {
        answered = turn.ask('item/tool/requestUserInput', {
          'itemId': 'ask-2',
          'questions': [
            question('q1', 'Which database?', ['sqlite', 'postgres']),
          ],
          'isBlocking': true,
        });
        await answered;
        turn.end('completed');
      },
    );
    final offered = <List<JsonMap>>[];
    await talkToAcpAgent(() async => codexAppServerBridge(codex.transport), (
      peer,
      init,
    ) async {
      peer.requests.listen((request) {
        final options = request.paramsMap['options']! as List;
        offered.add([for (final o in options) (o as Map).cast()]);
        request.respond({
          'outcome': {
            'outcome': 'selected',
            'optionId': options[1]['optionId'],
          },
        });
      });
      final created = await peer.call(AcpMethods.sessionNew, {
        'cwd': temp.path,
        'mcpServers': <Object?>[],
      });
      await peer.call(AcpMethods.sessionPrompt, {
        'sessionId': (created! as Map)['sessionId'],
        'prompt': [
          {'type': 'text', 'text': 'Set it up'},
        ],
      });
    });
    expect(offered.single.map((o) => (o['name'], o['kind'])), [
      ('sqlite', 'allow_always'),
      ('postgres', 'allow_always'),
      ('Skip the question', 'reject_once'),
    ]);
    expect(await answered, {
      'answers': {
        'q1': {
          'answers': ['postgres'],
        },
      },
    });
  });

  String said() => rows()
      .where((r) => r.role == SessionMessageRole.agent)
      .map((r) => r.text)
      .join('\n');

  // Codex's CLI reads such a question as "Answer:", which takes no empty
  // answer (0.160.0's strings): the words are the answer itself.
  test('a question with no options is answered in own words alone, sent as '
      'the answer itself', () async {
    late Future<Object?> answered;
    final codex = asking([
      question('q1', 'What should the table be called?'),
    ], (a) => answered = a);
    final runtime = runtimeOver(codex, risk: PermissionRisk.ask);
    await runtime.start();
    await runtime.send('Make a table');
    await pump(40);
    final open = runtime.openQuestion!;
    expect(open.questions.single.options, isEmpty);
    expect(open.questions.single.ownWords, isTrue);
    await runtime.answerQuestion(
      toolUseId: open.toolUseId,
      answers: const [AgentQuestionAnswer.text('orders')],
    );
    expect(await answered, {
      'answers': {
        'q1': {
          'answers': ['orders'],
        },
      },
    });
    await runtime.awaitTurn();
    await runtime.stop();
  });

  test('several questions are one card, answered at once; a secret one is '
      'still declined, and the chat says so', () async {
    late Future<Object?> answered;
    final codex = asking([
      question('q1', 'Which database?', ['sqlite', 'postgres']),
      {
        ...question('q2', 'Anything else?', ['no']),
        'isOther': true,
      },
      question('q3', 'Its name?'),
      {...question('q4', 'The password?'), 'isSecret': true},
    ], (a) => answered = a);
    final runtime = runtimeOver(codex, risk: PermissionRisk.ask);
    await runtime.start();
    await runtime.send('Set it up');
    await pump(40);
    final open = runtime.openQuestion!;
    expect(open.questions.map((q) => q.question), [
      'Which database?',
      'Anything else?',
      'Its name?',
    ]);
    await runtime.answerQuestion(
      toolUseId: open.toolUseId,
      answers: const [
        AgentQuestionAnswer.option(1),
        AgentQuestionAnswer.text('add an index'),
        AgentQuestionAnswer.text('shop'),
      ],
    );
    expect(await answered, {
      'answers': {
        'q1': {
          'answers': ['postgres'],
        },
        'q2': {
          'answers': ['user_note: add an index'],
        },
        'q3': {
          'answers': ['shop'],
        },
      },
    });
    await runtime.awaitTurn();
    expect(said(), contains('The password?'));
    expect(said(), contains('secret'));
    await runtime.stop();
  });

  test('repeated question text keeps each answer with its Codex ID', () async {
    late Future<Object?> answered;
    final codex = asking([
      for (final id in ['frontend', 'backend'])
        {
          ...question(id, 'Which region?', ['east', 'west']),
          'header': id,
        },
    ], (a) => answered = a);
    final runtime = runtimeOver(codex);
    addTearDown(runtime.stop);
    await runtime.start();
    await runtime.send('Deploy both');
    await pump(40);
    final result = await runtime.answerQuestion(
      toolUseId: runtime.openQuestion!.toolUseId,
      answers: const [
        AgentQuestionAnswer.option(0),
        AgentQuestionAnswer.option(1),
      ],
    );
    expect(await answered, {
      'answers': {
        'frontend': {
          'answers': ['east'],
        },
        'backend': {
          'answers': ['west'],
        },
      },
    });
    expect(result.answered, 'east; west');
    await runtime.awaitTurn();
  });

  test('a non-blocking question says Codex carries on, and closes when '
      'Codex resolves it itself', () async {
    late Future<Object?> answered;
    final asked = Completer<void>();
    final codex = FakeCodexAppServer(
      onTurn: (turn) async {
        answered = turn.ask('item/tool/requestUserInput', {
          'itemId': 'ask-nb',
          'questions': [
            question('q1', 'Tabs or spaces?', ['tabs', 'spaces']),
          ],
          'isBlocking': false,
        });
        asked.complete();
        await answered;
        turn.end('completed');
      },
    );
    final runtime = runtimeOver(codex, risk: PermissionRisk.ask);
    await runtime.start();
    await runtime.send('Format it');
    await asked.future;
    await pump(40);
    expect(runtime.hasOpenPermission, isTrue);
    codex.notify('serverRequest/resolved', {
      'threadId': 'thr-new',
      'requestId': codex.lastRequestId,
    });
    expect(await answered, {'answers': <String, Object?>{}});
    await runtime.awaitTurn();
    expect(runtime.hasOpenPermission, isFalse);
    expect(said(), contains('carries on'));
    await runtime.stop();
  });

  group("Codex's async questions", () {
    FakeCodexAppServer asyncAsking({
      Future<void> Function(FakeCodexTurn turn)? answering,
    }) => FakeCodexAppServer(
      onTurn: (turn) async {
        if (turn.id != 'turn-1' && answering != null) return answering(turn);
        if (turn.id == 'turn-1') {
          turn.completed({
            'type': 'agentMessage',
            'id': 'msg-async',
            'text': 'Done for now.',
            'phase': null,
            'memoryCitation': null,
            'delivery': 'async',
            'questions': [
              {
                'title': 'Ship it today?',
                'options': ['yes', 'no'],
              },
            ],
          });
        }
        turn.end('completed');
      },
    );

    test('are asked once the turn is over, and the answer goes back as the '
        'next message, in a turn of Codex\'s own', () async {
      final codex = asyncAsking();
      final runtime = runtimeOver(codex, risk: PermissionRisk.ask);
      await runtime.start();
      await runtime.send('Wrap up');
      expect(await runtime.awaitTurn(), StopReason.endTurn);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      final open = runtime.openQuestion!;
      expect(open.questions.single.question, 'Ship it today?');
      expect(open.questions.single.options.map((o) => o.label), ['yes', 'no']);
      await runtime.answerQuestion(
        toolUseId: open.toolUseId,
        answers: const [AgentQuestionAnswer.option(0)],
      );
      await pump(100);
      final turns = codex.callsTo('turn/start');
      expect(turns, hasLength(2));
      expect(turns.last['input'], [
        {'type': 'text', 'text': 'yes', 'text_elements': <Object?>[]},
      ]);
      expect(statuses().last, AgentActivityStatus.idle);
      await runtime.stop();
    });

    test('a message sent instead closes the card, and is the reply', () async {
      final codex = asyncAsking();
      final runtime = runtimeOver(codex, risk: PermissionRisk.ask);
      await runtime.start();
      await runtime.send('Wrap up');
      await runtime.awaitTurn();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(runtime.hasOpenPermission, isTrue);
      await runtime.send('Not today');
      await runtime.awaitTurn();
      await pump(40);
      expect(runtime.hasOpenPermission, isFalse);
      expect(codex.callsTo('turn/start'), hasLength(2));
      await runtime.stop();
    });

    test(
      'Stop reaches the turn the answer opened, as turn/interrupt',
      () async {
        final codex = asyncAsking(
          answering: (turn) async {
            await turn.interrupted.future;
            turn.end('interrupted');
          },
        );
        final runtime = runtimeOver(codex, risk: PermissionRisk.ask);
        await runtime.start();
        await runtime.send('Wrap up');
        await runtime.awaitTurn();
        await Future<void>.delayed(const Duration(milliseconds: 400));
        await runtime.answerQuestion(
          toolUseId: runtime.openQuestion!.toolUseId,
          answers: const [AgentQuestionAnswer.option(0)],
        );
        await pump(100);
        expect(statuses().last, AgentActivityStatus.working);
        expect(runtime.inTurn, isFalse, reason: 'no prompt opened it');
        expect(runtime.cancel(), isTrue);
        await pump(100);
        expect(codex.callsTo('turn/interrupt').single['turnId'], 'turn-2');
        expect(statuses().last, AgentActivityStatus.idle);
        await runtime.stop();
      },
    );
  });

  group("an MCP server's elicitation", () {
    FakeCodexAppServer eliciting(
      JsonMap request,
      void Function(Future<Object?>) answered,
    ) => FakeCodexAppServer(
      onTurn: (turn) async {
        final answer = turn.ask('mcpServer/elicitation/request', {
          'serverName': 'tracker',
          '_meta': null,
          ...request,
        });
        answered(answer);
        await answer;
        turn.end('completed');
      },
    );

    test('asking only consent is Allow / Decline / Cancel, and Allow '
        'accepts with nothing filled in', () async {
      late Future<Object?> answered;
      final codex = eliciting({
        'mode': 'form',
        'message': 'May I read your projects?',
        'requestedSchema': {
          'type': 'object',
          'properties': <String, Object?>{},
        },
      }, (a) => answered = a);
      final runtime = runtimeOver(codex, risk: PermissionRisk.autoRun);
      await runtime.start();
      await runtime.send('Ask me');
      await pump(40);
      // Consent is the person's, whatever the rung.
      final ask = host.statuses.last.toolAsk!;
      expect(ask.toolName, contains('May I read your projects?'));
      expect(ask.options.map((o) => o.name), ['Allow', 'Decline', 'Cancel']);
      await runtime.answerPermission(approve: true);
      expect(await answered, {
        'action': 'accept',
        'content': <String, Object?>{},
        '_meta': null,
      });
      await runtime.awaitTurn();
      await runtime.stop();
    });

    test('a form of text, a choice, yes or no and a number is one question '
        'card, its answers sent typed', () async {
      late Future<Object?> answered;
      final codex = eliciting({
        'mode': 'form',
        'message': 'New issue',
        'requestedSchema': {
          'type': 'object',
          'properties': {
            'title': {'type': 'string', 'title': 'Title'},
            'size': {
              'type': 'string',
              'title': 'Size',
              'oneOf': [
                {'const': 's', 'title': 'Small'},
                {'const': 'l', 'title': 'Large'},
              ],
            },
            'urgent': {'type': 'boolean', 'title': 'Urgent'},
            'points': {'type': 'integer', 'title': 'Points'},
          },
          'required': ['title'],
        },
      }, (a) => answered = a);
      final runtime = runtimeOver(codex, risk: PermissionRisk.ask);
      await runtime.start();
      await runtime.send('File it');
      await pump(40);
      final open = runtime.openQuestion!;
      expect(open.questions.map((q) => q.header), [
        'Title',
        'Size',
        'Urgent',
        'Points',
      ]);
      expect(open.questions.first.question, startsWith('New issue'));
      expect(open.questions.map((q) => q.ownWords), [true, false, false, true]);
      expect(open.questions[1].options.map((o) => o.label), ['Small', 'Large']);
      await runtime.answerQuestion(
        toolUseId: open.toolUseId,
        answers: const [
          AgentQuestionAnswer.text('Crash on start'),
          AgentQuestionAnswer.option(1),
          AgentQuestionAnswer.option(0),
          AgentQuestionAnswer.text('3'),
        ],
      );
      expect(await answered, {
        'action': 'accept',
        'content': {
          'title': 'Crash on start',
          'size': 'l',
          'urgent': true,
          'points': 3,
        },
        '_meta': null,
      });
      await runtime.awaitTurn();
      await runtime.stop();
    });

    test(
      'a non-finite number cancels the form and leaves Codex connected',
      () async {
        late Future<Object?> answered;
        final codex = eliciting({
          'mode': 'form',
          'message': 'Estimate',
          'requestedSchema': {
            'type': 'object',
            'properties': {
              'hours': {'type': 'number'},
            },
          },
        }, (a) => answered = a);
        final runtime = runtimeOver(codex);
        addTearDown(runtime.stop);
        await runtime.start();
        for (final input in ['1e999', 'NaN', '-Infinity', '1.5']) {
          await runtime.send('Estimate');
          await pump(40);
          await runtime.answerQuestion(
            toolUseId: runtime.openQuestion!.toolUseId,
            answers: [AgentQuestionAnswer.text(input)],
          );
          expect(await answered, {
            'action': input == '1.5' ? 'accept' : 'cancel',
            'content': input == '1.5' ? {'hours': 1.5} : null,
            '_meta': null,
          });
          await runtime.awaitTurn();
        }
      },
    );

    for (final (what, request) in <(String, JsonMap)>[
      (
        'a form with more in it',
        {
          'mode': 'form',
          'message': 'Pick labels',
          'requestedSchema': {
            'type': 'object',
            'properties': {
              'labels': {
                'type': 'array',
                'items': {
                  'type': 'string',
                  'enum': ['bug', 'ui'],
                },
              },
            },
          },
        },
      ),
      (
        'a link to open',
        {
          'mode': 'url',
          'message': 'Sign in to the tracker',
          'url': 'https://tracker.example.com/auth',
          'elicitationId': 'e1',
        },
      ),
    ]) {
      test('$what is cancelled, and the chat says why', () async {
        late Future<Object?> answered;
        final codex = eliciting(request, (a) => answered = a);
        final runtime = runtimeOver(codex);
        await runtime.start();
        await runtime.send('Ask me');
        await runtime.awaitTurn();
        expect((await answered)! as Map, containsPair('action', 'cancel'));
        expect(said(), contains('tracker'));
        expect(said(), contains('${request['message']}'));
        expect(said(), contains('cancelled'));
        await runtime.stop();
      });
    }
  });

  group("what is no one's turn is said in the chat, as a terminal session "
      'says it', () {
    List<(String, String)> said() => [
      for (final row in rows())
        if (SessionMessageTranscriptSource.project(row) case final m
            when m.role == 'error' || m.role == 'notice')
          (m.role, m.text),
    ];

    test('a failed turn is an error row with its words', () async {
      final codex = FakeCodexAppServer(
        onTurn: (turn) async => turn.end(
          'failed',
          error: {
            'message': 'stream disconnected before completion',
            'codexErrorInfo': null,
          },
        ),
      );
      final runtime = runtimeOver(codex);
      await runtime.start();
      await runtime.send('Go');
      await runtime.awaitTurn();
      expect(said(), [('error', 'stream disconnected before completion')]);
      await runtime.stop();
    });

    test('a usage limit is an error row too', () async {
      final codex = FakeCodexAppServer(
        onTurn: (turn) async => turn.end(
          'failed',
          error: {
            'message': "You've hit your usage limit.",
            'codexErrorInfo': 'usageLimitExceeded',
          },
        ),
      );
      final runtime = runtimeOver(codex);
      await runtime.start();
      await runtime.send('More');
      await runtime.awaitTurn();
      expect(said(), [('error', "You've hit your usage limit.")]);
      await runtime.stop();
    });

    test('an interrupted turn is a note', () async {
      final codex = FakeCodexAppServer(
        onTurn: (turn) async {
          await turn.interrupted.future;
          turn.end('interrupted');
        },
      );
      final runtime = runtimeOver(codex);
      await runtime.start();
      await runtime.send('Take your time');
      await pump(40);
      runtime.cancel();
      await runtime.awaitTurn();
      expect(said(), [('notice', 'Interrupted by you')]);
      await runtime.stop();
    });

    test('a compaction is a note', () async {
      final codex = FakeCodexAppServer(
        onTurn: (turn) async {
          turn.started({'type': 'contextCompaction', 'id': 'cmp-1'});
          turn.completed({'type': 'contextCompaction', 'id': 'cmp-1'});
          turn.end('completed');
        },
      );
      final runtime = runtimeOver(codex);
      await runtime.start();
      await runtime.send('/compact');
      await runtime.awaitTurn();
      expect(said(), [('notice', 'Codex compacted its context')]);
      await runtime.stop();
    });

    test('a review is said as Codex says it, its findings kept', () async {
      final codex = FakeCodexAppServer(
        onTurn: (turn) async {
          final entered = {
            'type': 'enteredReviewMode',
            'id': 'rv-1',
            'review': 'current changes',
          };
          turn.started(entered);
          turn.completed(entered);
          final exited = {
            'type': 'exitedReviewMode',
            'id': 'rv-2',
            'review': 'No issues found in the diff.',
          };
          turn.started(exited);
          turn.completed(exited);
          turn.end('completed');
        },
      );
      final runtime = runtimeOver(codex);
      await runtime.start();
      await runtime.send('/review');
      await runtime.awaitTurn();
      final shown = [
        for (final row in rows())
          if (SessionMessageTranscriptSource.project(row) case final m
              when m.role != 'user')
            (m.role, m.text),
      ];
      expect(shown, [
        ('notice', 'Code review started: current changes'),
        ('notice', 'Code review finished'),
        ('agent', 'No issues found in the diff.'),
      ]);
      await runtime.stop();
    });
  });
}
