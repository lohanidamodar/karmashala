import 'dart:async';

import 'package:karmashala_acp/karmashala_acp.dart'
    show AcpRpcError, JsonRpcErrorCodes;
import 'package:karmashala_host_protocol/protocol.dart' show kHostVersion;

import 'mcp_app_call.dart';
import 'mcp_app_csp.dart';
import 'mcp_app_document.dart';
import 'mcp_app_tool.dart';

/// The MCP Apps version spoken (SEP-1865, stable).
const String kMcpAppsProtocolVersion = '2026-01-26';

const double kMcpAppMinHeight = 80;
const double kMcpAppMaxHeight = 4000;

/// How many of a page's requests may wait at once.
const int kMcpAppMaxOpenRequests = 8;

/// What a page may have done in the session its tool call came from. Each
/// acts through the session's approvals, and throws [McpAppRefusal] in words.
abstract interface class McpAppSession {
  Future<Map<String, Object?>> readResource(String uri);

  Future<Map<String, Object?>> callTool(
    String tool,
    Map<String, Object?> arguments,
  );

  Future<void> sendMessage(String text);
}

/// Where the page is drawn, as the browser said.
class McpAppSurface {
  const McpAppSurface({
    this.theme,
    this.width,
    this.locale,
    this.timeZone,
    this.touch,
  });

  static McpAppSurface fromJson(Map<String, Object?> json) {
    final width = json['width'];
    String? text(String key) => switch (json[key]) {
      final String value when value.length <= 64 => value,
      _ => null,
    };
    final theme = text('theme');
    return McpAppSurface(
      theme: theme == 'dark' || theme == 'light' ? theme : null,
      width: width is num && width.isFinite && width > 0 ? width : null,
      locale: text('locale'),
      timeZone: text('timeZone'),
      touch: json['touch'] is bool ? json['touch'] as bool : null,
    );
  }

  final String? theme;
  final num? width;
  final String? locale;
  final String? timeZone;
  final bool? touch;

  Map<String, Object?> toContext() => {
    'theme': ?theme,
    'containerDimensions': {'width': ?width, 'maxHeight': kMcpAppMaxHeight},
    'locale': ?locale,
    'timeZone': ?timeZone,
    if (touch case final touch?)
      'deviceCapabilities': {'touch': touch, 'hover': !touch},
  };
}

/// **The host's end of one page's bridge** (MCP Apps, SEP-1865): JSON-RPC
/// from an untrusted page. It answers what the specification asks, refuses
/// what Karmashala does not do, and sends nothing until the page has said it
/// is initialized.
class McpAppBridge {
  McpAppBridge({
    required this.call,
    required this.csp,
    required this.session,
    required McpAppSurface surface,
    required void Function(Map<String, Object?> message) say,
    required void Function(double height) resize,
    required Future<bool> Function(Uri url) openLink,
    void Function(String message)? log,
  }) : _surface = surface,
       _say = say,
       _resize = resize,
       _openLink = openLink,
       _log = log;

  final McpAppCall call;
  final McpAppCsp csp;
  final McpAppSession session;
  McpAppSurface _surface;
  final void Function(Map<String, Object?> message) _say;
  final void Function(double height) _resize;
  final Future<bool> Function(Uri url) _openLink;
  final void Function(String message)? _log;

  var _asked = false;
  var _open = false;
  var _gone = false;
  var _waiting = 0;
  Completer<void>? _tornDown;

  static const _teardownId = 'karmashala-teardown';

  /// One message from the page, as it was posted.
  void hear(Object? message) {
    if (_gone || message is! Map || message['jsonrpc'] != '2.0') return;
    final id = message['id'];
    final method = message['method'];
    if (method is! String) {
      if (id == _teardownId) _finishTeardown();
      return;
    }
    final params = message['params'];
    if (id == null) {
      _heard(method, params);
    } else if (id is String || id is num) {
      unawaited(_answer(id as Object, method, params));
    }
  }

  /// The browser's theme or size moved.
  void surfaceChanged(McpAppSurface surface) {
    _surface = surface;
    if (_open) {
      _notify('ui/notifications/host-context-changed', surface.toContext());
    }
  }

  /// Tells the page it is going and waits for its answer up to [patience];
  /// nothing is said or heard after.
  Future<void> teardown(
    String reason, {
    Duration patience = const Duration(seconds: 1),
  }) async {
    if (_gone) return;
    if (_open && patience > Duration.zero) {
      final done = _tornDown = Completer<void>();
      _post({
        'id': _teardownId,
        'method': 'ui/resource-teardown',
        'params': {'reason': reason},
      });
      await done.future.timeout(patience, onTimeout: () {});
    }
    _gone = true;
  }

  void _finishTeardown() {
    final done = _tornDown;
    if (done != null && !done.isCompleted) done.complete();
  }

  void _heard(String method, Object? params) {
    switch (method) {
      case 'ui/notifications/initialized':
        if (!_asked || _open) return;
        _open = true;
        _notify('ui/notifications/tool-input', {'arguments': call.arguments});
        _notify('ui/notifications/tool-result', call.result);
      case 'ui/notifications/size-changed':
        final height = params is Map ? params['height'] : null;
        if (!_open || height is! num || height.isNaN) return;
        _resize(height.toDouble().clamp(kMcpAppMinHeight, kMcpAppMaxHeight));
      case 'notifications/message':
        final text = '${params is Map ? params['data'] : params}';
        _log?.call(
          'app ${call.server}/${call.tool}: '
          '${text.length > 500 ? '${text.substring(0, 500)}…' : text}',
        );
    }
  }

