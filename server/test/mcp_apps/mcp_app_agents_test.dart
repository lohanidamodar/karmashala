import 'dart:async';
import 'dart:io';

import 'package:agent_cli/descriptors.dart';
import 'package:agent_cli/stream.dart' show ToolActivity;
import 'package:karmashala_acp/karmashala_acp.dart' show AcpRpcError;
import 'package:karmashala_host/src/acp/acp_native_bridge.dart';
import 'package:karmashala_host/src/acp/acp_session_runtime.dart';
import 'package:karmashala_host/src/acp/acp_transport.dart';
import 'package:karmashala_host/src/mcp_apps/mcp_app_document.dart';
import 'package:karmashala_host/src/mcp_apps/mcp_app_tool.dart';
import 'package:karmashala_host/src/sessions/session_message_transcripts.dart';
import 'package:karmashala_session_engine/store.dart';
import 'package:karmashala_store/database.dart';
import 'package:test/test.dart';

import '../acp/acp_fixture.dart';
import '../acp/claude/fake_claude.dart';
import '../acp/fake_codex_app_server.dart';

const _uri = 'ui://shop/cart';

/// One MCP server's tools as both agents list them: one with an app, one a
/// page alone may call, one the model alone may.
const _tools = <Map<String, Object?>>[
  {
    'name': 'show_cart',
    '_meta': {
      'ui': {'resourceUri': _uri},
    },
  },
  {
    'name': 'add',
    '_meta': {
      'ui': {
        'visibility': ['app'],
      },
    },
  },
  {
    'name': 'secret',
    '_meta': {
      'ui': {
        'visibility': ['model'],
      },
    },
  },
  {'name': 'plain'},
];

