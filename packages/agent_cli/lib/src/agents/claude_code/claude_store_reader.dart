import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../domain/agent_ids.dart';
import '../../environments/environment_path.dart';
import '../../cli_detection/domain/detected_session.dart';
import '../../cli_detection/domain/session_stats.dart';
import '../adapter/agent_stats.dart';
import '../adapter/store_server_launch.dart';
import '../../cli_detection/data/saved_readings.dart';
import '../../cli_detection/data/store_scan_slots.dart';
import '../../cli_detection/data/store_session_reader.dart';

/// The `projects/` subdirectory Claude Code writes a session in when its
/// working directory is [cwd] — every character that is not a letter or a digit
/// replaced by `-`.
///
/// **Encode only.** The decode direction is ambiguous and this file's own
/// header, and `ConversationStoreIndex`, both refuse it: `/a/b-c` and `/a/b/c`
/// encode the same. Encoding is a function and has one answer, which is what
/// makes the store *addressable* from a repository path — see
/// [ClaudeStoreReader.read]'s `directories`.
///
/// Verified against the owner's two stores on 2026-09-05: `C:\` → `C--`,
/// `/tmp/claude-1000/-mnt-c-…` → `-tmp-claude-1000--mnt-c-…`. Case is
/// **preserved** by Claude and both `G--dev-…` and `g--dev-…` exist there, so
/// callers must compare case-insensitively; [read] lowercases what it is given
/// and what it lists.
String claudeStoreDirectoryName(String cwd) =>
    cwd.replaceAll(RegExp('[^A-Za-z0-9]'), '-');

/// Reads Claude Code sessions from a `.claude` store directory.
///
/// Ported from the reference Karmashala CLI and adapted to bind sessions to an
/// execution environment. Each `<claudeHome>/projects/<dir>/<id>.jsonl` is one
/// session; the real `cwd` is taken from inside the file (the folder name is a
/// lossy dash-encoding). Title precedence: `custom-title` > `ai-title` > first
/// user message preview. The `entrypoint` field distinguishes SDK-spawned
/// subagents.
class ClaudeStoreReader implements StoreSessionReader, SessionStatsReader {
  ClaudeStoreReader({ClaudeStoreCache? cache})
    : _cache = cache ?? ClaudeStoreCache.shared;

  /// What each session file was last seen to say. Shared by default, because
  /// the saving is across *scans* — a fresh cache every pass would read the
  /// whole 2.4 GB again. A test passes its own so it starts cold.
  final ClaudeStoreCache _cache;

  /// Bytes actually pulled off the disk, over every scan this reader has run.
  ///
  /// The cost claim, exposed rather than inferred: the scan's whole purpose is
  /// to be proportional to what changed, and a number nobody can read is a
  /// promise nobody can check.
  int bytesRead = 0;

  /// Reads all sessions under [claudeHome] (a `.claude` directory), tagging them
  /// with [environmentId]. Returns an empty list if the store is absent.
  ///
  /// [directories] narrows the read to the `projects/` subdirectories with
  /// those lowercased names — [claudeStoreDirectoryName] of each working
  /// directory the caller cares about. The top-level listing still happens, so
  /// nothing is guessed: the names that came back are matched against the set.
  /// On the owner's WSL store that is 12 listings and the ~5 that are his
  /// repositories, instead of 12 listings and 663 files.
  ///
  /// **Only a caller that knows every path it wants may pass it.** Auto-import
  /// does — it is handed the repositories. "Detect CLI sessions" must not: its
  /// whole job is to find projects the workspace has never heard of.
  ///
  /// [slots] bounds how many project directories are read at once. Null reads
  /// them all together, which is what the concurrency test asks for so the
  /// bound is about something.
  /// [storeServer] is ignored — Claude Code has no app-server to ask.
  @override
  Future<List<DetectedSession>> read(
    String claudeHome,
    String environmentId, {
    Set<String>? directories,
    StoreScanSlots? slots,
    StoreServerLaunch? storeServer,
  }) async {
    final projectsDir = Directory(p.join(claudeHome, 'projects'));
    if (!await projectsDir.exists()) return const [];

    final buckets = <List<DetectedSession>>[];
    final reads = <Future<void>>[];
    await for (final projectEntity in projectsDir.list()) {
      if (projectEntity is! Directory) continue;
      if (directories != null &&
          !directories.contains(p.basename(projectEntity.path).toLowerCase())) {
        continue;
      }
      // Indexed rather than appended, so bounded concurrency does not reorder
      // what a sequential read returned.
      final bucket = <DetectedSession>[];
      buckets.add(bucket);
      Future<void> readDir() =>
          _readDirectory(projectEntity, claudeHome, environmentId, bucket);
      reads.add(slots == null ? readDir() : slots.run(readDir));
    }
    await Future.wait(reads);
    return [for (final bucket in buckets) ...bucket];
  }

