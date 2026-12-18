import 'dart:convert';

import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_session/session.dart';
import 'package:karmashala_session_engine/store.dart' show SessionDao;
import 'package:karmashala_store/database.dart';

/// **`@ask:` grants**: a person mentioned a session in a message they sent
/// another, and the receiving session's agent may then message it with
/// `session_send`, past Operate Karmashala and tool access, and hears its
/// answers back (PROJECT.md §24).
///
/// Made only by [grant], which only `sessions.mentions.grant` calls — a
/// client's request, never an agent's tool — and kept whole under
/// [kMentionGrantsKey]. A grant counts while both sessions exist and neither
/// is archived; it is taken back by [revoke], and goes with either row.
/// Read on every call: the relay asks per `session_send`.
class SessionMentionGrants {
  SessionMentionGrants(this._db, {DateTime Function()? now})
    : _sessions = SessionDao(_db),
      _now = now ?? (() => DateTime.now().toUtc());

  final AppDatabase _db;
  final SessionDao _sessions;
  final DateTime Function() _now;

  /// Every grant whose sessions both still exist; one of a deleted row is
  /// dropped from the store as it is read.
  List<MentionGrant> all() {
    final stored = _read();
    final kept = [
      for (final grant in stored)
        if (_sessions.getById(grant.callerId) != null &&
            _sessions.getById(grant.targetId) != null)
          grant,
    ];
    if (kept.length != stored.length) _write(kept);
    return kept;
  }

  /// Whether [callerId]'s agent may message [targetId] by a person's
  /// mention, now.
  bool allows(String callerId, String targetId) {
    if (!_read().any((g) => g.callerId == callerId && g.targetId == targetId)) {
      return false;
    }
    final caller = _sessions.getById(callerId);
    final target = _sessions.getById(targetId);
    return caller != null &&
        target != null &&
        !caller.isArchived &&
        !target.isArchived;
  }

  /// Records that the person mentioned each of [targets] in a message to
  /// [callerId], and answers what its agent is to read ahead of that message.
  /// Refused, keeping nothing, when any of them cannot be named.
  String grant(String callerId, List<String> targets) {
    final caller = _sessions.getById(callerId);
    if (caller == null) {
      throw DataRefused.notFound('no session $callerId to mention to');
    }
    final ids = {for (final id in targets) id.trim()}..remove('');
    if (ids.isEmpty) {
      throw const DataRefused.invalid('an @ask: grant names a session');
    }
    final named = <Session>[];
    for (final id in ids) {
      if (id == callerId) {
        throw const DataRefused.invalid(
          'a session cannot be mentioned to itself',
        );
      }
      final target = _sessions.getById(id);
      if (target == null || target.isBot) {
        throw DataRefused.notFound('no session $id to mention');
      }
      named.add(target);
    }
    final at = _now();
    _write([
      for (final grant in _read())
        if (grant.callerId != callerId || !ids.contains(grant.targetId)) grant,
      for (final target in named)
        MentionGrant(callerId: callerId, targetId: target.id, grantedAt: at),
    ]);
    return mentionGrantNote(named);
  }

  /// Takes back [callerId]'s grant to [targetId]; false when there was none.
  bool revoke(String callerId, String targetId) {
    final stored = _read();
    final kept = [
      for (final grant in stored)
        if (grant.callerId != callerId || grant.targetId != targetId) grant,
    ];
    if (kept.length == stored.length) return false;
    _write(kept);
    return true;
  }

  List<MentionGrant> _read() {
    final stored = _db.readMetadata(kMentionGrantsKey);
    if (stored == null || stored.isEmpty) return const [];
    try {
      return [
        for (final item in jsonDecode(stored) as List)
          MentionGrant.fromJson((item as Map).cast<String, Object?>()),
      ];
    } on Object {
      // Unreadable is none: a grant is never guessed.
      return const [];
    }
  }

  void _write(List<MentionGrant> grants) => _db.writeMetadata(
    kMentionGrantsKey,
    jsonEncode([for (final grant in grants) grant.toJson()]),
  );
}

/// The line an agent reads ahead of a message whose person mentioned
/// [targets]: who they are, how to reach each, and that answers come back.
String mentionGrantNote(List<Session> targets) {
  final lines = [
    for (final target in targets)
      '- "${target.title}" — sessionId: ${target.id}',
  ];
  final one = targets.length == 1;
  return '(Karmashala: the person mentioned ${one ? 'this session' : 'these '
                'sessions'} with @ask:, so you may message ${one ? 'it' : 'each'} '
      'with session_send (sessionId as below), whatever tool access says. '
      'Nothing else about ${one ? 'it' : 'them'} is granted. Each answer to a '
      'message you send comes back to you here as a message when its turn '
      'ends, so there is no need to wait or poll.\n'
      '${lines.join('\n')})';
}
