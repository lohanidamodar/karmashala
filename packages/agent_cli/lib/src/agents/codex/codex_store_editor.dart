import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import '../../cli_detection/domain/detected_session.dart';
import '../../process/symlink_target.dart';
import '../adapter/agent_store_editor.dart';

final _log = Logger('cli.sessionMutator');

/// Renames and removes Codex conversations the way Codex does: a rename is
/// *asked of Codex*, and a delete keeps `session_index.jsonl` in step.
class CodexStoreEditor implements AgentStoreEditor {
  const CodexStoreEditor({this.beforeCommit});

  /// Runs after the index was read, before it is replaced: the moment a line
  /// Codex appends can land. A test's seam, else null.
  final Future<void> Function(File index)? beforeCommit;

  /// Asks Codex itself to name the thread. `session_index.jsonl` is a mirror
  /// Codex writes and never reads, so writing it there would be overwritten.
  /// With no server to ask, the rename is skipped, never faked.
  @override
  Future<void> rename(
    DetectedSession session,
    String title,
    StoreEditContext context,
  ) async {
    final client = context.serverFor?.call(
      session.environmentId,
      session.storeHome,
    );
    if (client == null) {
      _log.warning('No Codex to rename ${session.sessionId} in');
      return;
    }
    try {
      final failure = await client.rename(session.sessionId, title);
      if (failure != null) {
        _log.warning('Codex would not rename ${session.sessionId}: $failure');
      }
    } catch (error) {
      _log.warning(
        'Could not reach Codex to rename ${session.sessionId}',
        error,
      );
    }
  }

  /// Attempts before an index Codex keeps appending to is left for next time.
  static const int maxPruneAttempts = 3;

  /// Drops the index entries naming any of [conversationIds] — one read, and
  /// one write when any is there. Read again when Codex appended in between, so
  /// its line is not lost.
  @override
  Future<void> prune(
    String storeHome,
    Set<String> conversationIds,
    StoreEditContext context,
  ) async {
    final counters = context.counters;
    final index = await followSymlink(
      File(p.join(storeHome, 'session_index.jsonl')),
    );
    for (var attempt = 0; attempt < maxPruneAttempts; attempt++) {
      final before = await index.stat();
      if (before.type == FileSystemEntityType.notFound) return;
      counters.storeScans++;
      final lines = (await index.readAsString())
          .split('\n')
          .where((l) => l.trim().isNotEmpty)
          .toList();
      counters.indexEntriesRead += lines.length;
      final out = [
        for (final line in lines)
          if (!conversationIds.contains(_tryDecode(line)?['id'])) line,
      ];
      if (out.length == lines.length) return;
      await beforeCommit?.call(index);
      final text = out.isEmpty ? '' : '${out.join('\n')}\n';
      if (await _replaceUnlessChanged(index, text, before)) {
        counters.indexWrites++;
        return;
      }
    }
    _log.warning('${index.path} kept changing; its old entries stay for now');
  }

  /// Stages [contents] beside [index] and renames it over; false, with nothing
  /// written, when [index] no longer matches [before].
  Future<bool> _replaceUnlessChanged(
    File index,
    String contents,
    FileStat before,
  ) async {
    final staged = File('${index.path}.$pid.tmp');
    try {
      await staged.writeAsString(contents, flush: true);
      final now = await index.stat();
      if (now.size != before.size || now.modified != before.modified) {
        return false;
      }
      await staged.rename(index.path);
      return true;
    } finally {
      try {
        await staged.delete();
      } on FileSystemException {
        // Renamed away, which is the usual case.
      }
    }
  }

  Map<String, dynamic>? _tryDecode(String line) {
    try {
      final decoded = jsonDecode(line);
      return decoded is Map<String, dynamic> ? decoded : null;
    } on FormatException {
      return null;
    }
  }
}
