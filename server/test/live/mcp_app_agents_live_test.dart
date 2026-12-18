@Tags(['live-acp'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agent_cli/descriptors.dart';
import 'package:agent_cli/process.dart';
import 'package:agent_cli/stream.dart' show McpAppRef;
import 'package:karmashala_acp/karmashala_acp.dart' show McpServerStdio;
import 'package:karmashala_host/src/acp/acp_runtimes.dart';
import 'package:karmashala_host/src/mcp_apps/server_mcp_apps.dart';
import 'package:karmashala_session_engine/store.dart';
import 'package:karmashala_store/database.dart';
import 'package:test/test.dart';

import '../acp/acp_fixture.dart' show RecordingHost;

/// An MCP App from a real agent: the person's own `claude` and `codex`, a
/// small MCP server of the test's own that offers an app, and the bridge its
/// page would hold. Opt-in: it spends one short model turn on each agent, so
/// it skips unless KARMASHALA_LIVE_ACP=1.
void main() {
  final live = Platform.environment['KARMASHALA_LIVE_ACP'] == '1';
  for (final (name, command, agentId, descriptor) in [
    ('claude', 'claude', AgentIds.claudeAcp, claudeAcpDescriptor),
    ('codex', 'codex', AgentIds.codexAcp, codexAcpDescriptor),
  ]) {
    final executable = live ? _find(command) : null;
    test(
      '$name: the model\'s call offers its app, and what the page asks is put '
      'to the person first',
      () => _exercise(name, executable!, agentId, descriptor.acp!),
      skip: !live
          ? 'set KARMASHALA_LIVE_ACP=1 to run the real $name'
          : executable == null
          ? 'no $name found'
          : null,
      timeout: const Timeout(Duration(minutes: 4)),
    );
  }
}

String? _find(String command) {
  final found = Process.runSync(Platform.isWindows ? 'where' : 'which', [
    command,
  ]);
  final first = '${found.stdout}'.split(RegExp(r'\r?\n')).first.trim();
  return found.exitCode != 0 || first.isEmpty ? null : first;
}

Future<void> _exercise(
  String name,
  String executable,
  String agentId,
  AcpLaunchSpec spec,
) async {
  final folder = Directory.systemTemp.createTempSync('mcp_app_live');
  final calls = File('${folder.path}/calls.log')..createSync();
  final script = File('${folder.path}/server.dart')
    ..writeAsStringSync(_mcpServer);
  final work = Directory('${folder.path}/work')..createSync();
  List<String> ran() => calls.readAsLinesSync();

  final environment = ExecutionEnvironment(
    id: 'local',
    kind: Platform.isWindows
        ? EnvironmentKind.windowsNative
        : EnvironmentKind.localPosix,
    name: 'local',
    createdAt: DateTime.now().toUtc(),
  );
  final database = AppDatabase.memory()..execute('PRAGMA foreign_keys = OFF;');
  final messages = SessionMessageDao(database);
  final host = RecordingHost();
  final runtime =
      AcpRuntimes(
        messages: messages,
        host: host,
        runnerFor: (env) => const CommandRunnerFactory().forEnvironment(env!),
      ).start(
        AcpSessionStart(
          sessionId: 's1',
          hostSessionId: 'karmashala_s1',
          agentId: agentId,
          agentName: name,
          spec: spec,
          executable: executable,
          arguments: spec.argumentsFor(linux: Platform.isLinux),
          directory: EnvironmentPath(
            environmentId: environment.id,
            path: work.path,
          ),
          environment: environment,
          removed: const {'CLAUDECODE', 'CLAUDE_CODE_ENTRYPOINT'},
          mcpBridge: McpServerStdio(
            'ksapp',
            command: Platform.resolvedExecutable,
            args: [script.path, calls.path],
          ),
          risk: PermissionRisk.ask,
        ),
      );
  final sent = <String>[];
  final apps = ServerMcpApps(
    runtimeOf: (_) => runtime,
    send: (_, text) async => sent.add(text),
    nameOf: (_) => 'Live',
  );
  WebSocket? page;
  try {
    await runtime.start();
    if (name == 'claude') await runtime.setConfigOption('model', 'haiku');
    await runtime.send(
      'Call the show_counter tool of the ksapp MCP server with start 3 (search '
      'for it with your tool search if it is deferred), then reply with: ok',
    );
    var settled = false;
    unawaited(runtime.awaitTurn().whenComplete(() => settled = true));
    while (!settled) {
      if (runtime.hasOpenPermission) {
        await runtime.answerPermission(approve: true);
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final rows = [
      for (final row in messages.listAfter('s1'))
        '${row.role.name} ${row.text} ${row.toolJson ?? ''}',
    ].join('\n');
    expect(ran(), ['show_counter {"start":3}'], reason: rows);
    final offered = [
      for (final row in messages.listAfter('s1'))
        if (row.toolJson case final json?)
          if (jsonDecode(json) case {
            '_meta': {'karmashala': {'mcpApp': final app}},
          })
            McpAppRef.fromJson(app)!,
    ].single;
    expect((offered.server, offered.tool), ('ksapp', 'show_counter'));

    final url = await apps.open('s1', offered.callId);
    page = await WebSocket.connect(
      '${url.replace(scheme: 'ws')}/bridge',
      headers: {'origin': url.origin},
    );
    final heard = StreamController<Map<String, Object?>>.broadcast();
    page.listen((frame) {
      stdout.writeln('$name page heard: $frame');
      final said = jsonDecode('$frame') as Map<String, Object?>;
      if (said['message'] case final Map<String, Object?> m) heard.add(m);
    });
    void say(Map<String, Object?> message) => page!.add(
      jsonEncode({
        't': 'app',
        'message': {'jsonrpc': '2.0', ...message},
      }),
    );
    var id = 0;
    Future<Map<String, Object?>> ask(
      String method,
      Map<String, Object?> params, {
      bool? person,
    }) async {
      final request = ++id;
      final answer = heard.stream.firstWhere((m) => m['id'] == request);
      say({'id': request, 'method': method, 'params': params});
      if (person != null) {
        final before = ran();
        final waited = Stopwatch()..start();
        while (!runtime.hasOpenPermission) {
          expect(
            waited.elapsed,
            lessThan(const Duration(seconds: 30)),
            reason: '$method was never put to the person',
          );
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(ran(), before, reason: 'it ran before the person answered');
        await runtime.answerPermission(approve: person);
      }
      return answer.timeout(const Duration(seconds: 30));
    }

    page.add(
      jsonEncode({
        't': 'hello',
        'surface': {'theme': 'dark', 'width': 600},
      }),
    );
    final hello = await ask('ui/initialize', {
      'protocolVersion': '2026-01-26',
      'appInfo': {'name': 'counter', 'version': '1'},
      'appCapabilities': <String, Object?>{},
    });
    expect(hello['result'], isNotNull);
    say({'method': 'ui/notifications/initialized'});

    Map<String, Object?> call(String tool) => {
      'name': tool,
      'arguments': {'by': 1},
    };
    final allowed = await ask('tools/call', call('add'), person: true);
    expect(jsonEncode(allowed['result']), contains('ran add'));
    expect(ran().last, 'add {"by":1}');

    final denied = await ask('tools/call', call('add'), person: false);
    expect(jsonEncode(denied), isNot(contains('ran add')));
    expect(ran(), hasLength(2));

    final hidden = await ask('tools/call', call('model_only'));
    expect(hidden['error'], isNotNull);
    expect(runtime.hasOpenPermission, isFalse);
    expect(ran(), hasLength(2));

    final message = {
      'role': 'user',
      'content': [
        {'type': 'text', 'text': 'hello from the page'},
      ],
    };
    await ask('ui/message', message, person: false);
    expect(sent, isEmpty);
    await ask('ui/message', message, person: true);
    expect(sent, ['hello from the page']);
  } finally {
    await page?.close();
    await apps.close();
    await runtime.stop();
    database.close();
    try {
      folder.deleteSync(recursive: true);
    } on FileSystemException {
      // The MCP server may still hold its folder for a moment.
    }
  }
}

/// Logs each tool it runs to the file it is given.
const _mcpServer = r'''
import 'dart:convert';
import 'dart:io';

void main(List<String> args) {
  final log = File(args.single);
  Map<String, Object?> tool(String name, Map<String, Object?> ui) => {
    'name': name,
    'description': 'The $name tool',
    'inputSchema': {
      'type': 'object',
      'properties': {'start': {'type': 'number'}, 'by': {'type': 'number'}},
    },
    '_meta': {'ui': ui},
  };
  stdin.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
    final message = jsonDecode(line) as Map;
    final id = message['id'];
    if (id == null) return;
    final params = message['params'] as Map? ?? const {};
    Object? result;
    switch (message['method']) {
      case 'initialize':
        result = {
          'protocolVersion': params['protocolVersion'],
          'capabilities': {'tools': {}, 'resources': {}},
          'serverInfo': {'name': 'ksapp', 'version': '1'},
        };
      case 'tools/list':
        result = {
          'tools': [
            tool('show_counter', {
              'resourceUri': 'ui://ksapp/counter',
              'visibility': ['model', 'app'],
            }),
            tool('add', {'visibility': ['app']}),
            tool('model_only', {'visibility': ['model']}),
          ],
        };
      case 'resources/list':
        result = {
          'resources': [
            {
              'uri': 'ui://ksapp/counter',
              'name': 'counter',
              'mimeType': 'text/html;profile=mcp-app',
            },
          ],
        };
      case 'resources/templates/list':
        result = {'resourceTemplates': []};
      case 'resources/read':
        result = {
          'contents': [
            {
              'uri': 'ui://ksapp/counter',
              'mimeType': 'text/html;profile=mcp-app',
              'text': '<!doctype html><p>counter</p>',
            },
          ],
        };
      case 'tools/call':
        log.writeAsStringSync(
          '${params['name']} ${jsonEncode(params['arguments'])}\n',
          mode: FileMode.append,
          flush: true,
        );
        result = {
          'content': [
            {'type': 'text', 'text': 'ran ${params['name']}'},
          ],
        };
      case 'ping':
        result = {};
    }
    stdout.writeln(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        if (result != null) 'result': result,
        if (result == null)
          'error': {'code': -32601, 'message': 'no such method'},
      }),
    );
  });
}
''';