  Future<void> _readDirectory(
    Directory directory,
    String claudeHome,
    String environmentId,
    List<DetectedSession> into,
  ) async {
    await for (final fileEntity in directory.list()) {
      if (fileEntity is! File || !fileEntity.path.endsWith('.jsonl')) continue;
      final FileStat stat;
      try {
        stat = await fileEntity.stat();
      } on Object {
        continue;
      }
      final entry = await _readEntry(fileEntity, stat);
      final session = entry.toSession(
        fileEntity.path,
        claudeHome,
        environmentId,
      );
      if (session != null) into.add(session);
    }
  }

  /// What one session's own file adds up to, resumed from wherever the last
  /// read of it stopped.
  ///
  /// The same read [read] does, narrowed to one file and answered out of the
  /// same cache — **not** a second pass. A file the store scan has already
  /// walked costs a `stat` and nothing else, which is what makes opening the
  /// stats dialog twice free; see `claude_store_stats_test.dart`.
  ///
  /// Null only when the file cannot be stat'ed.
  @override
  Future<SessionStats?> readSessionStats(String filePath) async {
    final file = File(filePath);
    final FileStat stat;
    try {
      stat = await file.stat();
    } on Object {
      return null;
    }
    if (stat.type == FileSystemEntityType.notFound) return null;
    return (await _readEntry(file, stat)).stats;
  }

  Future<_ClaudeStoreEntry> _readEntry(File file, FileStat stat) async {
    final path = file.path;
    final cached = _cache._lookup(path);

    // Untouched since we last read it, so it still says what it said. This is
    // the whole scan in the steady state: the owner's store is **2.4 GB across
    // 540 files**, of which one or two are being written, and re-decoding all
    // of it on every slow slot is what made switching sessions and starting one
    // lag. A `stat` answers for the rest.
    if (cached != null &&
        cached.size == stat.size &&
        cached.modified == stat.modified) {
      return cached;
    }

    // Grown since — the ordinary case for a live session. Resume from the last
    // complete line rather than re-reading from the top: a title is re-stamped
    // throughout the file (1,034 times in the owner's largest) so only the
    // newest matters, and `cwd`, the preview and the entrypoint are first-wins
    // and already known.
    final resume =
        cached != null &&
            stat.size >= cached.consumed &&
            await anchorHolds(file, cached.consumed, cached.anchor)
        ? cached
        : null;
    var aiTitle = resume?.aiTitle;
    var customTitle = resume?.customTitle;
    var preview = resume?.preview ?? '';
    var cwd = resume?.cwd;
    var entrypoint = resume?.entrypoint;
    var consumed = resume?.consumed ?? 0;
    // The counts resume with the byte offset rather than being recomputed. A
    // copy: the store scan and the stats dialog can resume from one entry at
    // the same time, and a read that fails must leave it as it was.
    final counters = resume?.counters.copy() ?? _ClaudeCounters();

    var readable = true;
    var anchor = Uint8List(0);
    try {
      // Byte-accurate rather than `LineSplitter`, because the offset to resume
      // from has to be a byte offset that lands on a line boundary — a file
      // whose last line has no newline yet must not be resumed mid-record.
      final pending = BytesBuilder(copy: false);
      await for (final read in file.openRead(consumed)) {
        final chunk = read is Uint8List ? read : Uint8List.fromList(read);
        bytesRead += chunk.length;
        var start = 0;
        while (true) {
          final i = chunk.indexOf(0x0A, start);
          if (i < 0) break;
          pending.add(Uint8List.sublistView(chunk, start, i));
          start = i + 1;
          consumed += pending.length + 1;
          final line = utf8.decode(pending.takeBytes(), allowMalformed: true);
          if (line.isEmpty) continue;
          final Map<String, dynamic> json;
          try {
            final decoded = jsonDecode(line);
            if (decoded is! Map<String, dynamic>) continue;
            json = decoded;
          } on FormatException {
            continue;
          }
          switch (json['type']) {
            case 'ai-title':
              final t = json['aiTitle'];
              if (t is String && t.trim().isNotEmpty) aiTitle = t;
            case 'custom-title':
              final t = json['customTitle'];
              if (t is String && t.trim().isNotEmpty) customTitle = t;
            case 'user':
              if (preview.isEmpty) preview = _extractUserMessage(json);
              cwd ??= json['cwd'] as String?;
              if (entrypoint == null) {
                final ep = json['entrypoint'];
                if (ep is String && ep.isNotEmpty) entrypoint = ep;
              }
              counters.countUser(json);
            case 'assistant':
              counters.countAssistant(json);
          }
          counters.markTime(json['timestamp']);
          cwd ??= json['cwd'] as String?;
        }
        pending.add(Uint8List.sublistView(chunk, start));
      }
      // Whatever is left has no newline after it: a record still being written.
      // It is deliberately not counted as consumed, so the next scan reads it
      // whole rather than resuming inside it.
      anchor = await anchorBefore(file, consumed);
    } catch (_) {
      // Corrupt or unreadable — keep whatever was collected.
      readable = false;
    }

    final entry = _ClaudeStoreEntry(
      size: stat.size,
      modified: stat.modified,
      consumed: consumed,
      anchor: anchor,
      aiTitle: aiTitle,
      customTitle: customTitle,
      preview: preview,
      cwd: cwd,
      entrypoint: entrypoint,
      counters: counters,
    );
    // A file that threw is not remembered, so a locked one is tried again on
    // the next scan rather than being frozen at whatever it managed to say.
    // One that simply has no `cwd` yet *is* remembered: it still grows, and a
    // size change is what brings it back.
    if (readable) _cache._store(path, entry);
    return entry;
  }

