import 'dart:convert';

import 'mcp_app_csp.dart';

/// The type an MCP Apps page is served as (SEP-1865).
const String kMcpAppMimeType = 'text/html;profile=mcp-app';

/// The largest page taken, in characters.
const int kMcpAppMaxHtml = 8 * 1024 * 1024;

/// Why an app cannot open, or may not do what it asked, in words.
final class McpAppRefusal implements Exception {
  const McpAppRefusal(this.message);

  final String message;

  @override
  String toString() => message;
}

/// One `ui://` resource as `resources/read` answered it.
class McpAppDocument {
  const McpAppDocument({
    required this.html,
    required this.csp,
    this.prefersBorder,
  });

  /// The page at [uri] in a `resources/read` [result]; throws
  /// [McpAppRefusal] when there is none that can be shown.
  factory McpAppDocument.fromRead(
    Map<String, Object?> result, {
    required String uri,
  }) {
    final contents = result['contents'];
    final content = contents is List
        ? contents
              .whereType<Map<Object?, Object?>>()
              .where((c) => c['uri'] == uri)
              .firstOrNull
        : null;
    if (content == null) {
      throw McpAppRefusal('The MCP server answered with nothing at $uri.');
    }
    final type = '${content['mimeType'] ?? ''}';
    if (type.replaceAll(' ', '').toLowerCase() != kMcpAppMimeType) {
      throw McpAppRefusal(
        'This app is a "$type" page, and only $kMcpAppMimeType is shown.',
      );
    }
    final html = _html(content);
    if (html == null || html.trim().isEmpty) {
      throw McpAppRefusal('The MCP server sent no page at $uri.');
    }
    if (html.length > kMcpAppMaxHtml) {
      throw const McpAppRefusal("This app's page is too large to open.");
    }
    final meta = content['_meta'];
    final ui = meta is Map ? meta['ui'] : null;
    final border = ui is Map ? ui['prefersBorder'] : null;
    return McpAppDocument(
      html: html,
      csp: McpAppCsp.fromMeta(ui is Map ? ui['csp'] : null),
      prefersBorder: border is bool ? border : null,
    );
  }

  final String html;
  final McpAppCsp csp;

  /// Whether the page asked to be drawn with a border; null: no word.
  final bool? prefersBorder;

  static String? _html(Map<Object?, Object?> content) {
    if (content['text'] case final String text) return text;
    if (content['blob'] case final String blob) {
      try {
        return utf8.decode(base64Decode(blob), allowMalformed: true);
      } on FormatException {
        return null;
      }
    }
    return null;
  }
}