/// What each agent's bridge and the runtime make of an MCP App: which calls
/// offer one, and that nothing a page asks for runs without the person.
/// Both agents are fakes shaped on live probes.
void main() {
  late AppDatabase database;
  late Directory temp;
  late RecordingHost host;
  var ids = 0;

  setUp(() {
    database = AppDatabase.memory();
    database.execute('PRAGMA foreign_keys = OFF;');
    temp = Directory.systemTemp.createTempSync('mcp_apps_test');
    host = RecordingHost();
  });

  tearDown(() {
    database.close();
    temp.deleteSync(recursive: true);
  });

  AcpSessionRuntime runtime(
    AcpLaunchSpec spec,
    Future<AcpTransport> Function() spawn, {
    PermissionRisk? risk,
  }) {
    return AcpSessionRuntime(
      id: 'karmashala_s1',
      sessionId: 's1',
      agentId: 'agent',
      agentName: 'Agent',
      spec: spec,
      workingDirectory: temp.path,
      spawn: () async => bridgedAcpTransport(spec, await spawn()),
      messages: SessionMessageDao(database),
      host: host,
      risk: risk,
      newId: () => 'm${++ids}',
      coalesce: const Duration(milliseconds: 10),
      stopPatience: const Duration(milliseconds: 300),
    );
  }

  Future<void> until(bool Function() condition) async {
    for (var i = 0; i < 400 && !condition(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(condition(), isTrue, reason: 'condition never held');
  }

  List<ToolActivity> activities() => [
    for (final row in SessionMessageDao(database).listAfter('s1'))
      ?SessionMessageTranscriptSource.project(row).tool,
  ];

  AgentToolAsk ask() => host.statuses.last.toolAsk!;
  AgentActivityStatus status() => host.statuses.last.status;

  /// What holds of either agent, once it has finished a call that offers an
  /// app and is idle. [ran] counts the calls the MCP server got from a page.
  void pageActs(
    Future<AcpSessionRuntime> Function({PermissionRisk? risk}) open,
    int Function() ran,
  ) {
    test("a page's call is put to the person whole, and runs once "
        'allowed', () async {
      final rt = await open();
      final call = rt.appCall('t1')!;
      final reply = rt.callAppTool(call, 'add', {
        'name': 'harmless',
        'nested': {'sku': 'x'},
      });
      await until(() => rt.hasOpenPermission);
      expect(ran(), 0);
      expect(status(), AgentActivityStatus.awaitingApproval);
      expect(ask().toolName, 'mcp__shop__add');
      expect(ask().reason, contains('browser'));
      final shown = summarizeToolAsk(ask());
      expect(shown.action, 'use add (shop)');
      expect(shown.subject, allOf(contains('harmless'), contains('"sku"')));
      expect(ask().options.map((o) => o.kind), ['allow_once', 'reject_once']);
      await rt.answerPermission(approve: true);
      expect((await reply)['content'], [
        {'type': 'text', 'text': 'counted'},
      ]);
      expect(ran(), 1);
      // No turn is open, so nothing is left working.
      expect(status(), AgentActivityStatus.idle);
      await rt.stop();
    });

    test('a rejected call never runs', () async {
      final rt = await open();
      final reply = rt.callAppTool(rt.appCall('t1')!, 'add', {});
      final refused = expectLater(
        reply,
        throwsA(
          isA<AcpRpcError>().having(
            (e) => e.message,
            'message',
            contains('rejected'),
          ),
        ),
      );
      await until(() => rt.hasOpenPermission);
      await rt.answerPermission(approve: false);
      await refused;
      expect(ran(), 0);
      await rt.stop();
    });

    test('the person is asked even where the session runs tools '
        'unasked', () async {
      final rt = await open(risk: PermissionRisk.bypass);
      final reply = rt.callAppTool(rt.appCall('t1')!, 'add', {});
      await until(() => rt.hasOpenPermission);
      expect(ran(), 0);
      await rt.answerPermission(approve: true);
      await reply;
      await rt.stop();
    });

    test("a tool for the model alone, or not there, is neither asked about "
        'nor run', () async {
      final rt = await open();
      for (final name in ['secret', 'nowhere']) {
        await expectLater(
          rt.callAppTool(rt.appCall('t1')!, name, {}),
          throwsA(
            isA<AcpRpcError>().having((e) => e.code, 'code', kMcpAppRefused),
          ),
        );
      }
      expect(rt.hasOpenPermission, isFalse);
      expect(ran(), 0);
      await rt.stop();
    });

    test('arguments too long to show whole are refused unasked', () async {
      final rt = await open();
      expect(
        () => rt.callAppTool(rt.appCall('t1')!, 'add', {
          'a': 'x' * kMcpAppMaxShown,
        }),
        throwsA(isA<McpAppRefusal>()),
      );
      expect(rt.hasOpenPermission, isFalse);
      await rt.stop();
    });

    test('a message is asked about in full, at any rung', () async {
      final rt = await open(risk: PermissionRisk.bypass);
      final text = 'a' * kMcpAppMaxShown;
      final sent = rt.askAppMessage(rt.appCall('t1')!, text);
      await until(() => rt.hasOpenPermission);
      expect(summarizeToolAsk(ask()).subject, text);
      await rt.answerPermission(approve: true);
      expect(await sent, isTrue);

      final unsent = rt.askAppMessage(rt.appCall('t1')!, 'b');
      await until(() => rt.hasOpenPermission);
      await rt.answerPermission(approve: false);
      expect(await unsent, isFalse);
      await rt.stop();
    });

    test("a page's ask outlives a turn that ends beside it", () async {
      final rt = await open();
      final sent = rt.askAppMessage(rt.appCall('t1')!, 'hello');
      await until(() => rt.hasOpenPermission);
      await rt.send('go on');
      await rt.awaitTurn();
      await until(() => status() == AgentActivityStatus.awaitingApproval);
      expect(rt.hasOpenPermission, isTrue);
      await rt.answerPermission(approve: true);
      expect(await sent, isTrue);
      expect(status(), AgentActivityStatus.idle);
      await rt.stop();
    });

    test('the page is read from the MCP server that offered it', () async {
      final rt = await open();
      final page = McpAppDocument.fromRead(
        await rt.readAppResource(rt.appCall('t1')!, _uri),
        uri: _uri,
      );
      expect(page.html, '<p>shop</p>');
      await rt.stop();
    });

    test('an ended session offers none', () async {
      final rt = await open();
      final call = rt.appCall('t1')!;
      await rt.stop();
      expect(rt.appCall('t1'), isNull);
      await expectLater(
        rt.readAppResource(call, _uri),
        throwsA(isA<Exception>()),
      );
      expect(await rt.askAppMessage(call, 'x'), isFalse);
    });
  }

  group('Claude', () {
    final spec = claudeAcpDescriptor.acp!;
    late FakeClaudeMachine machine;

    Future<AcpSessionRuntime> open({
      PermissionRisk? risk,
      bool checksAppCalls = true,
      String tool = 'mcp__shop__show_cart',
      bool isError = false,
      List<Json> servers = const [
        {'name': 'shop', 'status': 'connected', 'tools': _tools},
      ],
    }) async {
      machine = FakeClaudeMachine(
        mcpServers: servers,
        checksAppCalls: checksAppCalls,
        turns: [
          (c, _) async {
            c.toolUse('t1', tool, {'id': 7});
            c.toolResult(
              't1',
              [
                {'type': 'text', 'text': 'two items'},
              ],
              isError: isError,
              toolUseResult: {
                'content': 'two items',
                'structuredContent': {'items': 2},
                '_meta': {'k': 'v'},
              },
            );
            // The model reads the result before it ends the turn.
            await Future<void>.delayed(const Duration(milliseconds: 30));
            c.result();
          },
          (c, _) async => c.result(),
        ],
      );
      final rt = runtime(spec, machine.spawn, risk: risk);
      await rt.start();
      await rt.send('Show my cart');
      await rt.awaitTurn();
      return rt;
    }

    test('tells MCP servers it can show apps', () {
      expect(spec.environment['CLAUDE_CODE_MCP_APPS_HOST'], '1');
    });

    test('a finished call whose tool has a page offers it, with its '
        'arguments and whole result', () async {
      final rt = await open();
      final call = rt.appCall('t1')!;
      expect((call.server, call.tool, call.uri), ('shop', 'show_cart', _uri));
      expect(call.callsTools, isTrue);
      expect(call.arguments, {'id': 7});
      expect(call.result, {
        'content': [
          {'type': 'text', 'text': 'two items'},
        ],
        'structuredContent': {'items': 2},
        '_meta': {'k': 'v'},
      });
      final row = activities().single;
      expect(row.app!.toJson(), {
        'callId': 't1',
        'server': 'shop',
        'tool': 'show_cart',
      });
      // The plain result stays what it was.
      expect(row.output, 'two items');
      expect(row.name, 'mcp__shop__show_cart');
      await rt.stop();
    });

    test('a server named with spaces is still found by its tool', () async {
      final rt = await open(
        tool: 'mcp__My_shop__show_cart',
        servers: [
          {'name': 'My shop', 'status': 'connected', 'tools': _tools},
        ],
      );
      expect(rt.appCall('t1')!.server, 'My shop');
      await rt.stop();
    });

    test('no app: a tool without a page, a failed call, a Claude that lists '
        'no tools', () async {
      for (final rt in [
        await open(tool: 'mcp__shop__plain'),
        await open(isError: true),
        await open(servers: const []),
      ]) {
        expect(rt.appCall('t1'), isNull);
        expect(activities().last.app, isNull);
        await rt.stop();
      }
    });

    test('one that cannot ask first says its page calls nothing, and runs '
        'nothing', () async {
      final rt = await open(checksAppCalls: false);
      final call = rt.appCall('t1')!;
      expect(call.callsTools, isFalse);
      await expectLater(
        rt.callAppTool(call, 'add', {}),
        throwsA(isA<AcpRpcError>()),
      );
      expect(machine.current.controls('mcp_call'), isEmpty);
      await rt.stop();
    });

    test('a call is asked for with its check on, kept from the model, and a '
        'no interrupts nothing', () async {
      final rt = await open();
      final reply = rt.callAppTool(rt.appCall('t1')!, 'add', {'n': 1});
      final done = reply.then((_) {}, onError: (Object _) {});
      await until(() => rt.hasOpenPermission);
      await rt.answerPermission(approve: false);
      await done;
      expect(machine.current.controls('mcp_call').single, {
        'subtype': 'mcp_call',
        'tool': 'mcp__shop__add',
        'arguments': {'n': 1},
        'check_permissions': true,
        'result_not_for_model': true,
        'soft_error_result': true,
      });
      expect(machine.current.mcpAnswers.single, isNot(contains('interrupt')));
      await rt.stop();
    });

    group('a page', () {
      pageActs(
        ({risk}) => open(risk: risk),
        () => machine.current.ranMcp.length,
      );
    });
  });

  group('Codex', () {
    const spec = AcpLaunchSpec(
      arguments: ['app-server'],
      nativeBridge: AcpNativeBridge.codexAppServer,
      modeNames: {
        PermissionRisk.ask: ['workspace-write'],
        PermissionRisk.bypass: ['agent-full-access'],
      },
    );
    late FakeCodexAppServer codex;

    Future<AcpSessionRuntime> open({
      PermissionRisk? risk,
      String status = 'completed',
      String? uri = _uri,
    }) async {
      var first = true;
      codex =
          FakeCodexAppServer(
              onTurn: (turn) async {
                if (first) {
                  first = false;
                  final item = {
                    'type': 'mcpToolCall',
                    'id': 't1',
                    'server': 'shop',
                    'tool': 'show_cart',
                    'arguments': {'id': 7},
                    'mcpAppResourceUri': uri,
                  };
                  turn.started({...item, 'status': 'inProgress'});
                  turn.completed({
                    ...item,
                    'status': status,
                    'result': {
                      'content': [
                        {'type': 'text', 'text': 'two items'},
                      ],
                      'structuredContent': {'items': 2},
                      '_meta': null,
                    },
                  });
                }
                turn.end('completed');
              },
            )
            ..mcpTools = {
              'shop': {for (final tool in _tools) '${tool['name']}': tool},
            };
      final rt = runtime(spec, () async => codex.transport, risk: risk);
      await rt.start();
      await rt.send('Show my cart');
      await rt.awaitTurn();
      return rt;
    }

    test('a finished call with a page offers it', () async {
      final rt = await open();
      final call = rt.appCall('t1')!;
      expect((call.server, call.tool, call.uri), ('shop', 'show_cart', _uri));
      expect(call.arguments, {'id': 7});
      expect(call.result, {
        'content': [
          {'type': 'text', 'text': 'two items'},
        ],
        'structuredContent': {'items': 2},
      });
      expect(activities().single.app!.server, 'shop');
      await rt.stop();
    });

    test('no app: a failed call, or one with no page', () async {
      for (final rt in [await open(status: 'failed'), await open(uri: null)]) {
        expect(rt.appCall('t1'), isNull);
        await rt.stop();
      }
    });

    group('a page', () {
      pageActs(
        ({risk}) => open(risk: risk),
        () => codex.callsTo('mcpServer/tool/call').length,
      );
    });
  });
}