  static String _extractUserMessage(Map<String, dynamic> entry) {
    final msg = entry['message'];
    if (msg is String) return _truncate(msg);
    if (msg is Map<String, dynamic>) {
      final content = msg['content'];
      if (content is String) return _truncate(content);
      if (content is List) {
        for (final part in content) {
          if (part is Map<String, dynamic>) {
            final text = part['text'];
            if (text is String && text.trim().isNotEmpty) {
              return _truncate(text);
            }
          } else if (part is String && part.trim().isNotEmpty) {
            return _truncate(part);
          }
        }
      }
    }
    return '';
  }

  static String _truncate(String s, [int max = 120]) {
    final trimmed = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (trimmed.length <= max) return trimmed;
    return '${trimmed.substring(0, max - 1)}…';
  }
}

/// What one session file was last seen to say, and how much of it was read.
class _ClaudeStoreEntry {
  _ClaudeStoreEntry({
    required this.size,
    required this.modified,
    required this.consumed,
    required this.anchor,
    required this.aiTitle,
    required this.customTitle,
    required this.preview,
    required this.cwd,
    required this.entrypoint,
    required this.counters,
  });

  final int size;
  final DateTime modified;

  /// Bytes up to and including the last complete line. Never the file's size
  /// when it ends mid-record, so a resume cannot start inside one.
  final int consumed;

  /// The bytes ending at [consumed]; see [anchorBefore].
  final Uint8List anchor;

  final String? aiTitle;
  final String? customTitle;
  final String preview;
  final String? cwd;
  final String? entrypoint;

  /// The counts at [consumed]. Never changed: a resume counts into a copy.
  final _ClaudeCounters counters;

  SessionStats get stats => counters.toStats();

  Map<String, Object?> toSaved() => {
    'size': size,
    'modified': savedTime(modified),
    'consumed': consumed,
    'anchor': savedBytes(anchor),
    'aiTitle': aiTitle,
    'customTitle': customTitle,
    'preview': preview,
    'cwd': cwd,
    'entrypoint': entrypoint,
    'counters': counters.toSaved(),
  };

