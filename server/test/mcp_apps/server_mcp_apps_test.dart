import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agent_cli/descriptors.dart';
import 'package:karmashala_acp/karmashala_acp.dart' show JsonMap;
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_host/src/acp/acp_native_bridge.dart';
import 'package:karmashala_host/src/acp/acp_session_runtime.dart';
import 'package:karmashala_host/src/mcp_apps/server_mcp_apps.dart';
import 'package:karmashala_host/src/serve/server_features.dart';
import 'package:karmashala_session_engine/store.dart';
import 'package:test/test.dart';

import '../acp/fake_codex_app_server.dart';
import '../mcp/tools/tool_harness.dart';

/// An app from the client's request to its page and back into the session:
/// the data channel, the loopback server and the runtime are real, the agent
/// is a fake.
void main() {
  late ToolHarness h;
  late FakeCodexAppServer codex;
  late AcpSessionRuntime runtime;
  late ServerMcpApps apps;
  late List<(String, String)> sent;

  setUp(() async {
    h = ToolHarness();
    h.db.execute('PRAGMA foreign_keys = OFF;');
    sent = [];
    codex = FakeCodexAppServer(
      onTurn: (turn) async {
        turn.completed({
          'type': 'mcpToolCall',
          'id': 't1',
          'server': 'shop',
          'tool': 'show_cart',
          'status': 'completed',
          'arguments': {'id': 7},
          'mcpAppResourceUri': 'ui://shop/cart',
          'result': {
            'content': [
              {'type': 'text', 'text': 'two items'},
            ],
          },
        });
        turn.end('completed');
      },
    );
    const spec = AcpLaunchSpec(nativeBridge: AcpNativeBridge.codexAppServer);
    runtime = AcpSessionRuntime(
      id: 'karmashala_s1',
      sessionId: 's1',
      agentId: 'codex-acp',
      agentName: 'Codex',
      spec: spec,
      workingDirectory: h.tmp.path,
      spawn: () async => bridgedAcpTransport(spec, codex.transport),
      messages: SessionMessageDao(h.db),
      stopPatience: const Duration(milliseconds: 200),
    );
    apps = ServerMcpApps(
      runtimeOf: (id) => id == 's1' ? runtime : null,
      send: (id, text) async => sent.add((id, text)),
      nameOf: (_) => 'Fix the shop',
    );
    h.service.mcpAppsWork = apps;
    await runtime.start();
    await runtime.send('Show my cart');
    await runtime.awaitTurn();
  });

  tearDown(() async {
    await runtime.stop();
    await apps.close();
    h.dispose();
  });

  const open = McpAppOpen(sessionId: 's1', callId: 't1');

  Matcher refused(DataRefusalCode code) =>
      throwsA(isA<DataRefused>().having((r) => r.code, 'code', code));

  test('this server says it opens apps', () {
    expect(kServerFeatures, contains(McpAppOpen.feature));
  });

  test('opens on loopback, and a message the page proposes is sent once the '
      'person allows it', () async {
    final url = (await h.client.handleLater(open)).value;
    expect(url.host, '127.0.0.1');

    final socket = await WebSocket.connect(
      '${url.replace(scheme: 'ws')}/bridge',
      headers: {'origin': url.origin},
    );
    final frames = StreamIterator(
      socket.map((f) => jsonDecode(f as String) as JsonMap),
    );
    Future<JsonMap> next() async {
      expect(await frames.moveNext(), isTrue);
      return frames.current;
    }

    void app(JsonMap message) => socket.add(
      jsonEncode({
        't': 'app',
        'message': {'jsonrpc': '2.0', ...message},
      }),
    );
    Future<void> asked() async {
      for (var i = 0; i < 400 && !runtime.hasOpenPermission; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(runtime.hasOpenPermission, isTrue);
    }

    socket.add(jsonEncode({'t': 'hello', 'surface': <String, Object?>{}}));
    expect((await next())['html'], '<p>shop</p>');
    app({'id': 1, 'method': 'ui/initialize'});
    await next();
    app({'method': 'ui/notifications/initialized'});
    await next();
    await next();

    JsonMap message(int id, String text) => {
      'id': id,
      'method': 'ui/message',
      'params': {
        'role': 'user',
        'content': {'type': 'text', 'text': text},
      },
    };
    app(message(2, 'Buy it'));
    await asked();
    expect(sent, isEmpty);
    await runtime.answerPermission(approve: true);
    expect((await next())['message'], containsPair('result', isEmpty));
    expect(sent, [('s1', 'Buy it')]);

    app(message(3, 'Buy two'));
    await asked();
    await runtime.answerPermission(approve: false);
    expect((await next())['message'], contains('error'));
    expect(sent, hasLength(1));
    await socket.close();
  });

  test('the end of the session takes its page away', () async {
    final url = (await h.client.handleLater(open)).value;
    await runtime.stop();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final client = HttpClient();
    final response = await (await client.getUrl(url)).close();
    expect(response.statusCode, 404);
    client.close(force: true);
    await expectLater(
      h.client.handleLater(open),
      refused(DataRefusalCode.unavailable),
    );
  });

  test('a call that offers none, or a session not running, is refused in '
      'words', () async {
    for (final bad in const [
      McpAppOpen(sessionId: 's1', callId: 'other'),
      McpAppOpen(sessionId: 's2', callId: 't1'),
    ]) {
      await expectLater(
        h.client.handleLater(bad),
        refused(DataRefusalCode.unavailable),
      );
    }
  });

  test('a phone, or a client on another machine, is refused', () async {
    for (final link in [
      h.service.open((_) {}, phone: true),
      h.service.open((_) {}, device: 'laptop'),
    ]) {
      await expectLater(
        link.handleLater(open),
        refused(DataRefusalCode.denied),
      );
    }
  });
}
