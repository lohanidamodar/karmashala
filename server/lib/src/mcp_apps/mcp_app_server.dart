import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'mcp_app_bridge.dart';
import 'mcp_app_call.dart';
import 'mcp_app_document.dart';
import 'mcp_app_pages.dart';

/// Serves opened apps to this machine's browser, from two loopback origins:
/// the host page on one, the sandbox on the other, so the app's frame never
/// shares an origin with the page that speaks for Karmashala. Each opened app
/// has an address nobody can guess, good until [end] or the server closes.
class McpAppServer {
  McpAppServer._(this._host, this._sandbox, this._log) {
    // The default `X-Frame-Options` would refuse the host page its frame.
    _host.defaultResponseHeaders.clear();
    _sandbox.defaultResponseHeaders.clear();
    _host.listen((r) => unawaited(_guarded(r, _host, _serveHost)));
    _sandbox.listen((r) => unawaited(_guarded(r, _sandbox, _serveSandbox)));
  }

  static Future<McpAppServer> bind({void Function(String message)? log}) async {
    final host = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final HttpServer sandbox;
    try {
      sandbox = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    } on SocketException {
      await host.close(force: true);
      rethrow;
    }
    return McpAppServer._(host, sandbox, log);
  }

  final HttpServer _host;
  final HttpServer _sandbox;
  final void Function(String message)? _log;
  final _apps = <String, _OpenApp>{};

  /// How many opened apps keep an address; the oldest goes first.
  static const int keep = 24;

  static const _patience = Duration(seconds: 2);

  String get _hostOrigin => _originOf(_host);
  String get _sandboxOrigin => _originOf(_sandbox);

  static String _originOf(HttpServer server) =>
      'http://127.0.0.1:${server.port}';

  /// Gives [document] an address and answers it. [sessionName] is what the
  /// page calls the conversation.
  Uri open({
    required McpAppCall call,
    required McpAppDocument document,
    required McpAppSession session,
    required String sessionId,
    required String sessionName,
  }) {
    while (_apps.length >= keep) {
      _end(_apps.keys.first, 'This app was open longest, so it was closed.');
    }
    final token = _secret();
    _apps[token] = _OpenApp(
      call: call,
      document: document,
      session: session,
      sessionId: sessionId,
      sessionName: sessionName,
      sandboxToken: _secret(),
    );
    return Uri.parse('$_hostOrigin/app/$token');
  }

  /// Closes every app of [sessionId], telling its page why.
  void end(String sessionId, String reason) {
    final tokens = [
      for (final MapEntry(:key, :value) in _apps.entries)
        if (value.sessionId == sessionId) key,
    ];
    for (final token in tokens) {
      _end(token, reason);
    }
  }

  void _end(String token, String reason) =>
      unawaited(_apps.remove(token)?.close(reason));

  Future<void> close() async {
    final open = [..._apps.values];
    _apps.clear();
    await Future.wait([
      for (final app in open) app.close('Karmashala is closing.'),
    ]).timeout(_patience, onTimeout: () => const []);
    await _host.close(force: true);
    await _sandbox.close(force: true);
  }

  static final _random = Random.secure();

  static String _secret() =>
      base64Url.encode([for (var i = 0; i < 24; i++) _random.nextInt(256)]);

  /// Only this machine's browser, by this address: another name for loopback
  /// is a page somewhere else reaching in.
  Future<void> _guarded(
    HttpRequest request,
    HttpServer server,
    Future<void> Function(HttpRequest request) serve,
  ) async {
    final response = request.response;
    response.headers
      ..set('Cache-Control', 'no-store')
      ..set('Referrer-Policy', 'no-referrer')
      ..set('X-Content-Type-Options', 'nosniff')
      ..set(
        'Permissions-Policy',
        'camera=(), microphone=(), geolocation=(), clipboard-read=(), '
            'clipboard-write=(), display-capture=(), usb=(), serial=(), hid=()',
      );
    try {
      if (request.method != 'GET' ||
          request.headers.value(HttpHeaders.hostHeader) !=
              '127.0.0.1:${server.port}') {
        return await _nothing(response);
      }
      await serve(request);
    } on Object catch (error) {
      _log?.call('an app page was not served: $error');
      try {
        await response.close();
      } on Object {
        // The browser hung up first.
      }
    }
  }

  static Future<void> _nothing(HttpResponse response) {
    response.statusCode = HttpStatus.notFound;
    return response.close();
  }

