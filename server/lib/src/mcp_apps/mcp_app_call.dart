/// A finished tool call that offers an app, as its agent's bridge told it.
class McpAppCall {
  const McpAppCall({
    required this.toolCallId,
    required this.server,
    required this.tool,
    required this.uri,
    this.arguments = const {},
    this.result = const {},
    this.callsTools = false,
  });

  /// Reads an `AcpExtensions.mcpApp` update; null when it names no `ui://`
  /// page.
  static McpAppCall? fromUpdate(Map<String, Object?> json) {
    final (id, server, tool, uri) = (
      json['toolCallId'],
      json['server'],
      json['tool'],
      json['uri'],
    );
    if (id is! String || server is! String || tool is! String) return null;
    if (uri is! String || !uri.startsWith('ui://')) return null;
    Map<String, Object?> object(Object? value) =>
        value is Map ? value.cast<String, Object?>() : const {};
    return McpAppCall(
      toolCallId: id,
      server: server,
      tool: tool,
      uri: uri,
      arguments: object(json['arguments']),
      result: object(json['result']),
      callsTools: json['callsTools'] == true,
    );
  }

  final String toolCallId;

  /// The MCP server, as its agent names it.
  final String server;
  final String tool;
  final String uri;
  final Map<String, Object?> arguments;

  /// The MCP `CallToolResult`.
  final Map<String, Object?> result;

  /// Whether the agent can run a call this page asks for, approved first.
  final bool callsTools;

  Map<String, Object?> toUpdate() => {
    'toolCallId': toolCallId,
    'server': server,
    'tool': tool,
    'uri': uri,
    'arguments': arguments,
    'result': result,
    'callsTools': callsTools,
  };
}
