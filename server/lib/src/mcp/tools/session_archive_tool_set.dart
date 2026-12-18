import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_session/session.dart';
import 'package:karmashala_session_engine/store.dart' show SessionDao;

import 'server_tool_context.dart';
import 'server_tool_set.dart';
import 'session_liveness.dart';

/// `session_archive` and `session_unarchive`: an agent hides the sessions it
/// spawned once their work is done — only its own descendants, only once
/// they have ended. Archiving hides; the transcript and worktree stay.
/// `session_delete` removes such a session for good.
class SessionArchiveToolSet extends ServerToolSet {
  SessionArchiveToolSet(
    this._context, {
    SessionLiveness liveness = SessionLiveness.rowsOnly,
  }) : _sessions = SessionDao(_context.database),
       _liveness = liveness;

  final ServerToolContext _context;
  final SessionDao _sessions;
  final SessionLiveness _liveness;

  @override
  List<Map<String, Object?>> get schemas => sessionArchiveToolSchemas;

  @override
  Future<Object?>? call(
    String tool,
    Map<String, dynamic> arguments,
    String? callerSessionId,
  ) => switch (tool) {
    'session_archive' => runTool(
      () => _act(arguments, callerSessionId, archive: true),
    ),
    'session_unarchive' => runTool(
      () => _act(arguments, callerSessionId, archive: false),
    ),
    'session_delete' => runTool(() => _delete(arguments, callerSessionId)),
    _ => null,
  };

  /// The sub-session [arguments] name, refused unless it is the caller's own
  /// descendant; [act] is the verb a refusal says.
  Session _ownSubSession(
    Map<String, dynamic> arguments,
    String? caller,
    String act,
  ) {
    final named = (arguments['sessionId'] as String?)?.trim() ?? '';
    if (named.isEmpty) {
      throw ArgumentError(
        'sessionId is required: name the sub-session, never yourself.',
      );
    }
    if (caller == null || caller.isEmpty) {
      throw StateError(
        'Only a session can $act the sessions it started, and this caller '
        'is not running inside one. Nothing was done.',
      );
    }
    final target =
        _sessions.getById(named) ??
        (throw StateError('No session with id $named. Nothing was done.'));
    if (!_descendsFrom(target, caller)) {
      throw StateError(
        '"${target.title}" ($named) is not one you started — neither your '
        'child nor one of its descendants — so it is not yours to $act. '
        'Nothing was done.',
      );
    }
    return target;
  }

  /// Deletes the row as the app's delete does: by the schema's cascades its
  /// events, links, recap and relays go with it. The agent's own transcript
  /// files are left, as the app leaves them unless the person asks.
  Object? _delete(Map<String, dynamic> arguments, String? caller) {
    final target = _ownSubSession(arguments, caller, 'delete');
    final named = target.id;
    if (!target.status.isEnded || _liveness.isLive(target)) {
      throw StateError(
        '"${target.title}" ($named) has not ended, and only a session that '
        'has can be deleted. End it first (session_end), then ask again. '
        'Nothing was done.',
      );
    }
    final children = _sessions.childrenOf(named);
    if (children.isNotEmpty) {
      throw StateError(
        '"${target.title}" ($named) has sub-sessions of its own: '
        '${children.map((s) => '"${s.title}" (${s.id})').join(', ')}. Delete '
        'them first, so none is left without a parent. Nothing was done.',
      );
    }
    _context.write(SessionDelete(named));
    return <String, Object?>{'sessionId': named, 'deleted': true};
  }

  Object? _act(
    Map<String, dynamic> arguments,
    String? caller, {
    required bool archive,
  }) {
    final target = _ownSubSession(
      arguments,
      caller,
      archive ? 'archive' : 'unarchive',
    );
    final named = target.id;
    final answer = _context.write(
      archive ? SessionsArchive([named]) : SessionsUnarchive([named]),
    );
    if (answer.live.any((s) => s.id == named)) {
      throw StateError(
        '"${target.title}" ($named) is still running, and only a session '
        'that has ended can be archived. End it first (session_end), or wait '
        'for it to finish. Nothing was done.',
      );
    }
    return <String, Object?>{
      'sessionId': named,
      archive ? 'archived' : 'unarchived': answer.changed,
      if (archive)
        'leftLive': [
          for (final s in answer.live) {'sessionId': s.id, 'title': s.title},
        ],
    };
  }

  /// Whether [row] is a child of [ancestor], or a child of one of its
  /// descendants.
  bool _descendsFrom(Session row, String ancestor) {
    final seen = <String>{row.id};
    var parent = row.parentSessionId;
    while (parent != null && seen.add(parent)) {
      if (parent == ancestor) return true;
      parent = _sessions.getById(parent)?.parentSessionId;
    }
    return false;
  }
}

const List<Map<String, Object?>> sessionArchiveToolSchemas = [
  {
    'name': 'session_archive',
    'description':
        'Archive a session you started — your child or one of its '
        'descendants — once it has ended: it leaves every session list, and '
        'its inbox items retire. Its ended descendants are archived with it; '
        'live ones are left and named. The transcript, files and worktree '
        'all stay, and session_unarchive restores it. Refused for a session '
        'that is not yours or is still running. Archive a child once its work '
        'is merged or handed back.',
    'inputSchema': {
      'type': 'object',
      'properties': {
        'sessionId': {
          'type': 'string',
          'description': 'The sub-session to archive. Never defaults to you.',
        },
      },
      'required': ['sessionId'],
    },
    'outputSchema': {
      'type': 'object',
      'properties': {
        'sessionId': {'type': 'string'},
        'archived': {
          'type': 'array',
          'items': {'type': 'string'},
        },
        'leftLive': {
          'type': 'array',
          'items': {
            'type': 'object',
            'properties': {
              'sessionId': {'type': 'string'},
              'title': {'type': 'string'},
            },
          },
        },
      },
      'required': ['sessionId', 'archived', 'leftLive'],
    },
  },
  {
    'name': 'session_unarchive',
    'description':
        'Restore a session you archived with session_archive — your child or '
        'one of its descendants — and its archived descendants, to the '
        'session lists. Refused for a session that is not yours.',
    'inputSchema': {
      'type': 'object',
      'properties': {
        'sessionId': {
          'type': 'string',
          'description': 'The sub-session to restore. Never defaults to you.',
        },
      },
      'required': ['sessionId'],
    },
    'outputSchema': {
      'type': 'object',
      'properties': {
        'sessionId': {'type': 'string'},
        'unarchived': {
          'type': 'array',
          'items': {'type': 'string'},
        },
      },
      'required': ['sessionId', 'unarchived'],
    },
  },
  {
    'name': 'session_delete',
    'description':
        'Permanently delete a session you started — your child or one of its '
        'descendants — once it has ended: its row, transcript events, links '
        'and recap leave Karmashala for good. There is no undo; to only hide '
        'it, use session_archive. Its worktree and branch stay (worktree_remove '
        'takes a worktree away), and so do the agent\'s own transcript files. '
        'Refused for a session that is not yours, one that has not ended (end '
        'it first with session_end), and one with sub-sessions of its own '
        '(delete those first).',
    'inputSchema': {
      'type': 'object',
      'properties': {
        'sessionId': {
          'type': 'string',
          'description': 'The sub-session to delete. Never defaults to you.',
        },
      },
      'required': ['sessionId'],
    },
    'outputSchema': {
      'type': 'object',
      'properties': {
        'sessionId': {'type': 'string'},
        'deleted': {'type': 'boolean'},
      },
      'required': ['sessionId', 'deleted'],
    },
  },
];
