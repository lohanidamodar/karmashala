import 'dart:io';

import 'package:path/path.dart' as p;

import './antigravity_acp_session_list.dart';
import './antigravity_store_reader.dart';
import '../domain/agent_ids.dart';
import '../../environments/environment_path.dart';
import '../../cli_detection/domain/detected_session.dart';
import '../adapter/store_server_launch.dart';
import '../../cli_detection/data/store_scan_slots.dart';
import '../../cli_detection/data/store_session_reader.dart';

/// Reads Antigravity conversations from a `.gemini/antigravity-cli` store into
/// the shape the rest of detection speaks.
///
/// The same `read(home, environmentId)` shape as `ClaudeStoreReader` and
/// `CodexStoreReader`, so `CliDetectionService` treats all three alike. The
/// work of opening the store belongs to `AntigravityStoreReader`
/// (`features/agents/data/`), which is where the file formats are documented;
/// this is only the mapping.
class AntigravityStoreSessions implements StoreSessionReader {
  const AntigravityStoreSessions({
    // Step counts open one SQLite file per conversation and nothing in
    // detection shows them, so the sweep stays a directory listing plus two
    // small files.
    this.reader = const AntigravityStoreReader(countSteps: false),
    this.acpList,
  });

  final AntigravityStoreReader reader;

  /// agy's own `session/list` over ACP, asked first when [read] is handed a
  /// launch that can list (`StoreServerLaunch.acpListing`); null reads the
  /// store only.
  final AntigravityAcpSessionList? acpList;

  /// [directories] and [slots] are ignored: this store is one directory
  /// listing plus two small files, so there is nothing to narrow and nothing
  /// that fans out. [storeServer], when it can list over ACP, is asked first
  /// ([AntigravityAcpSessionList]); the store is read only when it cannot
  /// answer — a read-only fallback.
  @override
  Future<List<DetectedSession>> read(
    String storeHome,
    String environmentId, {
    Set<String>? directories,
    StoreScanSlots? slots,
    StoreServerLaunch? storeServer,
  }) async {
    final list = acpList;
    if (list != null &&
        storeServer != null &&
        storeServer.environmentId == environmentId &&
        storeServer.acpListing != null) {
      final listed = await list.list(storeServer);
      if (listed != null) {
        return [
          for (final session in listed)
            DetectedSession(
              cli: AgentIds.antigravity,
              sessionId: session.sessionId,
              cwd: EnvironmentPath(
                environmentId: environmentId,
                path: session.cwd,
              ),
              // Where its record is, by id — a stat, nothing opened.
              filePath: await _recordOf(storeHome, session.sessionId),
              storeHome: storeHome,
              // agy's generated title is a summary, not a name a person
              // gave it, so it is the preview and never the title.
              preview: session.title ?? '',
              modifiedAt: session.updatedAt,
            ),
        ];
      }
    }
    final conversations = await reader.read(storeHome);
    return [
      for (final conversation in conversations)
        // **A conversation the store places nowhere is left out.**
        // `cache/last_conversations.json` holds one entry per *directory*, so
        // a conversation in a directory that has since been used again has no
        // workspace at all (`AntigravityConversation.workspace`). Every reader
        // of a `DetectedSession` groups it by its `cwd`, so inventing one would
        // file the conversation under a repository it never ran in — the exact
        // failure the design note refuses for
        // attribution, for the same reason.
        if (conversation.workspace case final workspace?)
          DetectedSession(
            cli: AgentIds.antigravity,
            sessionId: conversation.id,
            cwd: EnvironmentPath(environmentId: environmentId, path: workspace),
            // The conversation's own file. Named because it is what identity
            // is read from and what a delete would remove — **not** because it
            // can be shown: its message columns are protobuf in an unpublished
            // schema, which is why no chat view is built for this agent
            // and `readCliTranscript` returns nothing for it.
            filePath: conversation.filePath,
            storeHome: conversation.storeHome,
            // What `/rename` wrote, and nothing else. Deliberately not
            // `displayTitle`, which falls back to the CLI's own generated
            // preview: a preview is a summary of the first message, not a name
            // the user chose, and `SessionTitleSyncService` writes this field
            // into session rows.
            title: conversation.title,
            preview: conversation.preview,
            modifiedAt: conversation.modifiedAt,
          ),
    ];
  }

  /// The conversation's `.db`, or its `.pb` where only that exists, under
  /// [storeHome]; the `.db` path when neither is there yet.
  static Future<String> _recordOf(String storeHome, String id) async {
    final db = p.join(storeHome, 'conversations', '$id.db');
    if (await File(db).exists()) return db;
    final pb = p.join(storeHome, 'conversations', '$id.pb');
    return await File(pb).exists() ? pb : db;
  }
}