  Future<void> _answer(Object id, String method, Object? params) async {
    void fail(int code, String message) => _post({
      'id': id,
      'error': {'code': code, 'message': message},
    });
    if (_waiting >= kMcpAppMaxOpenRequests) {
      fail(kMcpAppRefused, 'Too many requests are waiting');
      return;
    }
    _waiting++;
    try {
      final result = await _result(
        method,
        params is Map ? params.cast<String, Object?>() : null,
      );
      _post({'id': id, 'result': result});
    } on McpAppRefusal catch (refusal) {
      fail(kMcpAppRefused, refusal.message);
    } on AcpRpcError catch (error) {
      fail(error.code, error.message);
    } on Object catch (error) {
      _log?.call('app ${call.server}/${call.tool}: $method failed: $error');
      fail(JsonRpcErrorCodes.internalError, 'Karmashala could not do that');
    } finally {
      _waiting--;
    }
  }

  Future<Map<String, Object?>> _result(
    String method,
    Map<String, Object?>? params,
  ) async {
    if (method == 'ping') return const {};
    if (method == 'ui/initialize') {
      _asked = true;
      return _initialized();
    }
    if (!_open) {
      throw const AcpRpcError(
        JsonRpcErrorCodes.invalidRequest,
        'The app has not initialized',
      );
    }
    switch (method) {
      case 'tools/call':
        return _callTool(params);
      case 'resources/read':
        final uri = params?['uri'];
        if (uri is! String || !uri.startsWith('ui://')) {
          throw const AcpRpcError(
            JsonRpcErrorCodes.invalidParams,
            'Only ui:// resources are read for an app',
          );
        }
        return session.readResource(uri);
      case 'ui/message':
        await session.sendMessage(_messageIn(params));
        return const {};
      case 'ui/open-link':
        await _follow(params?['url']);
        return const {};
      case 'ui/request-display-mode':
        return const {'mode': 'inline'};
      case 'ui/update-model-context':
        throw const McpAppRefusal(
          'Context update denied: Karmashala adds nothing to the '
          'conversation that the person did not send',
        );
    }
    throw AcpRpcError(
      JsonRpcErrorCodes.methodNotFound,
      'Method not found: $method',
    );
  }

  Map<String, Object?> _initialized() => {
    'protocolVersion': kMcpAppsProtocolVersion,
    'hostInfo': {'name': 'Karmashala', 'version': kHostVersion},
    'hostCapabilities': {
      'openLinks': <String, Object?>{},
      if (call.callsTools) 'serverTools': <String, Object?>{},
      'serverResources': <String, Object?>{},
      'logging': <String, Object?>{},
      'sandbox': {'csp': csp.toJson()},
    },
    'hostContext': {
      ..._surface.toContext(),
      'toolInfo': {
        'id': call.toolCallId,
        'tool': {
          'name': call.tool,
          'inputSchema': {'type': 'object'},
        },
      },
      'displayMode': 'inline',
      'availableDisplayModes': ['inline'],
      'platform': 'desktop',
      'userAgent': 'Karmashala/$kHostVersion',
    },
  };

  Future<Map<String, Object?>> _callTool(Map<String, Object?>? params) {
    final name = params?['name'];
    final arguments = params?['arguments'];
    if (name is! String ||
        name.isEmpty ||
        (arguments != null && arguments is! Map)) {
      throw const AcpRpcError(
        JsonRpcErrorCodes.invalidParams,
        'A tool call needs a name, and its arguments as an object',
      );
    }
    if (!call.callsTools) {
      throw const McpAppRefusal(
        "This agent cannot put an app's tool calls to the person, so none "
        'is run',
      );
    }
    return session.callTool(
      name,
      arguments is Map ? arguments.cast<String, Object?>() : const {},
    );
  }

  /// The specification shows one text block; its SDK sends a list.
  static String _messageIn(Map<String, Object?>? params) {
    final content = params?['content'];
    final blocks = content is List ? content : [content];
    final texts = [
      for (final block in blocks)
        if (block is Map && block['type'] == 'text' && block['text'] is String)
          block['text'] as String,
    ];
    final text = texts.join('\n');
    if (params?['role'] != 'user' ||
        texts.length != blocks.length ||
        text.trim().isEmpty) {
      throw const McpAppRefusal('Invalid message format');
    }
    if (text.length > kMcpAppMaxShown) {
      throw const McpAppRefusal(
        'Message sending denied: it is too long for the person to check',
      );
    }
    return text;
  }

  Future<void> _follow(Object? url) async {
    final uri = url is String ? Uri.tryParse(url) : null;
    if (uri == null ||
        (uri.scheme != 'https' && uri.scheme != 'http') ||
        uri.host.isEmpty) {
      throw const McpAppRefusal('Invalid URL');
    }
    if (!await _openLink(uri)) {
      throw const McpAppRefusal('Link opening denied by user');
    }
  }

  void _notify(String method, Map<String, Object?> params) =>
      _post({'method': method, 'params': params});

  void _post(Map<String, Object?> message) {
    if (!_gone) _say({'jsonrpc': '2.0', ...message});
  }
}
