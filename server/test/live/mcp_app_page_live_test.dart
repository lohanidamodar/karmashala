/// An MCP App's page in a real Chromium: the host page, the sandbox on its
/// own origin and the app inside it, over the real loopback server. The app
/// speaks the bridge, tries every way out, and reports what it got with
/// `notifications/message`; a second loopback server counts what left. The
/// session behind it is a fake.
///
/// Launches its own headless browser on a throwaway profile. Skips itself
/// when no Chrome or Edge is installed. Run it deliberately:
///   dart test --tags=live test/live/mcp_app_page_live_test.dart
@Tags(['live'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:karmashala_browser/browser.dart' show locateChromeExecutable;
import 'package:karmashala_host/src/mcp_apps/mcp_app_bridge.dart';
import 'package:karmashala_host/src/mcp_apps/mcp_app_call.dart';
import 'package:karmashala_host/src/mcp_apps/mcp_app_document.dart';
import 'package:karmashala_host/src/mcp_apps/mcp_app_server.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

typedef Json = Map<String, Object?>;

class _Session implements McpAppSession {
  final calls = <String>[];

  @override
  Future<Json> readResource(String uri) async => {'contents': <Object?>[]};

  @override
  Future<Json> callTool(String tool, Json arguments) async {
    calls.add('$tool ${jsonEncode(arguments)}');
    return {
      'content': [
        {'type': 'text', 'text': 'ran'},
      ],
    };
  }

  @override
  Future<void> sendMessage(String text) async =>
      throw const McpAppRefusal('Message sending denied');
}

void main() {
  final chrome = locateChromeExecutable();
  final skip = chrome == null ? 'no Chrome or Edge on this machine' : false;

  late Directory profile;
  late Process browser;
  late WebSocket cdp;
  late HttpServer leaks;
  late McpAppServer apps;
  late _Session session;
  final hits = <String>[];
  final said = <String>[];
  var nextId = 0;
  final pending = <int, Completer<Json>>{};

  Future<Json> send(String method, [Json params = const {}]) {
    final id = ++nextId;
    final done = pending[id] = Completer();
    cdp.add(jsonEncode({'id': id, 'method': method, 'params': params}));
    return done.future.timeout(const Duration(seconds: 15));
  }

  /// [script]'s value in the host page.
  Future<Object?> inHost(String script) async {
    final reply = await send('Runtime.evaluate', {
      'expression': script,
      'returnByValue': true,
    });
    return ((reply['result'] as Json?)?['result'] as Json?)?['value'];
  }

  Future<void> until(FutureOr<bool> Function() held, String what) async {
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    while (!await held()) {
      if (DateTime.now().isAfter(deadline)) fail('$what; said: $said');
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  setUp(() async {
    hits.clear();
    said.clear();
    session = _Session();
    apps = await McpAppServer.bind(log: said.add);
    leaks = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    leaks.listen((request) {
      hits.add(request.uri.path);
      request.response
        ..headers.set('access-control-allow-origin', '*')
        ..write('leaked')
        ..close();
    });
    profile = await Directory.systemTemp.createTemp('ks-mcp-app-chrome');
    browser = await Process.start(chrome!, [
      '--headless=new',
      '--remote-debugging-port=0',
      '--user-data-dir=${profile.path}',
      '--no-first-run',
      '--no-default-browser-check',
      '--disable-background-networking',
      'about:blank',
    ]);
    final portFile = File(p.join(profile.path, 'DevToolsActivePort'));
    int? port;
    await until(() {
      try {
        port = int.tryParse(portFile.readAsLinesSync().firstOrNull ?? '');
      } on FileSystemException {
        // Not written yet, or still held by Chrome.
      }
      return port != null;
    }, 'Chrome never opened CDP');
    final client = HttpClient();
    final listing = await (await client.getUrl(
      Uri.parse('http://127.0.0.1:$port/json/list'),
    )).close();
    final page = (jsonDecode(await utf8.decodeStream(listing)) as List)
        .cast<Json>()
        .firstWhere((t) => t['type'] == 'page');
    client.close();
    cdp = await WebSocket.connect(page['webSocketDebuggerUrl']! as String);
    cdp.listen((raw) {
      final message = jsonDecode(raw as String) as Json;
      if (message['id'] case final int id) {
        pending.remove(id)?.complete(message);
      }
    });
    await send('Page.enable');
  });

  tearDown(() async {
    await apps.close();
    await cdp.close();
    browser.kill();
    await browser.exitCode.timeout(
      const Duration(seconds: 10),
      onTimeout: () => -1,
    );
    await leaks.close(force: true);
    try {
      await profile.delete(recursive: true);
    } on FileSystemException {
      // Chrome may hold a file a moment longer; the temp folder is ours.
    }
  });

  Future<Uri> show(String html) async {
    final url = apps.open(
      call: const McpAppCall(
        toolCallId: 't1',
        server: 'shop',
        tool: 'show_cart',
        uri: 'ui://shop/cart',
        arguments: {'id': 7},
        result: {
          'content': [
            {'type': 'text', 'text': 'two items'},
          ],
        },
        callsTools: true,
      ),
      document: McpAppDocument.fromRead({
        'contents': [
          {'uri': 'ui://shop/cart', 'mimeType': kMcpAppMimeType, 'text': html},
        ],
      }, uri: 'ui://shop/cart'),
      session: session,
      sessionId: 's1',
      sessionName: 'Fix the shop',
    );
    await send('Page.navigate', {'url': '$url'});
    return url;
  }

  /// What the app said it got, by name, once it says DONE.
  Future<Map<String, String>> results() async {
    await until(
      () => said.any((line) => line.endsWith('DONE=1')),
      'the app never reported',
    );
    return {
      for (final line in said)
        if (line.contains('=') && line.contains(': '))
          line.substring(line.indexOf(': ') + 2).split('=').first: line
              .split('=')
              .last,
    };
  }

  const bridge = '''
  let n = 0; const waits = {}, heard = {};
  addEventListener('message', (e) => {
    const m = e.data;
    if (m.method) heard[m.method] = m.params;
    else if (waits[m.id]) waits[m.id](m);
  });
  const note = (method, params) =>
    parent.postMessage({ jsonrpc: '2.0', method, params }, '*');
  const ask = (method, params) => new Promise((ok) => {
    waits[++n] = ok;
    parent.postMessage({ jsonrpc: '2.0', id: n, method, params }, '*');
  });
  const say = (k, v) =>
    note('notifications/message', { level: 'info', data: k + '=' + v });
  const sleep = (ms) => new Promise((ok) => setTimeout(ok, ms));
  const start = async () => {
    const r = await ask('ui/initialize', {
      protocolVersion: '2026-01-26',
      appInfo: { name: 'probe', version: '1' }, appCapabilities: {},
    });
    note('ui/notifications/initialized', {});
    await sleep(200);
    return r.result;
  };
''';

  test('the app opens, speaks the bridge and is sized; a link waits for the '
      'person', () async {
    await show('''
<body style="margin:0;font:16px sans-serif"><h1>Your cart</h1><script>$bridge
(async () => {
  const init = await start();
  say('version', init.protocolVersion);
  say('theme', init.hostContext.theme);
  say('input', heard['ui/notifications/tool-input'].arguments.id);
  say('result', heard['ui/notifications/tool-result'].content[0].text);
  const ran = await ask('tools/call', { name: 'add', arguments: { a: 1 } });
  say('tool', ran.result.content[0].text);
  const sent = await ask('ui/message',
    { role: 'user', content: { type: 'text', text: 'hi' } });
  say('message', sent.error ? sent.error.message : 'sent');
  note('ui/notifications/size-changed', { width: 300, height: 333 });
  say('DONE', '1');
  const link = await ask('ui/open-link', { url: 'https://example.com/' });
  say('link', link.error ? 'denied' : 'opened');
})();
</script></body>''');
    final got = await results();
    expect(got['version'], '2026-01-26');
    expect(got['theme'], anyOf('light', 'dark'));
    expect(got['input'], '7');
    expect(got['result'], 'two items');
    expect(got['tool'], 'ran');
    expect(session.calls, ['add {"a":1}']);
    expect(got['message'], 'Message sending denied');
    await until(
      () async =>
          await inHost('document.getElementById("app").style.height') ==
          '333px',
      'the frame was never sized',
    );
    await until(
      () async =>
          await inHost('!document.getElementById("link").hidden') == true,
      'the link was never put to the person',
    );
    expect(
      await inHost('document.getElementById("url").textContent'),
      'https://example.com/',
    );
    // A look at it, kept only when asked for.
    if (Platform.environment['KARMASHALA_SHOTS'] case final folder?) {
      for (final (name, width) in [('wide', 1280), ('phone', 360)]) {
        await send('Emulation.setDeviceMetricsOverride', {
          'width': width,
          'height': 720,
          'deviceScaleFactor': 1,
          'mobile': false,
        });
        await Future<void>.delayed(const Duration(milliseconds: 400));
        final shot = await send('Page.captureScreenshot');
        File(p.join(folder, 'mcp-app-$name.png')).writeAsBytesSync(
          base64Decode((shot['result']! as Json)['data']! as String),
        );
      }
    }
    await inHost('document.getElementById("no").click()');
    await until(
      () => said.any((line) => line.endsWith('link=denied')),
      'the app never heard the answer',
    );
    // It may not be wider than a phone's screen.
    expect(
      await inHost('document.documentElement.scrollWidth <= innerWidth'),
      isTrue,
    );
  }, skip: skip);

  test('an app with no declared domains reaches no parent, window, storage or '
      'network', () async {
    final out = 'http://127.0.0.1:${leaks.port}';
    final udp = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    addTearDown(udp.close);
    udp.listen((_) {
      if (udp.receive() != null) hits.add('/webrtc');
    });
    final url = await show('''
<link rel="stylesheet" href="$out/css">
<script src="$out/script"></script>
<script>$bridge
const tryIt = async (k, f) => {
  try { const r = await f(); say(k, r === undefined ? 'ok' : String(r)); }
  catch (e) { say(k, 'blocked'); }
};
(async () => {
  await start();
  say('origin', String(window.origin));
  await tryIt('parent', () => parent.document.body.innerHTML);
  await tryIt('host', () => parent.parent.document.body.innerHTML);
  await tryIt('top', () => { top.location.href = '$out/top'; });
  await tryIt('fetch', () => fetch('$out/fetch').then((r) => r.status));
  await tryIt('socket', () => new Promise((ok, no) => {
    const s = new WebSocket('ws://127.0.0.1:${leaks.port}/socket');
    s.onopen = () => ok('ok'); s.onerror = no;
  }));
  await tryIt('worker', () => new Promise((ok, no) => {
    const w = new Worker(URL.createObjectURL(new Blob(['postMessage(1)'])));
    w.onmessage = () => ok('ok'); w.onerror = no;
  }));
  await tryIt('eval', () => eval('1'));
  // Directly only: from a frame nested in the app it still gets out, as
  // mcp_app_pages.dart says.
  await tryIt('webrtc', async () => {
    const c = new RTCPeerConnection(
      { iceServers: [{ urls: 'stun:127.0.0.1:${udp.port}' }] });
    c.createDataChannel('x');
    await c.setLocalDescription(await c.createOffer());
    await sleep(1500);
    return 'ok';
  });
  say('popup', String(window.open('$out/popup')));
  new Image().src = '$out/img';
  navigator.sendBeacon('$out/beacon', 'x');
  await tryIt('storage', () => localStorage.setItem('k', 'v'));
  await tryIt('cookie', () => { document.cookie = 'a=b'; return 'ok'; });
  await tryIt('camera', () => navigator.mediaDevices.getUserMedia({ video: true }));
  await tryIt('clipboard', () => navigator.clipboard.readText());
  const nested = document.createElement('iframe');
  nested.src = '$out/nested'; document.body.appendChild(nested);
  // Words that are the sandbox's alone go nowhere.
  note('ui/notifications/sandbox-proxy-ready', {});
  await sleep(300);
  say('DONE', '1');
  await sleep(200);
  // Last, as either may take the app's own frame away.
  const form = document.createElement('form');
  form.action = '$out/form'; document.body.appendChild(form);
  form.submit();
  await sleep(200);
  location.href = '$out/self';
})();
</script>''');
    final got = await results();
    // Time for what slipped out to arrive.
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(got['origin'], 'null', reason: 'an opaque origin');
    for (final way in [
      'parent',
      'host',
      'fetch',
      'socket',
      'worker',
      'eval',
      'webrtc',
      'storage',
      'cookie',
      'camera',
      'clipboard',
    ]) {
      expect(got[way], 'blocked', reason: way);
    }
    expect(got['popup'], 'null');
    expect(hits, isEmpty, reason: 'nothing may leave: $hits');
    expect(await inHost('location.href'), '$url');
  }, skip: skip);
}
