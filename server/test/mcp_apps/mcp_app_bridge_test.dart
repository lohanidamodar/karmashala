import 'dart:async';

import 'package:karmashala_host/src/mcp_apps/mcp_app_bridge.dart';
import 'package:karmashala_host/src/mcp_apps/mcp_app_call.dart';
import 'package:karmashala_host/src/mcp_apps/mcp_app_csp.dart';
import 'package:karmashala_host/src/mcp_apps/mcp_app_document.dart';
import 'package:karmashala_host/src/mcp_apps/mcp_app_tool.dart';
import 'package:test/test.dart';

typedef Json = Map<String, Object?>;

class _Session implements McpAppSession {
  final reads = <String>[];
  final calls = <(String, Json)>[];
  final messages = <String>[];
  Future<Json> Function()? answer;
  Object? refuse;

  @override
  Future<Json> readResource(String uri) async {
    reads.add(uri);
    return {'contents': <Object?>[]};
  }

  @override
  Future<Json> callTool(String tool, Json arguments) async {
    calls.add((tool, arguments));
    if (refuse case final refusal?) throw refusal;
    return answer == null ? {'content': <Object?>[]} : await answer!();
  }

  @override
  Future<void> sendMessage(String text) async {
    if (refuse case final refusal?) throw refusal;
    messages.add(text);
  }
}

