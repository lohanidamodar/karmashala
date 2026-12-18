import 'dart:async';

import 'package:karmashala_session/session.dart';

import '../domain/lifecycle_status.dart';
import '../domain/session_facts.dart';
import '../domain/session_reads.dart';

/// One status the recorder wrote.
class SessionLifecycleChange {
  const SessionLifecycleChange({
    required this.sessionId,
    required this.from,
    required this.to,
    this.facts,
  });

  final String sessionId;
  final SessionStatus from;
  final SessionStatus to;

  /// What the host said; null when no host knows the session.
  final SessionFacts? facts;

  @override
  String toString() =>
      'SessionLifecycleChange($sessionId, ${from.name} -> ${to.name})';
}

/// What to record for [Session] instead of `unknown`, from [SessionFacts] —
/// null when no host holds the session — or `unknown` to keep it.
typedef UnknownResolver =
    SessionStatus Function(Session row, SessionFacts? facts);

/// Applies host facts to session rows: the only writer of lifecycle status for
/// a hosted session.
///
/// Precedence, so a status is never replaced by a less-informed one:
/// - an archived row, or one that does not exist, is never touched;
/// - a fact observed before the last one applied for that host session is
///   stale and ignored;
/// - `running` is already said by `running` or `idle` (idle is the
///   conversation's word for a live process);
/// - `unknown` never replaces an ending: an exit nobody saw does not undo
///   `completed`, `failed` or `cancelled`;
/// - `cancelled` is kept against a later exit: the request is why it ended;
/// - otherwise, and always for `running`, the fact wins.
///
/// `unknown` is what a host's silence derives to; [resolveUnknown] may say
/// what it means instead for a row — an agent the server runs outright has
/// no process anybody could still be running out of sight, so its end with
/// no code is an end, clean or failed by its reason. The resolver answers
/// `unknown` to leave the rule as it is.
class SessionLifecycleRecorder {
  SessionLifecycleRecorder(this._sessions, {this._resolveUnknown});

  final SessionStatusStore _sessions;
  final UnknownResolver? _resolveUnknown;
  final Map<String, DateTime> _lastObserved = {};
  final StreamController<SessionLifecycleChange> _changes =
      StreamController.broadcast(sync: true);

  /// Every status written, as it is written.
  Stream<SessionLifecycleChange> get changes => _changes.stream;

  /// Records [facts] against the row [sessionIdOf] names. Returns what changed,
  /// or null when nothing was written.
  SessionLifecycleChange? apply(
    SessionFacts facts, {
    required String? Function(String hostSessionId) sessionIdOf,
  }) {
    final sessionId = sessionIdOf(facts.hostSessionId);
    if (sessionId == null) return null;
    final last = _lastObserved[facts.hostSessionId];
    if (last != null && facts.observedAt.isBefore(last)) return null;
    final row = _sessions.getById(sessionId);
    if (row == null) return null;
    _lastObserved[facts.hostSessionId] = facts.observedAt;
    return _record(row, _derived(row, facts), facts);
  }

  /// Records a lifecycle event; see [apply].
  SessionLifecycleChange? applyEvent(
    SessionLifecycleEvent event, {
    required String? Function(String hostSessionId) sessionIdOf,
  }) => apply(event.facts, sessionIdOf: sessionIdOf);

  /// Records a host's watch snapshot. Says nothing about sessions it omits:
  /// another host may run them.
  List<SessionLifecycleChange> applySnapshot(
    Iterable<SessionFacts> snapshot, {
    required String? Function(String hostSessionId) sessionIdOf,
  }) => [for (final facts in snapshot) ?apply(facts, sessionIdOf: sessionIdOf)];

  /// Records that no host knows [sessionId]: a row still claiming to run is
  /// now `unknown`; an ending stays.
  SessionLifecycleChange? recordUnseen(String sessionId) {
    final row = _sessions.getById(sessionId);
    if (row == null) return null;
    return _record(row, _derived(row, null), null);
  }

  /// Records what the agent's own hooks said of a row no host runs: [status]
  /// is `running` or an ending. An ended or archived row is never revived.
  SessionLifecycleChange? recordReported(
    String sessionId,
    SessionStatus status,
  ) {
    final row = _sessions.getById(sessionId);
    if (row == null || row.status.isEnded) return null;
    return _record(row, status, null);
  }

  Future<void> dispose() => _changes.close();

  /// What [facts] say of [row], with `unknown` put to the resolver.
  SessionStatus _derived(Session row, SessionFacts? facts) {
    final derived = lifecycleStatusFrom(facts);
    // Put to sleep by the server: a clean end, never a person's cancel —
    // which would cancel the very message that wakes it.
    if (row.isAsleep && derived != SessionStatus.running) {
      return SessionStatus.completed;
    }
    if (derived != SessionStatus.unknown) return derived;
    return _resolveUnknown?.call(row, facts) ?? derived;
  }

  SessionLifecycleChange? _record(
    Session row,
    SessionStatus derived,
    SessionFacts? facts,
  ) {
    if (row.isArchived) return null;
    final current = row.status;
    if (!_replaces(derived, current)) return null;
    _sessions.updateStatus(row.id, derived);
    final change = SessionLifecycleChange(
      sessionId: row.id,
      from: current,
      to: derived,
      facts: facts,
    );
    _changes.add(change);
    return change;
  }

  static bool _replaces(SessionStatus derived, SessionStatus current) {
    if (derived == current) return false;
    if (derived == SessionStatus.running) return !current.claimsLive;
    if (current == SessionStatus.cancelled) return false;
    if (derived == SessionStatus.unknown) return !current.isEnded;
    return true;
  }
}
