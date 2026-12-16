import 'dart:convert';

import 'package:agent_cli/descriptors.dart' show AgentPlan, AgentPlanItem;
import 'package:agent_cli/descriptors.dart' show AgentPlanItemState;
import 'package:agent_cli/read.dart'
    show
        CompactionBoundary,
        SubagentRef,
        TranscriptMessage,
        kTranscriptRewindRole;
import 'package:agent_cli/stream.dart'
    show
        FileEditKind,
        FileEditRecord,
        McpAppRef,
        ToolActivity,
        boundedToolEdits,
        askedQuestionsIn,
        boundedToolOutput,
        looksLikeImagePath,
        proposedPlanIn,
        spillToolImage,
        toolSubjectFor;
import 'package:karmashala_session_engine/store.dart'
    show SessionMessage, SessionMessageDao, SessionMessageRole;

import '../acp/acp_extensions.dart';
import '../acp/acp_prompt_images.dart' show splitAttachedImages;
import '../acp/acp_tool_json.dart' show kEditsTruncatedKey;
import '../acp/claude/claude_tools.dart' show ClaudeTools;

/// One row of `session_messages` as a transcript row: its [ordinal] is its
/// index, [revision] is when it last changed.
typedef ProjectedMessage = ({
  int ordinal,
  int revision,
  TranscriptMessage message,
});

/// A whole session as transcript rows, with the revision each last changed at.
typedef ProjectedTranscript = ({
  int revision,
  List<TranscriptMessage> messages,
  List<int> changedAt,
});

/// **A session's transcript read from `session_messages`** rather than from
/// the agent's own file (ACP design, C3): the server wrote the rows, so a
/// row's revision is the record's own and a client is sent only what moved.
class SessionMessageTranscriptSource {
  SessionMessageTranscriptSource(this.messages);

  final SessionMessageDao messages;

  /// Every session served from the table has this generation: the table is
  /// one record, read in place, and its revisions outlive this process.
  static const String generation = 'messages';

  int latestRevision(String sessionId) => messages.latestRevision(sessionId);

  /// The whole session, oldest first.
  ProjectedTranscript readAll(String sessionId) {
    final rows = messages.listAfter(sessionId);
    var revision = 0;
    for (final row in rows) {
      if (row.revision > revision) revision = row.revision;
    }
    return (
      revision: revision,
      messages: [for (final row in rows) project(row)],
      changedAt: [for (final row in rows) row.revision],
    );
  }

  /// The rows that changed after [revision], by ordinal.
  List<ProjectedMessage> readSince(String sessionId, int revision) => [
    for (final row in messages.listSince(sessionId, revision))
      (ordinal: row.ordinal, revision: row.revision, message: project(row)),
  ];

  /// [row] as the chat view draws it. A tool call still open is marked
  /// `pendingToolUseId` and has no output, which is how the view tells
  /// "running" from "answered with nothing"; a plan rides on the row's tool.
  static TranscriptMessage project(SessionMessage row) {
    final tool = _toolOf(row);
    // The images a prompt attached are drawn in its bubble, not listed.
    final attached = row.role == SessionMessageRole.user
        ? splitAttachedImages(row.text).paths
        : const <String>[];
    return TranscriptMessage(
      role: row.messageId == AcpExtensions.rewoundMessageId
          ? kTranscriptRewindRole
          : row.role.name,
      text: attached.isEmpty
          ? row.text
          : splitAttachedImages(row.text).textWithout(attached.toSet()),
      thinking: row.thinking,
      tool: tool?.activity,
      at: row.createdAt,
      pendingToolUseId: tool?.pendingId,
      compaction: _compactionOf(row.messageId),
      parentToolUseId: _parentIn(row.toolJson),
      images: attached,
      model: row.role == SessionMessageRole.agent ? row.model : null,
      subagent: _subagentOf(row.toolJson),
    );
  }

  /// The subagent a Claude `Agent` call started, by the task id its bridge
  /// put in `_meta.claudeCode.task`. The server reads it by that id.
  static SubagentRef? _subagentOf(String? toolJson) {
    final json = _object(toolJson);
    final meta = json?['_meta'];
    final claude = meta is Map ? meta['claudeCode'] : null;
    if (claude is! Map) return null;
    final task = claude['task'];
    final name = _string(claude['toolName']);
    if (task is! Map ||
        (name != null && !ClaudeTools.subagentTools.contains(name))) {
      return null;
    }
    final taskId = _string(task['taskId']);
    final callId = _string(json!['toolCallId']);
    if (taskId == null || callId == null) return null;
    return SubagentRef(
      toolUseId: callId,
      filePath: '',
      agentType: _string(task['subagentType']) ?? '',
      description: _string(task['description']) ?? '',
      spawnDepth: 1,
      agentId: taskId,
    );
  }

  /// The subagent call a tool row ran under, from the `parentToolUseId` its
  /// agent put in its `_meta` (Claude's bridge does).
  static String? _parentIn(String? toolJson) {
    final meta = _object(toolJson)?['_meta'];
    if (meta is! Map) return null;
    for (final value in meta.values) {
      if (value is Map) {
        if (_string(value['parentToolUseId']) case final parent?) {
          return parent;
        }
      }
    }
    return null;
  }