  Future<void> _serveHost(HttpRequest request) async {
    final path = request.uri.pathSegments;
    final app = path.length >= 2 && path.first == 'app' ? _apps[path[1]] : null;
    if (app == null || path.length > 3) return _nothing(request.response);
    if (path.length == 3) {
      if (path[2] != 'bridge' ||
          !WebSocketTransformer.isUpgradeRequest(request) ||
          request.headers.value('origin') != _hostOrigin) {
        return _nothing(request.response);
      }
      app.attach(await WebSocketTransformer.upgrade(request), _log);
      return;
    }
    final nonce = _secret();
    request.response.headers
      ..contentType = ContentType.html
      ..set(
        'Content-Security-Policy',
        mcpAppHostPolicy(
          nonce: nonce,
          socket: 'ws://127.0.0.1:${_host.port}',
          sandbox: _sandboxOrigin,
        ),
      )
      ..set('Cross-Origin-Opener-Policy', 'same-origin');
    request.response.write(
      mcpAppHostPage(
        nonce: nonce,
        title: app.call.tool,
        server: app.call.server,
        session: app.sessionName,
        domains: app.document.csp.domains,
        border: app.document.prefersBorder ?? true,
        sandbox: Uri.parse('$_sandboxOrigin/${app.sandboxToken}'),
      ),
    );
    await request.response.close();
  }

  Future<void> _serveSandbox(HttpRequest request) async {
    final path = request.uri.pathSegments;
    final app = path.length == 1
        ? _apps.values.where((a) => a.sandboxToken == path.single).firstOrNull
        : null;
    if (app == null) return _nothing(request.response);
    request.response.headers
      ..contentType = ContentType.html
      ..set(
        'Content-Security-Policy',
        app.document.csp.header(ancestor: _hostOrigin),
      );
    request.response.write(mcpAppSandboxPage(host: _hostOrigin));
    await request.response.close();
  }
}

/// One opened app and the browser tab on it, one at a time: a reload, or a
/// second tab, takes over.
class _OpenApp {
  _OpenApp({
    required this.call,
    required this.document,
    required this.session,
    required this.sessionId,
    required this.sessionName,
    required this.sandboxToken,
  });

  final McpAppCall call;
  final McpAppDocument document;
  final McpAppSession session;
  final String sessionId;
  final String sessionName;
  final String sandboxToken;
  _Tab? _tab;
  String? _closed;

  void attach(WebSocket socket, void Function(String message)? log) {
    unawaited(_tab?.close('This app was opened in another tab.'));
    final tab = _tab = _Tab(this, socket, log);
    // Closed while the browser was still connecting.
    if (_closed case final reason?) unawaited(tab.close(reason));
  }

  Future<void> close(String reason) async {
    _closed = reason;
    await _tab?.close(reason);
  }
}

class _Tab {
  _Tab(this._app, this._socket, this._log) {
    _socket.pingInterval = const Duration(seconds: 20);
    _socket.listen(
      _heard,
      onError: (Object _) {},
      onDone: () => unawaited(_left()),
    );
  }

  final _OpenApp _app;
  final WebSocket _socket;
  final void Function(String message)? _log;
  McpAppBridge? _bridge;
  final _links = <int, Completer<bool>>{};
  var _nextLink = 0;

  /// The most one message may be, in characters.
  static const _longest = 4 * 1024 * 1024;

  void _say(Map<String, Object?> message) {
    if (_socket.readyState == WebSocket.open) _socket.add(jsonEncode(message));
  }

  void _heard(Object? frame) {
    if (frame is! String || frame.length > _longest) return;
    final Object? said;
    try {
      said = jsonDecode(frame);
    } on FormatException {
      return;
    }
    if (said is! Map) return;
    switch (said['t']) {
      case 'hello' when _bridge == null:
        _bridge = McpAppBridge(
          call: _app.call,
          csp: _app.document.csp,
          session: _app.session,
          surface: _surface(said),
          say: (message) => _say({'t': 'app', 'message': message}),
          resize: (height) => _say({'t': 'size', 'height': height}),
          openLink: _askLink,
          log: _log,
        );
        _say({'t': 'page', 'html': _app.document.html});
      case 'surface':
        _bridge?.surfaceChanged(_surface(said));
      case 'app':
        _bridge?.hear(said['message']);
      case 'link':
        _links.remove(said['id'])?.complete(said['opened'] == true);
    }
  }

  static McpAppSurface _surface(Map<Object?, Object?> said) =>
      switch (said['surface']) {
        final Map<String, Object?> json => McpAppSurface.fromJson(json),
        _ => const McpAppSurface(),
      };

  Future<bool> _askLink(Uri url) {
    final id = ++_nextLink;
    final asked = _links[id] = Completer<bool>();
    _say({'t': 'link', 'id': id, 'url': '$url'});
    return asked.future;
  }

  Future<void> close(String reason) async {
    await _bridge?.teardown(reason);
    _say({'t': 'end', 'reason': reason});
    await _socket.close();
  }

  Future<void> _left() async {
    for (final link in _links.values) {
      link.complete(false);
    }
    _links.clear();
    await _bridge?.teardown('closed', patience: Duration.zero);
  }
}