  static _ClaudeStoreEntry fromSaved(Map<String, Object?> saved) =>
      _ClaudeStoreEntry(
        size: saved['size']! as int,
        modified: timeSaved(saved['modified'])!,
        consumed: saved['consumed']! as int,
        anchor: bytesSaved(saved['anchor']),
        aiTitle: saved['aiTitle'] as String?,
        customTitle: saved['customTitle'] as String?,
        preview: saved['preview']! as String,
        cwd: saved['cwd'] as String?,
        entrypoint: saved['entrypoint'] as String?,
        counters: _ClaudeCounters.fromSaved(
          saved['counters']! as Map<String, Object?>,
        ),
      );

  DetectedSession? toSession(
    String path,
    String claudeHome,
    String environmentId,
  ) {
    final directory = cwd;
    if (directory == null || directory.isEmpty) return null;
    return DetectedSession(
      cli: AgentIds.claudeCode,
      sessionId: p.basenameWithoutExtension(path),
      cwd: EnvironmentPath(environmentId: environmentId, path: directory),
      filePath: path,
      storeHome: claudeHome,
      title: customTitle ?? aiTitle,
      preview: preview,
      modifiedAt: modified,
      entrypoint: entrypoint,
    );
  }
}

/// What one session file adds up to, counted as it is read.
///
/// Carried by [_ClaudeStoreEntry] and copied, so a resumed read continues the
/// tally from where the last one stopped instead of starting over — the same
/// bargain the byte offset makes, applied to the numbers.
class _ClaudeCounters {
  _ClaudeCounters();

  factory _ClaudeCounters.fromSaved(Map<String, Object?> saved) {
    final counters = _ClaudeCounters()
      ..turns = saved['turns']! as int
      ..replies = saved['replies']! as int
      ..toolCalls = saved['toolCalls']! as int
      ..inputTokens = saved['input']! as int
      ..outputTokens = saved['output']! as int
      ..cacheCreatedTokens = saved['cacheCreated']! as int
      ..cacheReadTokens = saved['cacheRead']! as int
      ..reasoningTokens = saved['reasoning']! as int
      ..sawUsage = saved['sawUsage']! as bool
      ..sawThinking = saved['sawThinking']! as bool
      ..lastPromptTokens = saved['lastPrompt'] as int?
      ..firstAt = timeSaved(saved['firstAt'], utc: true)
      ..lastAt = timeSaved(saved['lastAt'], utc: true)
      ..lastReplyId = saved['lastReplyId'] as String?;
    counters.toolCallsByName.addAll(countsSaved(saved['tools']));
    counters.outputPerTurn.addAll((saved['outputPerTurn']! as List).cast());
    counters.reasoningPerTurn.addAll(
      (saved['reasoningPerTurn']! as List).cast(),
    );
    for (final MapEntry(:key, :value) in (saved['models']! as Map).entries) {
      final [input, output, created, read] = (value as List).cast<int>();
      counters.byModel[key as String] = _ModelTally()
        ..add(input, output, created, read);
    }
    return counters;
  }

  Map<String, Object?> toSaved() => {
    'turns': turns,
    'replies': replies,
    'toolCalls': toolCalls,
    'input': inputTokens,
    'output': outputTokens,
    'cacheCreated': cacheCreatedTokens,
    'cacheRead': cacheReadTokens,
    'reasoning': reasoningTokens,
    'sawUsage': sawUsage,
    'sawThinking': sawThinking,
    'lastPrompt': lastPromptTokens,
    'firstAt': savedTime(firstAt),
    'lastAt': savedTime(lastAt),
    'lastReplyId': lastReplyId,
    'tools': toolCallsByName,
    'outputPerTurn': outputPerTurn,
    'reasoningPerTurn': reasoningPerTurn,
    'models': {
      for (final MapEntry(:key, :value) in byModel.entries)
        key: [value.input, value.output, value.cacheCreated, value.cacheRead],
    },
  };

  _ClaudeCounters copy() {
    final counters = _ClaudeCounters()
      ..turns = turns
      ..replies = replies
      ..toolCalls = toolCalls
      ..inputTokens = inputTokens
      ..outputTokens = outputTokens
      ..cacheCreatedTokens = cacheCreatedTokens
      ..cacheReadTokens = cacheReadTokens
      ..reasoningTokens = reasoningTokens
      ..sawUsage = sawUsage
      ..sawThinking = sawThinking
      ..lastPromptTokens = lastPromptTokens
      ..firstAt = firstAt
      ..lastAt = lastAt
      ..lastReplyId = lastReplyId;
    counters.toolCallsByName.addAll(toolCallsByName);
    counters.outputPerTurn.addAll(outputPerTurn);
    counters.reasoningPerTurn.addAll(reasoningPerTurn);
    for (final MapEntry(:key, :value) in byModel.entries) {
      counters.byModel[key] = _ModelTally()
        ..add(value.input, value.output, value.cacheCreated, value.cacheRead);
    }
    return counters;
  }