  /// The boundary a compaction row marks, as a terminal transcript's
  /// summary row carries it.
  static CompactionBoundary? _compactionOf(String? messageId) {
    const marker = AcpExtensions.compactionMessageId;
    if (messageId == null || !messageId.startsWith(marker)) return null;
    final trigger = messageId.length > marker.length + 1
        ? messageId.substring(marker.length + 1)
        : null;
    return CompactionBoundary(trigger: trigger);
  }

  static ({ToolActivity activity, String? pendingId})? _toolOf(
    SessionMessage row,
  ) {
    final plan = _planOf(row.planJson);
    final json = _object(row.toolJson);
    if (json == null) {
      if (plan == null) return null;
      return (
        activity: ToolActivity(
          name: 'plan',
          subject: plan.headline,
          plan: plan,
        ),
        pendingId: null,
      );
    }
    final status = _string(json['status'])?.toLowerCase();
    final open = status == null || _openStatuses.contains(status);
    final failed = status == 'failed' || status == 'error';
    String? output;
    var truncated = false;
    // A running command's output so far is shown too; it stays pending.
    final text = open ? _terminalOutputOf(json) : _outputOf(json);
    if (text != null) (output, truncated) = boundedToolOutput(text);
    final (edits, editsCut) = boundedToolEdits(_editsOf(json['content']));
    final kind = _string(json['kind']);
    final named =
        _toolNameIn(json['_meta']) ??
        _string(json['name']) ??
        _kindNames[kind] ??
        // A row stored before the bridge kept the name beside the task.
        (_subagentOf(row.toolJson) == null ? null : 'Agent');
    return (
      activity: ToolActivity(
        name: named ?? _string(json['title']) ?? kind ?? 'tool',
        imagePath: _imageOf(json, kind),
        subject:
            _subjectOf(json['locations']) ??
            toolSubjectFor(named ?? '', json['rawInput']) ??
            // Its title says what it acts on when its kind names it.
            (named == null ? null : _string(json['title'])),
        output: output,
        outputTruncated: truncated,
        isError: failed,
        plan: plan,
        kind: _string(json['kind']),
        edits: edits,
        editsTruncated: editsCut || json[kEditsTruncatedKey] == true,
        proposedPlan: proposedPlanIn(json['rawInput']),
        questions: askedQuestionsIn(json['rawInput']),
        // A closed call's row stops changing once it closes.
        endedAt: open ? null : row.updatedAt,
        app: open || failed ? null : _appIn(json['_meta']),
      ),
      pendingId: open ? (_string(json['toolCallId']) ?? row.id) : null,
    );
  }

  /// The MCP App the runtime noted on the call (`_meta.karmashala.mcpApp`).
  static McpAppRef? _appIn(Object? meta) => switch (meta) {
    {'karmashala': {'mcpApp': final app}} => McpAppRef.fromJson(app),
    _ => null,
  };

  /// A call's tool by the agent's own name for it: a `toolName` it put in
  /// its `_meta` (Claude's `Bash`, `mcp__server__tool`).
  static String? _toolNameIn(Object? meta) {
    if (meta is! Map) return null;
    for (final value in meta.values) {
      if (value is Map) {
        if (_string(value['toolName']) case final name?) return name;
      }
    }
    return null;
  }

  /// What an ACP kind is called on a card when the agent named no tool.
  static const Map<String?, String> _kindNames = {
    'execute': 'Shell',
    'edit': 'Edit',
    'read': 'Read',
    'delete': 'Delete',
    'move': 'Move',
    'search': 'Search',
    'fetch': 'Fetch',
  };

  static const Set<String> _openStatuses = {
    'pending',
    'in_progress',
    'running',
  };

  /// The image a call answered with — a link to an image file, or inline
  /// image content, written to one — else the image file it looked at.
  static String? _imageOf(Map<String, Object?> json, String? kind) {
    final content = json['content'];
    if (content is List) {
      for (final block in content) {
        final inner = block is Map ? block['content'] : null;
        if (inner is! Map) continue;
        final mime = _string(inner['mimeType']);
        switch (inner['type']) {
          case 'resource_link' || 'image' when _string(inner['uri']) != null:
            final uri = Uri.tryParse(inner['uri'] as String);
            if (uri == null || uri.scheme != 'file') continue;
            final path = uri.toFilePath();
            if (looksLikeImagePath(path)) return path;
          case 'image':
            final data = _string(inner['data']);
            if (data == null) continue;
            if (spillToolImage(data, mimeType: mime) case final path?) {
              return path;
            }
        }
      }
    }
    // An MCP result kept whole as the raw output: its picture is drawn too.
    final raw = json['rawOutput'];
    final rawContent = raw is Map ? raw['content'] : null;
    if (rawContent is List) {
      for (final item in rawContent) {
        if (item is! Map || item['type'] != 'image') continue;
        final data = _string(item['data']);
        if (data == null) continue;
        if (spillToolImage(data, mimeType: _string(item['mimeType']))
            case final path?) {
          return path;
        }
      }
    }
    if (kind == 'edit' || kind == 'delete' || kind == 'move') return null;
    final locations = json['locations'];
    if (locations is! List) return null;
    for (final location in locations) {
      final path = location is Map ? _string(location['path']) : null;
      if (path != null) return looksLikeImagePath(path) ? path : null;
    }
    return null;
  }

