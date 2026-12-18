import 'dart:convert';

import '../../sessions/tool_activity.dart';
import '../adapter/agent_media_reader.dart';
import '../adapter/transcript_media_block.dart';

/// The pictures in one Codex rollout line, including tool outputs.
class CodexMediaReader implements AgentMediaReader {
  const CodexMediaReader();

  @override
  List<TranscriptMediaBlock> blocksIn(
    Map<Object?, Object?> json,
    TranscriptMediaCalls calls,
  ) {
    final payload = json['payload'];
    if (payload is! Map) return const [];
    final blocks = <TranscriptMediaBlock>[];
    switch (payload['type']) {
      case 'message':
        return _pictures(payload['content'], TranscriptMediaOrigin.pasted);
      case 'function_call':
      case 'custom_tool_call':
        final id = payload['call_id'];
        final name = payload['name'];
        if (id is String && name is String) calls.names[id] = name;
        final arguments = payload['arguments'];
        if (arguments is! String) return const [];
        final Object? decoded;
        try {
          decoded = jsonDecode(arguments);
        } on FormatException {
          return const [];
        }
        final path = toolActivityFor(
          name is String ? name : 'tool',
          decoded,
        ).imagePath;
        if (path != null) {
          if (id is String) calls.pathed.add(id);
          blocks.add(
            TranscriptMediaBlock.path(path, tool: name is String ? name : null),
          );
        }
      case 'function_call_output':
      case 'custom_tool_call_output':
        final id = payload['call_id'];
        final tool = id is String ? calls.names.remove(id) : null;
        if (id is String && calls.pathed.remove(id)) return const [];
        return _pictures(
          payload['output'],
          TranscriptMediaOrigin.captured,
          tool: tool,
        );
    }
    return blocks;
  }

  static List<TranscriptMediaBlock> _pictures(
    Object? content,
    TranscriptMediaOrigin origin, {
    String? tool,
  }) {
    if (content is! List) return const [];
    final blocks = <TranscriptMediaBlock>[];
    for (final part in content) {
      if (part is! Map ||
          (part['type'] != 'input_image' && part['type'] != 'image')) {
        continue;
      }
      final url = part['image_url'] ?? part['url'];
      if (url is! String) continue;
      if (_dataUri(url) case (final type, final data)) {
        blocks.add(TranscriptMediaBlock.inline(type, data, origin, tool: tool));
      } else if (looksLikeImagePath(url)) {
        blocks.add(TranscriptMediaBlock.path(url, tool: tool));
      }
    }
    return blocks;
  }

  static (String, String)? _dataUri(String value) {
    if (!value.startsWith('data:')) return null;
    final comma = value.indexOf(',');
    if (comma < 0) return null;
    final head = value.substring(5, comma);
    if (!head.endsWith(';base64')) return null;
    return (head.substring(0, head.length - 7), value.substring(comma + 1));
  }
}
