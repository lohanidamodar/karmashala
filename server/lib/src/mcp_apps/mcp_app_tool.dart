import 'dart:convert';

import 'package:karmashala_acp/karmashala_acp.dart' show AcpRpcError;

/// The MCP extension a client declares to be offered apps (SEP-1865).
const String kMcpAppsExtension = 'io.modelcontextprotocol/ui';

/// The JSON-RPC code of an act refused for an app.
const int kMcpAppRefused = -32000;

/// The longest arguments or message an app may ask with: what an approval
/// card shows whole (`pruneToolInput`).
const int kMcpAppMaxShown = 2000;

/// One tool as its MCP server lists it, read for what SEP-1865 says of it.
class McpAppTool {
  const McpAppTool({required this.server, required this.name, this.meta});

  final String server;
  final String name;

  /// The tool's `_meta`.
  final Object? meta;

  Map<Object?, Object?>? get _ui => switch (meta) {
    {'ui': final Map<Object?, Object?> ui} => ui,
    _ => null,
  };

  /// The page that shows this tool's result; null without one.
  String? get uri {
    final named =
        _ui?['resourceUri'] ??
        // The flat key the specification still has hosts read.
        (meta is Map ? (meta as Map)['ui/resourceUri'] : null);
    return named is String && named.startsWith('ui://') ? named : null;
  }

  /// Whether a page may call it: `visibility` names `app`, or is not given.
  bool get appMayCall => switch (_ui) {
    final ui? when ui.containsKey('visibility') => switch (ui['visibility']) {
      final List<Object?> who => who.contains('app'),
      _ => false,
    },
    _ => true,
  };
}

/// Throws unless [tool], called [name], is there for a page to call.
void requireAppMayCall(McpAppTool? tool, String name) {
  if (tool == null) {
    throw AcpRpcError(kMcpAppRefused, 'This MCP server has no tool "$name"');
  }
  if (!tool.appMayCall) {
    throw AcpRpcError(kMcpAppRefused, '"$name" is not for an app to call');
  }
}

/// A tool's full name as Claude Code writes it.
String mcpToolName(String server, String tool) {
  String plain(String name) => name.replaceAll(RegExp('[^a-zA-Z0-9_-]'), '_');
  return 'mcp__${plain(server)}__${plain(tool)}';
}

/// A page's [arguments] as its approval card shows them.
String mcpAppArguments(Map<String, Object?> arguments) => arguments.isEmpty
    ? ''
    : const JsonEncoder.withIndent('  ').convert(arguments);

/// The tool call an approval request for a page's act is about. An approval
/// card names one argument of a call, and an app picks its own, so all of
/// them are put to the person as one.
Map<String, Object?> mcpAppAsk({
  required String id,
  required String name,
  Map<String, Object?> arguments = const {},
  String? message,
}) => {
  'toolCallId': id,
  'title': name,
  'kind': 'other',
  'status': 'pending',
  'rawInput': message == null
      ? {'arguments': mcpAppArguments(arguments)}
      : {'message': message},
  '_meta': {
    'karmashala': {
      'toolName': name,
      'ask': {'app': true, 'reason': 'An app open in your browser asks.'},
    },
  },
};

/// Whether a request's [meta] says a page asks, as [mcpAppAsk] does.
bool isMcpAppAsk(Map<String, Object?>? meta) => switch (meta?['karmashala']) {
  {'ask': {'app': true}} => true,
  _ => false,
};
