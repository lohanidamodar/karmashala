import 'dart:async';
import 'dart:convert';

import 'package:agent_cli/descriptors.dart';
import 'package:karmashala_session/session.dart';

/// The setting, in the person's settings JSON (`settings.v1`): minutes an
/// agent may sit idle before the server puts it to sleep. Absent, zero or
/// less is off — the default.
const String kIdleAgentSleepMinutesKey = 'idleAgentSleepMinutes';

/// How often the idle sleep looks.
const Duration kIdleAgentSleepTick = Duration(minutes: 1);

/// The idle sleep's wait, from the person's settings JSON [raw]; null is off.
Duration? idleAgentSleepAfter(String? raw) {
  if (raw == null) return null;
  try {
    final json = jsonDecode(raw);
    if (json is! Map) return null;
    final minutes = json[kIdleAgentSleepMinutesKey];
    if (minutes is! int || minutes <= 0) return null;
    return Duration(minutes: minutes);
  } on FormatException {
    return null;
  }
}

/// **Idle agents put to sleep to free their memory** — the opt-in the
/// person sets in minutes (owner, 2026-12-01). An idle agent process holds
/// 350–550 MB however long it waits (measured: about 7 GB across fifteen on
/// the owner's machine); asleep, it holds nothing, and its conversation stays
/// with the agent for the next message to resume ([Session.asleepAt]).
///
/// Never put to sleep, because work or a person would be lost or surprised:
/// a session whose agent has not named a conversation (a resume would start a
/// new one), the bot (it has its own stop), one with messages waiting for it
/// ([busy]), one [keepAwake] says to keep (live children reporting to it),
/// and any whose agent is not plainly idle at its prompt — working, running
/// background work, asking, or unread. The wait starts over at every screen
/// change or keystroke ([lastActivityOf]) and at every turn.
class IdleAgentSleep {
  IdleAgentSleep({
    required this.runningHere,
    required this.reportOf,
    required this.rowOf,
    required this.lastActivityOf,
    required this.busy,
    required this.keepAwake,
    required this.after,
    required this.sleep,
    DateTime Function()? now,
    this.log,
    this.interval = kIdleAgentSleepTick,
  }) : _now = now ?? (() => DateTime.now().toUtc());

  /// The rows whose agent this server runs now: its PTYs and ACP runtimes.
  final Iterable<String> Function() runningHere;
  final AgentStatusReport? Function(String sessionId) reportOf;
  final Session? Function(String sessionId) rowOf;

  /// The last screen change or keystroke in the row's agent, when known.
  final DateTime? Function(String sessionId) lastActivityOf;
  final bool Function(String sessionId) busy;
  final bool Function(String sessionId) keepAwake;

  /// The person's wait, read each look; null is off.
  final Duration? Function() after;

  /// Marks the row asleep and stops its agent.
  final Future<void> Function(String sessionId) sleep;
  final void Function(String message)? log;
  final Duration interval;
  final DateTime Function() _now;

  /// When each running row was last seen not idle — or first seen at all.
  final _idleSince = <String, DateTime>{};
  final _sleeping = <String>{};
  Timer? _timer;

  void start() {
    _timer ??= Timer.periodic(interval, (_) => unawaited(tick()));
  }

  void close() {
    _timer?.cancel();
    _timer = null;
  }

  /// One look; public so a test steps it.
  Future<void> tick() async {
    final wait = after();
    final now = _now();
    final running = runningHere().toSet();
    _idleSince.removeWhere((id, _) => !running.contains(id));
    _sleeping.removeWhere((id) => !running.contains(id));
    if (wait == null) {
      _idleSince.clear();
      return;
    }
    for (final id in running) {
      if (_sleeping.contains(id)) continue;
      if (!_idle(id)) {
        _idleSince[id] = now;
        continue;
      }
      final since = _idleSince.putIfAbsent(id, () => now);
      final active = lastActivityOf(id);
      final quietFrom = active != null && active.isAfter(since)
          ? active
          : since;
      if (now.difference(quietFrom) < wait) continue;
      _sleeping.add(id);
      try {
        await sleep(id);
        log?.call(
          'idle sleep: $id idle since ${quietFrom.toIso8601String()}; '
          'its agent is asleep until its next message',
        );
      } on Object catch (error) {
        _sleeping.remove(id);
        log?.call('idle sleep: $id could not be put to sleep: $error');
      }
    }
  }

  bool _idle(String id) {
    final row = rowOf(id);
    if (row == null || row.isBot || row.isArchived) return false;
    final conversation = row.externalSessionId;
    if (conversation == null || conversation.isEmpty) return false;
    if (busy(id) || keepAwake(id)) return false;
    final report = reportOf(id);
    return report != null &&
        report.status == AgentActivityStatus.idle &&
        report.inFlight.isEmpty &&
        !report.hasOpenPrompt &&
        !report.hasOpenQuestion;
  }
}