  int turns = 0;
  int replies = 0;
  int toolCalls = 0;
  int inputTokens = 0;
  int outputTokens = 0;
  int cacheCreatedTokens = 0;
  int cacheReadTokens = 0;
  int reasoningTokens = 0;
  bool sawUsage = false;

  /// Whether any reply carried `output_tokens_details.thinking_tokens`. A
  /// store written before Claude Code broke thinking out has no reasoning
  /// count at all, which is not the same as none.
  bool sawThinking = false;
  final Map<String, int> toolCallsByName = {};
  final Map<String, _ModelTally> byModel = {};
  int? lastPromptTokens;
  final List<int> outputPerTurn = [];
  final List<int> reasoningPerTurn = [];
  DateTime? firstAt;
  DateTime? lastAt;

  /// The `message.id` of the previous `assistant` record. See [countAssistant].
  String? lastReplyId;

  void markTime(Object? timestamp) {
    if (timestamp is! String || timestamp.isEmpty) return;
    final at = DateTime.tryParse(timestamp)?.toUtc();
    if (at == null) return;
    final first = firstAt, last = lastAt;
    if (first == null || at.isBefore(first)) firstAt = at;
    if (last == null || at.isAfter(last)) lastAt = at;
  }

  /// A prompt the user actually sent.
  ///
  /// **Tool results are `user` records too.** In the owner's largest session
  /// there are 3,442 of them against 213 real prompts, so counting the type
  /// alone overstates the turns by sixteen times. Sidechain records belong to a
  /// delegated agent and are counted against its own file, not this one.
  void countUser(Map<String, dynamic> json) {
    if (json['isSidechain'] == true || json['isMeta'] == true) return;
    final message = json['message'];
    if (message is Map) {
      final content = message['content'];
      if (content is List) {
        for (final block in content) {
          if (block is Map && block['type'] == 'tool_result') return;
        }
      }
    }
    turns++;
    outputPerTurn.add(0);
    reasoningPerTurn.add(0);
  }

  /// One model reply, and the tool calls it made.
  ///
  /// **A single API response is written as several records**, one per content
  /// block — thinking, text, tool_use — and every one of them repeats the same
  /// `usage`. Summing them multiplies the tokens by up to ten. The blocks for
  /// one message are written together, so skipping a repeat of the previous
  /// record's `message.id` costs one string and catches **2,090 of the 2,108**
  /// duplicate records in the owner's largest session — 5,402 records for 3,294
  /// replies. The eighteen it misses are records a resume replayed verbatim,
  /// thirty lines apart; catching those would mean remembering every id in
  /// every file, which is a much worse trade for half a percent.
  ///
  /// Tool calls are counted from **every** record, because each holds a
  /// different block — the dedup is about `usage`, not about content.
  void countAssistant(Map<String, dynamic> json) {
    if (json['isSidechain'] == true) return;
    final message = json['message'];
    if (message is! Map) return;

    final content = message['content'];
    if (content is List) {
      for (final block in content) {
        if (block is Map && block['type'] == 'tool_use') {
          toolCalls++;
          final name = block['name'];
          if (name is String && name.isNotEmpty) {
            toolCallsByName[name] = (toolCallsByName[name] ?? 0) + 1;
          }
        }
      }
    }

    final id = message['id'];
    final replyId = id is String && id.isNotEmpty ? id : null;
    if (replyId != null && replyId == lastReplyId) return;
    lastReplyId = replyId;
    replies++;

    final usage = message['usage'];
    if (usage is! Map) return;
    sawUsage = true;
    final input = _int(usage['input_tokens']);
    final output = _int(usage['output_tokens']);
    final cacheCreated = _int(usage['cache_creation_input_tokens']);
    final cacheRead = _int(usage['cache_read_input_tokens']);
    inputTokens += input;
    outputTokens += output;
    cacheCreatedTokens += cacheCreated;
    cacheReadTokens += cacheRead;
    lastPromptTokens = input + cacheCreated + cacheRead;
    if (outputPerTurn.isEmpty) {
      outputPerTurn.add(0);
      reasoningPerTurn.add(0);
    }
    outputPerTurn[outputPerTurn.length - 1] += output;

    // Thinking is inside `output_tokens`; this only says how much of it.
    final details = usage['output_tokens_details'];
    if (details is Map && details['thinking_tokens'] is num) {
      sawThinking = true;
      final thinking = _int(details['thinking_tokens']);
      reasoningTokens += thinking;
      reasoningPerTurn[reasoningPerTurn.length - 1] += thinking;
    }

    // `<synthetic>` marks a reply Claude Code wrote itself (an API error), not
    // a model call.
    final model = message['model'];
    if (model is String && model.isNotEmpty && model != '<synthetic>') {
      (byModel[model] ??= _ModelTally()).add(
        input,
        output,
        cacheCreated,
        cacheRead,
      );
    }
  }

