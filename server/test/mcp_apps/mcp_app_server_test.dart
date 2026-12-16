import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:karmashala_host/src/mcp_apps/mcp_app_bridge.dart';
import 'package:karmashala_host/src/mcp_apps/mcp_app_call.dart';
import 'package:karmashala_host/src/mcp_apps/mcp_app_document.dart';
import 'package:karmashala_host/src/mcp_apps/mcp_app_server.dart';
import 'package:test/test.dart';

typedef Json = Map<String, Object?>;

class _Session implements McpAppSession {
  final messages = <String>[];

  @override
  Future<Json> readResource(String uri) async => const {};

  @override
  Future<Json> callTool(String tool, Json arguments) async => {'ran': tool};

  @override
  Future<void> sendMessage(String text) async => messages.add(text);
}

/// The two loopback origins an app is served from, over real sockets.
void main() {
  late McpAppServer server;
  late HttpClient client;
  late _Session session;

  setUp(() async {
    server = await McpAppServer.bind();
    client = HttpClient();
    session = _Session();
  });

  tearDown(() async {
    client.close(force: true);
    await server.close();
  });

  Uri open({String sessionId = 's1', String tool = 'show_cart', Object? csp}) =>
      server.open(
        call: McpAppCall(
          toolCallId: 't1',
          server: 'shop',
          tool: tool,
          uri: 'ui://shop/cart',
          callsTools: true,
        ),
        document: McpAppDocument.fromRead({
          'contents': [
            {
              'uri': 'ui://shop/cart',
              'mimeType': kMcpAppMimeType,
              'text': '<p>the cart</p>',
              '_meta': {
                'ui': {'csp': ?csp},
              },
            },
          ],
        }, uri: 'ui://shop/cart'),
        session: session,
        sessionId: sessionId,
        sessionName: 'Fix the shop',
      );

  Future<(HttpClientResponse, String)> get(
    Uri url, {
    Map<String, String> headers = const {},
    String method = 'GET',
  }) async {
    final request = await client.openUrl(method, url);
    headers.forEach(request.headers.set);
    final response = await request.close();
    return (response, await utf8.decodeStream(response));
  }

  Uri sandboxOf(String page) =>
      Uri.parse(RegExp('SANDBOX = "([^"]+)"').firstMatch(page)!.group(1)!);

  Future<WebSocket> dial(Uri app, {String? origin}) => WebSocket.connect(
    '${app.replace(scheme: 'ws')}/bridge',
    headers: {'origin': origin ?? app.origin},
  );

  test('the host page frames the sandbox, on another origin, under a policy '
      'that admits nothing else', () async {
    final url = open();
    expect(url.host, '127.0.0.1');
    final (response, page) = await get(url);
    expect(response.statusCode, 200);
    final sandbox = sandboxOf(page);
    expect(sandbox.origin, isNot(url.origin));
    final policy = response.headers.value('content-security-policy')!;
    expect(policy, contains("default-src 'none'"));
    expect(policy, contains('frame-src ${sandbox.origin}'));
    expect(policy, contains("frame-ancestors 'none'"));
    expect(policy, isNot(contains('unsafe-inline')));
    expect(response.headers.value('cache-control'), 'no-store');
    expect(response.headers.value('referrer-policy'), 'no-referrer');
    // The app's own words arrive over the socket, never in this page.
    expect(page, isNot(contains('the cart')));
  });

  test("the sandbox carries the app's policy and may be framed by the host "
      'page alone', () async {
    final url = open(
      csp: {
        'connectDomains': ['https://api.example.com'],
      },
    );
    final (_, page) = await get(url);
    expect(page, contains('may reach https://api.example.com'));
    final (response, _) = await get(sandboxOf(page));
    final policy = response.headers.value('content-security-policy')!;
    expect(policy, contains('connect-src https://api.example.com'));
    expect(policy, contains('frame-ancestors ${url.origin}'));
    expect(response.headers.value('x-frame-options'), isNull);
  });

  test("a server's names are text in the page, never markup", () async {
    final (_, page) = await get(
      open(tool: '</title><script>alert(1)</script>'),
    );
    expect(page, isNot(contains('<script>alert')));
  });

  test('a wrong address, host name or method finds nothing', () async {
    final url = open();
    expect((await get(url.replace(path: '/app/nope'))).$1.statusCode, 404);
    expect((await get(url.replace(path: '/'))).$1.statusCode, 404);
    expect((await get(url, method: 'POST')).$1.statusCode, 404);
    final (rebound, _) = await get(url, headers: {'host': 'evil.example:80'});
    expect(rebound.statusCode, 404);
    final (named, _) = await get(
      url,
      headers: {'host': 'localhost:${url.port}'},
    );
    expect(named.statusCode, 404);
  });

  test('the bridge takes only the host page as its caller', () async {
    final url = open();
    final (_, page) = await get(url);
    for (final origin in [
      'https://evil.example',
      'null',
      sandboxOf(page).origin,
    ]) {
      await expectLater(
        dial(url, origin: origin),
        throwsA(isA<WebSocketException>()),
      );
    }
  });

  test('over the bridge: the page, then what the app says is answered, sizes '
      'and links go to the host page', () async {
    final socket = await dial(open());
    final heard = StreamIterator(socket);
    Future<Json> next() async {
      expect(await heard.moveNext(), isTrue);
      return jsonDecode(heard.current as String) as Json;
    }

    void say(Json message) => socket.add(jsonEncode(message));
    void app(Json message) => say({
      't': 'app',
      'message': {'jsonrpc': '2.0', ...message},
    });

    socket.add('not json');
    say({
      't': 'hello',
      'surface': {'theme': 'dark', 'width': 600},
    });
    expect(await next(), {'t': 'page', 'html': '<p>the cart</p>'});

    app({'id': 1, 'method': 'ui/initialize'});
    final init = (await next())['message'] as Json;
    expect(((init['result'] as Json)['hostContext'] as Json)['theme'], 'dark');
    app({'method': 'ui/notifications/initialized'});
    expect(
      ((await next())['message'] as Json)['method'],
      'ui/notifications/tool-input',
    );
    expect(
      ((await next())['message'] as Json)['method'],
      'ui/notifications/tool-result',
    );

    app({
      'method': 'ui/notifications/size-changed',
      'params': {'height': 320},
    });
    expect(await next(), {'t': 'size', 'height': 320});

    app({
      'id': 2,
      'method': 'ui/open-link',
      'params': {'url': 'https://example.com/'},
    });
    final link = await next();
    expect(link['url'], 'https://example.com/');
    say({'t': 'link', 'id': link['id'], 'opened': false});
    expect(((await next())['message'] as Json)['error'], isNotNull);
    await socket.close();
  });

  test('the end of its session closes the page and its address', () async {
    final mine = open();
    final other = open(sessionId: 's2');
    final socket = await dial(mine);
    final frames = socket.map((f) => jsonDecode(f as String) as Json).toList();
    server.end('s1', 'The session ended.');
    expect((await frames.timeout(const Duration(seconds: 5))).last, {
      't': 'end',
      'reason': 'The session ended.',
    });
    expect((await get(mine)).$1.statusCode, 404);
    expect((await get(other)).$1.statusCode, 200);
  });

  test('a second tab takes over from the first', () async {
    final url = open();
    final first = await dial(url);
    final frames = first.map((f) => jsonDecode(f as String) as Json).toList();
    final second = await dial(url);
    expect((await frames.timeout(const Duration(seconds: 5))).last['t'], 'end');
    expect(second.readyState, WebSocket.open);
    await second.close();
  });

  test('only so many addresses are kept', () async {
    final first = open();
    for (var i = 0; i < McpAppServer.keep; i++) {
      open(sessionId: 'x$i');
    }
    expect((await get(first)).$1.statusCode, 404);
  });
}
