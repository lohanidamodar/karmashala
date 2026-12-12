import 'dart:async';

import 'package:agent_cli/descriptors.dart' show AgentActivityStatus;
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart'
    show SessionStatusEntry;
import 'package:karmashala_session/resume.dart' show agentEvidenceAt;

/// **When each session's agent was last seen active, kept on its row**
/// (`Session.lastActiveAt`) — the status watch holds only the sessions worth
/// watching now, so once a session stopped, went quiet or was archived the
/// lists had nothing to order it by but the day it was created (owner,
/// 2026-12-12: "I can't find the session if they were recently active but
/// archived or stopped after that").
///
/// Writes are rationed: a working agent's evidence moves every few seconds, and
/// every row write reaches every client. One write per [every] while it works,
/// one the moment it stops working, and one when it leaves the watch.
class SessionActivityRecorder {
  SessionActivityRecorder({
    required Stream<SessionStatusEntry> statusChanges,
    required Stream<String> removals,
    required this.record,
    required this.announce,
    this.every = const Duration(minutes: 1),
  }) {
    _subscriptions = [
      statusChanges.listen(observe),
      removals.listen(left),
    ];
  }

  /// Writes [String]'s time to its row; whether the row moved.
  final bool Function(String sessionId, DateTime at) record;

  /// Tells the clients the rows that moved.
  final void Function(List<String> sessionIds) announce;

  /// The least time between two writes for one working session.
  final Duration every;

  late final List<StreamSubscription<Object?>> _subscriptions;

  /// The newest evidence not yet written, by row.
  final _pending = <String, DateTime>{};

  /// What was last written, by row.
  final _written = <String, DateTime>{};

  /// What each row's agent was last doing.
  final _status = <String, AgentActivityStatus>{};

  /// One status move. Imported conversations are dated by their own store
  /// file; only a native row has a column to keep.
  void observe(SessionStatusEntry entry) {
    if (entry.session.imported) return;
    final at = agentEvidenceAt(entry.report);
    if (at == null) return;
    final id = entry.openId;
    final was = _status[id];
    final now = entry.report.status;
    _status[id] = now;
    final pending = _pending[id];
    if (pending == null || at.isAfter(pending)) _pending[id] = at;
    final written = _written[id];
    final stoppedWorking =
        was == AgentActivityStatus.working && now != AgentActivityStatus.working;
    if (written == null ||
        stoppedWorking ||
        _pending[id]!.difference(written) >= every) {
      _flush([id]);
    }
  }

  /// [sessionId] left the watch: its last reading is the one to keep.
  void left(String sessionId) {
    _status.remove(sessionId);
    _flush([sessionId]);
    _written.remove(sessionId);
  }

  void _flush(Iterable<String> ids) {
    final moved = <String>[];
    for (final id in ids.toList()) {
      final at = _pending.remove(id);
      if (at == null) continue;
      _written[id] = at;
      if (record(id, at)) moved.add(id);
    }
    if (moved.isNotEmpty) announce(moved);
  }

  /// Writes what is still pending and stops listening.
  Future<void> close() async {
    _flush(_pending.keys);
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
  }
}