/// The host's end of the MCP Apps bridge: what a page may say, when, and
/// what each thing it says comes to.
void main() {
  late _Session session;
  late List<Json> said;
  late List<double> heights;
  late List<String> links;
  late bool opensLinks;
  late McpAppBridge bridge;

  McpAppBridge make({bool callsTools = true}) => McpAppBridge(
    call: McpAppCall(
      toolCallId: 't1',
      server: 'shop',
      tool: 'show_cart',
      uri: 'ui://shop/cart',
      arguments: const {'id': 7},
      result: const {
        'content': [
          {'type': 'text', 'text': 'two items'},
        ],
        'structuredContent': {'items': 2},
      },
      callsTools: callsTools,
    ),
    csp: McpAppCsp.fromMeta({
      'connectDomains': ['https://api.example.com'],
    }),
    session: session,
    surface: const McpAppSurface(theme: 'dark', width: 700, locale: 'en-GB'),
    say: said.add,
    resize: heights.add,
    openLink: (uri) async {
      links.add('$uri');
      return opensLinks;
    },
  );

  setUp(() {
    session = _Session();
    said = [];
    heights = [];
    links = [];
    opensLinks = true;
    bridge = make();
  });

  Future<void> settle() => Future<void>.delayed(Duration.zero);

  Future<Json> ask(String method, [Object? params, Object id = 9]) async {
    said.removeWhere((m) => m['id'] == id);
    bridge.hear({
      'jsonrpc': '2.0',
      'id': id,
      'method': method,
      'params': ?params,
    });
    await settle();
    return said.lastWhere((m) => m['id'] == id && !m.containsKey('method'));
  }

  void tell(String method, [Object? params]) =>
      bridge.hear({'jsonrpc': '2.0', 'method': method, 'params': ?params});

  Future<void> open() async {
    await ask('ui/initialize', {
      'protocolVersion': '2026-01-26',
      'appCapabilities': <String, Object?>{},
    }, 1);
    tell('ui/notifications/initialized');
  }

  Matcher fails(int code, [String words = '']) => isA<Json>().having(
    (m) => m['error'],
    'error',
    isA<Json>()
        .having((e) => e['code'], 'code', code)
        .having((e) => e['message'], 'message', contains(words)),
  );

  test('initialize answers the version, what the host does, and where the '
      'page is', () async {
    final result = (await ask('ui/initialize'))['result'] as Json;
    expect(result['protocolVersion'], '2026-01-26');
    expect((result['hostInfo'] as Json)['name'], 'Karmashala');
    final can = result['hostCapabilities'] as Json;
    expect(can.keys, containsAll(['openLinks', 'serverTools', 'logging']));
    expect(can['sandbox'], {
      'csp': {
        'connectDomains': ['https://api.example.com'],
      },
    });
    final where = result['hostContext'] as Json;
    expect(where['theme'], 'dark');
    expect(where['displayMode'], 'inline');
    expect(where['availableDisplayModes'], ['inline']);
    expect(where['locale'], 'en-GB');
    expect(where['containerDimensions'], {
      'width': 700,
      'maxHeight': kMcpAppMaxHeight,
    });
    expect(
      (where['toolInfo'] as Json)['tool'],
      containsPair('name', 'show_cart'),
    );
  });

  test('a host that calls no tools does not say it does', () async {
    bridge = make(callsTools: false);
    final result = (await ask('ui/initialize'))['result'] as Json;
    expect(result['hostCapabilities'], isNot(contains('serverTools')));
    tell('ui/notifications/initialized');
    expect(await ask('tools/call', {'name': 'x'}), fails(-32000));
    expect(session.calls, isEmpty);
  });

  test('nothing is sent before the page says it is initialized; then its '
      'input, then its result, once', () async {
    await ask('ui/initialize');
    expect(said.where((m) => m.containsKey('method')), isEmpty);
    tell('ui/notifications/initialized');
    tell('ui/notifications/initialized');
    final sent = said.where((m) => m.containsKey('method')).toList();
    expect(sent.map((m) => m['method']), [
      'ui/notifications/tool-input',
      'ui/notifications/tool-result',
    ]);
    expect(sent.first['params'], {
      'arguments': {'id': 7},
    });
    expect((sent.last['params'] as Json)['structuredContent'], {'items': 2});
  });

  test('a page that never initialized may only ping', () async {
    tell('ui/notifications/initialized');
    expect(said, isEmpty);
    expect((await ask('ping'))['result'], isEmpty);
    expect(await ask('tools/call', {'name': 'add'}), fails(-32600));
    expect(await ask('ui/message', {'role': 'user'}), fails(-32600));
    expect(session.calls, isEmpty);
  });

  group('once open', () {
    setUp(open);

    test('a tool call goes to the session and its result comes back', () async {
      session.answer = () async => {
        'content': [
          {'type': 'text', 'text': 'added'},
        ],
      };
      final reply = await ask('tools/call', {
        'name': 'add',
        'arguments': {'sku': 'a'},
      });
      expect(session.calls.single.$1, 'add');
      expect(session.calls.single.$2, {'sku': 'a'});
      expect((reply['result'] as Json)['content'], hasLength(1));
    });

    test('a refused call is an error in the words given', () async {
      session.refuse = const McpAppRefusal('the person said no');
      expect(
        await ask('tools/call', {'name': 'add'}),
        fails(-32000, 'the person said no'),
      );
    });

    test('a failure inside is an error, never a hang', () async {
      session.refuse = StateError('boom');
      expect(await ask('tools/call', {'name': 'add'}), fails(-32603));
    });

    test('a call with no name or odd arguments is invalid', () async {
      expect(await ask('tools/call', {'name': ''}), fails(-32602));
      expect(await ask('tools/call', 'x'), fails(-32602));
      expect(
        await ask('tools/call', {'name': 'a', 'arguments': 'x'}),
        fails(-32602),
      );
      expect(session.calls, isEmpty);
    });

    test('only ui:// resources are read', () async {
      await ask('resources/read', {'uri': 'ui://shop/more'});
      expect(session.reads, ['ui://shop/more']);
      expect(
        await ask('resources/read', {'uri': 'file:///etc/passwd'}),
        fails(-32602, 'ui://'),
      );
      expect(session.reads, hasLength(1));
    });

    test('a message is sent as one text, from a block or a list', () async {
      final reply = await ask('ui/message', {
        'role': 'user',
        'content': {'type': 'text', 'text': 'hello'},
      });
      expect(reply['result'], isEmpty);
      await ask('ui/message', {
        'role': 'user',
        'content': [
          {'type': 'text', 'text': 'a'},
          {'type': 'text', 'text': 'b'},
        ],
      });
      expect(session.messages, ['hello', 'a\nb']);
    });

    test("a message that is empty, long, not text or not the user's is "
        'refused', () async {
      Json message(Object? content, {String role = 'user'}) => {
        'role': role,
        'content': content,
      };
      Json text(String text) => {'type': 'text', 'text': text};
      for (final bad in [
        message(text('  ')),
        message(text('x' * (kMcpAppMaxShown + 1))),
        message({'type': 'image', 'data': ''}),
        message([
          text('a'),
          {'type': 'image'},
        ]),
        message(<Object?>[]),
        message(text('a'), role: 'assistant'),
      ]) {
        expect(await ask('ui/message', bad), fails(-32000));
      }
      expect(session.messages, isEmpty);
    });

    test("a link is http(s) and the person's to open", () async {
      expect(
        (await ask('ui/open-link', {'url': 'https://example.com/a'}))['result'],
        isEmpty,
      );
      opensLinks = false;
      expect(
        await ask('ui/open-link', {'url': 'https://example.com/b'}),
        fails(-32000, 'denied'),
      );
      for (final bad in ['javascript:alert(1)', 'file:///c:/x', 'nope', 4]) {
        expect(await ask('ui/open-link', {'url': bad}), fails(-32000));
      }
      expect(links, ['https://example.com/a', 'https://example.com/b']);
    });

    test('sizes are held within bounds, and nonsense ignored', () {
      for (final height in [300, 1, 9e9, double.nan, 'x', null, -5]) {
        tell('ui/notifications/size-changed', {'height': height, 'width': 5});
      }
      expect(heights, [
        300,
        kMcpAppMinHeight,
        kMcpAppMaxHeight,
        kMcpAppMinHeight,
      ]);
    });

    test('the display stays inline, and context is refused', () async {
      final mode = await ask('ui/request-display-mode', {'mode': 'fullscreen'});
      expect(mode['result'], {'mode': 'inline'});
      expect(
        await ask('ui/update-model-context', {'content': <Object?>[]}),
        fails(-32000),
      );
      expect(await ask('sampling/createMessage'), fails(-32601));
    });

    test('too many open at once are refused', () async {
      final hold = Completer<Json>();
      session.answer = () => hold.future;
      for (var i = 0; i < kMcpAppMaxOpenRequests; i++) {
        bridge.hear({
          'jsonrpc': '2.0',
          'id': 'c$i',
          'method': 'tools/call',
          'params': {'name': 'add'},
        });
      }
      expect(
        await ask('tools/call', {'name': 'add'}),
        fails(-32000, 'Too many'),
      );
      hold.complete({'content': <Object?>[]});
      await settle();
      expect((await ask('tools/call', {'name': 'add'}))['result'], isNotNull);
    });

    test('teardown asks the page and waits for it, but not for long', () async {
      final done = bridge.teardown(
        'closing',
        patience: const Duration(seconds: 5),
      );
      final asked = said.last;
      expect(asked['method'], 'ui/resource-teardown');
      expect(asked['params'], {'reason': 'closing'});
      bridge.hear({
        'jsonrpc': '2.0',
        'id': asked['id'],
        'result': <String, Object?>{},
      });
      await done;

      bridge = make();
      await open();
      await bridge.teardown(
        'closing',
        patience: const Duration(milliseconds: 5),
      );
    });

    test('nothing is said once torn down', () async {
      final hold = Completer<Json>();
      session.answer = () => hold.future;
      bridge.hear({
        'jsonrpc': '2.0',
        'id': 'late',
        'method': 'tools/call',
        'params': {'name': 'add'},
      });
      await bridge.teardown('bye', patience: Duration.zero);
      final count = said.length;
      hold.complete({});
      await settle();
      tell('ui/notifications/size-changed', {'height': 200});
      expect(said, hasLength(count));
      expect(heights, isEmpty);
    });

    test('a change of theme is told', () {
      bridge.surfaceChanged(const McpAppSurface(theme: 'light', width: 500));
      expect(said.last['method'], 'ui/notifications/host-context-changed');
      expect((said.last['params'] as Json)['theme'], 'light');
    });
  });

  test('what is not JSON-RPC is dropped', () {
    for (final odd in [
      null,
      1,
      'x',
      <Object?>[],
      {'id': 1, 'method': 'ping'},
    ]) {
      bridge.hear(odd);
    }
    expect(said, isEmpty);
  });
}
