import 'dart:async';

import 'package:agent_cli/descriptors.dart';
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart'
    show SessionStatusEntry;
import 'package:karmashala_host/src/sessions/session_activity_recorder.dart';
import 'package:karmashala_notifications/watched.dart';
import 'package:test/test.dart';

/// When each session was last active is written to its row — rationed, since
/// every write reaches every client — so the lists can order a session by it
/// once it has stopped or been archived (owner, 2026-12-12).
void main() {
  final t0 = DateTime.utc(2026, 12, 12, 9);
  late StreamController<SessionStatusEntry> statuses;
  late StreamController<String> removals;
  late Map<String, DateTime> rows;
  late List<List<String>> announced;
  late SessionActivityRecorder recorder;

  setUp(() {
    statuses = StreamController<SessionStatusEntry>(sync: true);
    removals = StreamController<String>(sync: true);
    rows = {};
    announced = [];
    recorder = SessionActivityRecorder(
      statusChanges: statuses.stream,
      removals: removals.stream,
      record: (id, at) {
        final known = rows[id];
        if (known != null && !at.isAfter(known)) return false;
        rows[id] = at;
        return true;
      },
      announce: announced.add,
    );
  });

  SessionStatusEntry entry(
    AgentActivityStatus status,
    DateTime at, {
    String id = 's1',
    bool imported = false,
    AgentStatusSource source = AgentStatusSource.hook,
  }) => SessionStatusEntry(
    session: WatchedSession(
      key: AgentSessionKey('claude-code', 'conv-$id'),
      label: id,
      openId: id,
      imported: imported,
    ),
    report: AgentStatusReport(
      agentId: 'claude-code',
      sessionId: 'conv-$id',
      status: status,
      source: source,
      observedAt: at,
    ),
  );

  test('the first reading is written at once', () {
    statuses.add(entry(AgentActivityStatus.working, t0));
    expect(rows['s1'], t0);
    expect(announced, [
      ['s1'],
    ]);
  });

  test('a working agent is written once a minute, not on every move', () {
    statuses.add(entry(AgentActivityStatus.working, t0));
    for (var s = 5; s < 60; s += 5) {
      statuses.add(
        entry(AgentActivityStatus.working, t0.add(Duration(seconds: s))),
      );
    }
    expect(rows['s1'], t0, reason: 'nothing a minute newer yet');
    statuses.add(
      entry(AgentActivityStatus.working, t0.add(const Duration(minutes: 1))),
    );
    expect(rows['s1'], t0.add(const Duration(minutes: 1)));
    expect(announced, hasLength(2));
  });

  test('the turn ending is written at once', () {
    statuses.add(entry(AgentActivityStatus.working, t0));
    final done = t0.add(const Duration(seconds: 20));
    statuses.add(entry(AgentActivityStatus.idle, done));
    expect(rows['s1'], done);
  });

  test('leaving the watch writes the last reading held back', () {
    statuses.add(entry(AgentActivityStatus.working, t0));
    final last = t0.add(const Duration(seconds: 30));
    statuses.add(entry(AgentActivityStatus.working, last));
    expect(rows['s1'], t0);
    removals.add('s1');
    expect(rows['s1'], last);
  });

  test('closing writes what is still held back', () async {
    statuses.add(entry(AgentActivityStatus.working, t0));
    final last = t0.add(const Duration(seconds: 10));
    statuses.add(entry(AgentActivityStatus.working, last));
    await recorder.close();
    expect(rows['s1'], last);
  });

  test('an imported conversation, and a report about nothing, write '
      'nothing', () {
    statuses.add(entry(AgentActivityStatus.idle, t0, imported: true));
    statuses.add(
      entry(AgentActivityStatus.unknown, t0, source: AgentStatusSource.none),
    );
    expect(rows, isEmpty);
    expect(announced, isEmpty);
  });

  test('a row that did not move is not announced', () {
    rows['s1'] = t0.add(const Duration(hours: 1));
    statuses.add(entry(AgentActivityStatus.idle, t0));
    expect(announced, isEmpty);
  });
}
