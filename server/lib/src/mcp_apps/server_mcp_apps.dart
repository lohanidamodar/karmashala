import 'dart:async';

import 'package:karmashala_acp/karmashala_acp.dart'
    show AcpPeerClosed, AcpRpcError;
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart'
    show DataRefused, DataRefusalCode;

import '../acp/acp_session_runtime.dart';
import 'mcp_app_bridge.dart';
import 'mcp_app_call.dart';
import 'mcp_app_document.dart';
import 'mcp_app_server.dart';

/// Opens MCP Apps for a client on this machine.
abstract interface class McpAppsWork {
  /// The address of the app finished call [callId] offers; throws
  /// [DataRefused].
  Future<Uri> open(String sessionId, String callId);
}

/// **MCP Apps, shown in the person's browser** (SEP-1865): the page is read
/// from its MCP server through the session's agent and served on loopback,
/// and what it asks for goes through the session — a tool call to the agent,
/// a message to the conversation, each with the person's approval.
class ServerMcpApps implements McpAppsWork {
  ServerMcpApps({
    required AcpSessionRuntime? Function(String sessionId) runtimeOf,
    required Future<void> Function(String sessionId, String text) send,
    required String? Function(String sessionId) nameOf,
    void Function(String message)? log,
    this.readPatience = const Duration(seconds: 30),
  }) : _runtimeOf = runtimeOf,
       _send = send,
       _nameOf = nameOf,
       _log = log;

  final AcpSessionRuntime? Function(String sessionId) _runtimeOf;
  final Future<void> Function(String sessionId, String text) _send;
  final String? Function(String sessionId) _nameOf;
  final void Function(String message)? _log;

  /// How long an MCP server may take to hand its page over.
  final Duration readPatience;

  /// Bound when the first app opens; most servers never open one.
  Future<McpAppServer>? _server;
  final _followed = Expando<bool>();
  var _closed = false;

  @override
  Future<Uri> open(String sessionId, String callId) async {
    final runtime = _runtimeOf(sessionId);
    final call = runtime?.appCall(callId);
    if (runtime == null || call == null) {
      throw const DataRefused.unavailable(
        'This app is no longer held. Ask the agent to run the tool again.',
      );
    }
    final McpAppDocument document;
    try {
      document = McpAppDocument.fromRead(
        await runtime.readAppResource(call, call.uri).timeout(readPatience),
        uri: call.uri,
      );
    } on McpAppRefusal catch (refusal) {
      throw DataRefused(DataRefusalCode.failed, refusal.message);
    } on AcpRpcError catch (error) {
      throw _unread(call, error.message);
    } on AcpPeerClosed {
      throw _unread(call, 'the agent has ended');
    } on TimeoutException {
      throw _unread(call, 'it did not answer in time');
    }
    if (document.csp.refused case final refused when refused.isNotEmpty) {
      _log?.call(
        'app ${call.server}/${call.tool} may not reach ${refused.join(', ')}: '
        'not plain https or wss domains',
      );
    }
    if (_closed) {
      throw const DataRefused.unavailable('the server is stopping');
    }
    final server = await (_server ??= McpAppServer.bind(log: _log));
    if (_followed[runtime] != true) {
      _followed[runtime] = true;
      unawaited(
        runtime.ended.then((_) => server.end(sessionId, 'The session ended.')),
      );
    }
    return server.open(
      call: call,
      document: document,
      session: _AppSession(this, runtime, call),
      sessionId: sessionId,
      sessionName: _nameOf(sessionId) ?? 'your session',
    );
  }

  static DataRefused _unread(McpAppCall call, String why) => DataRefused(
    DataRefusalCode.failed,
    'The MCP server "${call.server}" did not hand over this app: $why',
  );

  Future<void> close() async {
    _closed = true;
    await (await _server)?.close();
  }
}

final class _AppSession implements McpAppSession {
  const _AppSession(this._apps, this._runtime, this._call);

  final ServerMcpApps _apps;
  final AcpSessionRuntime _runtime;
  final McpAppCall _call;

  @override
  Future<Map<String, Object?>> readResource(String uri) =>
      _runtime.readAppResource(_call, uri).timeout(_apps.readPatience);

  @override
  Future<Map<String, Object?>> callTool(
    String tool,
    Map<String, Object?> arguments,
  ) => _runtime.callAppTool(_call, tool, arguments);

  @override
  Future<void> sendMessage(String text) async {
    if (!await _runtime.askAppMessage(_call, text)) {
      throw const McpAppRefusal('Message sending denied');
    }
    await _apps._send(_runtime.sessionId, text);
  }
}