  /// The first location's path, as the identifying line of the call.
  static String? _subjectOf(Object? locations) {
    if (locations is! List) return null;
    for (final location in locations) {
      if (location is! Map) continue;
      final path = _string(location['path']);
      if (path == null) continue;
      final line = location['line'];
      return line is int ? '$path:$line' : path;
    }
    return null;
  }

  /// The call's `diff` content as edits; an absent `oldText` is a new file.
  static List<FileEditRecord> _editsOf(Object? content) {
    if (content is! List) return const [];
    return [
      for (final block in content)
        if (block is Map && block['type'] == 'diff')
          if (_string(block['path']) case final path?)
            FileEditRecord(
              path: path,
              kind: block['oldText'] is String
                  ? FileEditKind.modified
                  : FileEditKind.created,
              oldText: _text(block['oldText']),
              newText: _text(block['newText']),
            ),
    ];
  }

  static String? _text(Object? value) => value is String ? value : null;

  /// What a running call has printed so far — its embedded terminals, or the
  /// text it streams as content (Codex's commands) — or null. Never a diff.
  static String? _terminalOutputOf(Map<String, Object?> json) {
    final content = json['content'];
    if (content is! List) return null;
    final printed = [
      for (final block in content)
        if (block is Map)
          if (switch (block['type']) {
                'terminal' => block['output'],
                'content' => switch (block['content']) {
                  {'type': 'text', 'text': final Object? text} => text,
                  _ => null,
                },
                _ => null,
              }
              case final String text when text.isNotEmpty)
            text,
    ];
    return printed.isEmpty ? null : printed.join('\n');
  }

  /// What the call answered: its content blocks' text, else its raw output.
  static String? _outputOf(Map<String, Object?> json) {
    final content = json['content'];
    final parts = <String>[];
    var pictured = false;
    if (content is List) {
      for (final block in content) {
        if (block is! Map) continue;
        switch (block['type']) {
          case 'content':
            final inner = block['content'];
            final text = inner is Map ? _string(inner['text']) : null;
            if (text != null) parts.add(text);
            if (inner is Map && inner['type'] == 'image') pictured = true;
          case 'diff':
            final path = _string(block['path']);
            if (path != null) parts.add('edited $path');
          case 'terminal':
            final printed = block['output'];
            final id = _string(block['terminalId']);
            if (printed is String && printed.isNotEmpty) {
              parts.add(printed);
            } else if (id != null) {
              parts.add('terminal $id');
            }
        }
      }
    }
    if (parts.isNotEmpty) return parts.join('\n');
    // The picture is the answer, drawn from its file: its bytes are no text.
    if (pictured) return null;
    final raw = json['rawOutput'];
    if (raw == null) return null;
    return raw is String ? raw : jsonEncode(_withoutImageData(raw));
  }

  /// [value] with each image's base64 replaced by `[image]`: the picture is
  /// drawn from its file, and its bytes printed are only noise.
  static Object? _withoutImageData(Object? value) => switch (value) {
    Map(:final entries) when value['type'] == 'image' => {
      for (final e in entries)
        if (e.key != 'data') e.key: e.value,
      'data': '[image]',
    },
    Map(:final entries) => {
      for (final e in entries) e.key: _withoutImageData(e.value),
    },
    List() => [for (final item in value) _withoutImageData(item)],
    _ => value,
  };

  /// Either the plan's wire form (`items`) or ACP's `plan` update
  /// (`entries` of `content`/`status`). Null when it is neither.
  static AgentPlan? _planOf(String? planJson) {
    final json = _object(planJson);
    if (json == null) return null;
    try {
      if (json['items'] is List) return AgentPlan.fromJson(json);
    } on FormatException {
      return null;
    }
    final entries = json['entries'];
    if (entries is! List) return null;
    return AgentPlan(
      items: [
        for (final entry in entries)
          if (entry is Map)
            if (_string(entry['content']) case final text?)
              AgentPlanItem(
                text: text,
                state: switch (_string(entry['status'])) {
                  'pending' => AgentPlanItemState.pending,
                  'in_progress' => AgentPlanItemState.inProgress,
                  'completed' => AgentPlanItemState.completed,
                  _ => AgentPlanItemState.unrecorded,
                },
              ),
      ],
    );
  }

  static Map<String, Object?>? _object(String? json) {
    if (json == null || json.isEmpty) return null;
    final Object? decoded;
    try {
      decoded = jsonDecode(json);
    } on FormatException {
      return null;
    }
    return decoded is Map ? decoded.cast<String, Object?>() : null;
  }

  static String? _string(Object? value) =>
      value is String && value.isNotEmpty ? value : null;
}
