import 'package:agent_cli/descriptors.dart';
import 'package:agent_cli/discovery.dart' show AgentInstallation;
import 'package:agent_cli/process.dart' show EnvironmentPath;
import 'package:agent_cli/read.dart' show ImportedSession;
import 'package:karmashala_agent_reporting/hooks.dart';
import 'package:karmashala_core/util.dart';
import 'package:karmashala_host/src/attention/watched_sessions.dart';
import 'package:karmashala_session/launch.dart';
import 'package:karmashala_session/session.dart';
import 'package:test/test.dart';

final _now = DateTime.utc(2026, 12, 31, 12);

class _Clock implements Clock {
  @override
  DateTime nowUtc() => _now;
}

class _Rows implements WatchedRows {
  final held = <String, Session>{};
  int sessionReads = 0;
  int importedReads = 0;

  @override
  List<Session> sessions() {
    sessionReads++;
    return held.values.toList();
  }

  @override
  Session? session(String id) => held[id];

  @override
  List<ImportedSession> imported() {
    importedReads++;
    return const [];
  }

  @override
  List<AgentInstallation> installations() => [
    AgentInstallation(
      id: 'a1',
      agentId: AgentIds.claudeCode,
      executable: const EnvironmentPath(
        environmentId: 'local',
        path: '/bin/claude',
      ),
      createdAt: _now,
    ),
  ];
}

/// What the watch set reads of the store when a row moves: every session
/// write came with a read of every session and every imported record.
void main() {
  late _Rows rows;
  late WatchedSessions watched;

  Session row(
    String id, {
    String title = 'A',
    String? conversation,
    SessionStatus status = SessionStatus.running,
  }) => Session(
    id: id,
    repositoryId: 'r1',
    agentInstallationId: 'a1',
    title: title,
    useWorktree: false,
    status: status,
    externalSessionId: conversation,
    surface: SessionSurface.pane,
    createdAt: _now,
  );

  setUp(() {
    rows = _Rows();
    rows.held['s1'] = row('s1');
    rows.held['s2'] = row('s2');
    watched = WatchedSessions(
      rows: rows,
      hookReports: AgentHookReports(),
      clock: _Clock(),
      isRunningOnHost: (_) => true,
    )..load();
  });

  Map<String, String> labels() => {
    for (final session in watched.load()) session.openId: session.label,
  };

  test('a session that moved is read alone', () {
    rows.held['s1'] = row('s1', title: 'Renamed');
    watched.sessionMoved('s1');
    expect(labels(), {'s1': 'Renamed', 's2': 'A'});
    expect(rows.sessionReads, 1);
    expect(rows.importedReads, 1);
  });

  test('a new session is watched and a removed one is not', () {
    rows.held['s3'] = row('s3', title: 'New');
    rows.held.remove('s2');
    watched
      ..sessionMoved('s3')
      ..sessionMoved('s2');
    expect(labels(), {'s1': 'A', 's3': 'New'});
    expect(rows.sessionReads, 1);
  });

  test('a session that took a conversation may supersede imported history', () {
    rows.held['s1'] = row('s1', conversation: 'conv-1');
    watched.sessionMoved('s1');
    expect(labels().keys, ['s1', 's2']);
    expect(rows.sessionReads, 1);
    expect(rows.importedReads, 2);
  });

  test('a write that names no one session reads everything again', () {
    watched.invalidate();
    labels();
    expect(rows.sessionReads, 2);
    expect(rows.importedReads, 2);
  });
}