  static int _int(Object? value) => value is num ? value.toInt() : 0;

  SessionStats toStats() => SessionStats(
    source: SessionStatsSource.localStore,
    turns: turns,
    replies: replies,
    toolCalls: toolCalls,
    // Absent rather than zero when no record carried a `usage` block: a
    // session whose tokens were never written is not a session that used none.
    tokens: sawUsage
        ? TokenTally(
            input: inputTokens,
            output: outputTokens,
            cacheCreated: cacheCreatedTokens,
            cacheRead: cacheReadTokens,
            reasoning: sawThinking ? reasoningTokens : null,
          )
        : TokenTally.unknown,
    firstActivityAt: firstAt,
    lastActivityAt: lastAt,
    toolCallsByName: Map.unmodifiable(toolCallsByName),
    tokensByModel: sawUsage
        ? {
            for (final MapEntry(:key, :value) in byModel.entries)
              key: value.toTally(),
          }
        : null,
    lastPromptTokens: lastPromptTokens,
    outputTokensPerTurn: sawUsage ? List.unmodifiable(outputPerTurn) : null,
    reasoningTokensPerTurn: sawThinking
        ? List.unmodifiable(reasoningPerTurn)
        : null,
  );
}

class _ModelTally {
  int input = 0;
  int output = 0;
  int cacheCreated = 0;
  int cacheRead = 0;

  void add(int input, int output, int cacheCreated, int cacheRead) {
    this.input += input;
    this.output += output;
    this.cacheCreated += cacheCreated;
    this.cacheRead += cacheRead;
  }

  TokenTally toTally() => TokenTally(
    input: input,
    output: output,
    cacheCreated: cacheCreated,
    cacheRead: cacheRead,
  );
}

/// Remembers what each session file said, so a scan re-reads only what moved.
///
/// A store scan runs on the status registry's slow slot whenever any session
/// row is still waiting for its CLI's name. Without this it decoded every line
/// of every file each time — measured on the owner's machine at **2.4 GB across
/// 540 files** — which is what made switching sessions and starting one lag.
class ClaudeStoreCache {
  /// The process-wide one. A scan is only cheaper than the last if it remembers
  /// across passes.
  static final ClaudeStoreCache shared = ClaudeStoreCache(
    saved: () => SavedReadings.here,
  );

  ClaudeStoreCache({SavedReadings? Function()? saved}) : _saved = saved;

  /// What outlives the process, when anything does.
  final SavedReadings? Function()? _saved;

  /// Names what [_ClaudeStoreEntry.toSaved] wrote. **Raise it whenever what is
  /// read or counted changes**, or old counts are carried on.
  static const String _savedAs = 'claude.1';

  final Map<String, _ClaudeStoreEntry> _byPath = {};

  _ClaudeStoreEntry? _lookup(String path) {
    final held = _byPath[path];
    if (held != null) return held;
    final saved = _saved?.call()?.load(_savedAs, path);
    if (saved == null) return null;
    try {
      return _byPath[path] = _ClaudeStoreEntry.fromSaved(saved);
    } on Object {
      return null;
    }
  }

  void _store(String path, _ClaudeStoreEntry entry) {
    _byPath[path] = entry;
    _saved?.call()?.save(_savedAs, path, entry.consumed, entry.toSaved);
  }

  /// Entries held — the cost claim, and what a test asserts on.
  int get length => _byPath.length;

  void clear() => _byPath.clear();
}
