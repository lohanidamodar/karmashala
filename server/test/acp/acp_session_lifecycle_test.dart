import 'dart:io';

import 'package:agent_cli/descriptors.dart'
    show AcpLaunchSpec, AcpSessionLifecycle, antigravityAcpDescriptor;
import 'package:karmashala_acp/karmashala_acp.dart'
    show AcpMethods, AgentInfo, AgentMessageChunk, ContentBlock;
import 'package:karmashala_acp/testing.dart';
import 'package:karmashala_store/database.dart';
import 'package:test/test.dart';

import 'acp_fixture.dart';

/// **Supported ACP over an agent's private files**: an agent whose release is
/// trusted for it (`AcpLaunchSpec.sessionLifecycle`, agy acp from 1.5.15) is
/// reopened with `session/resume` — no replay of what the server already
/// holds — and told `session/close` when Karmashala ends it, each only when
/// advertised. Every other agent keeps `session/load` and is never closed.
void main() {
  late AppDatabase database;
  late Directory temp;
  late RecordingHost host;

  const trusted = AcpLaunchSpec(
    sessionLifecycle: AcpSessionLifecycle(since: '1.5.15', evidence: 'test'),
  );

  setUp(() {
    database = AppDatabase.memory();
    database.execute('PRAGMA foreign_keys = OFF;');
    temp = Directory.systemTemp.createTempSync('acp_lifecycle_test');
    host = RecordingHost();
  });

  tearDown(() {
    database.close();
    temp.deleteSync(recursive: true);
  });

  FakeAcpAgent agy({String version = '1.5.21', bool resume = true}) =>
      FakeAcpAgent(
        agentInfo: AgentInfo(name: 'Antigravity ACP Server', version: version),
        supportsResume: resume,
        supportsClose: true,
        supportsList: true,
        loadReplay: const [AgentMessageChunk(ContentBlock.text('old words'))],
      );

  test('Antigravity (ACP) declares the lifecycle from 1.5.15', () {
    final lifecycle = antigravityAcpDescriptor.acp!.sessionLifecycle!;
    expect(lifecycle.since, '1.5.15');
    expect(lifecycle.supportedBy('1.5.21'), isTrue);
    expect(lifecycle.supportedBy('1.5.14'), isFalse);
    expect(lifecycle.supportedBy(null), isFalse);
  });

  test('a trusted agent that advertises resume is reopened with '
      'session/resume, not load, and closed when Karmashala ends it', () async {
    final process = FakeAcpProcess(agy());
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: temp.path,
      host: host,
      spec: trusted,
      resumeSessionId: 'earlier-session',
    );
    final outcome = await runtime.start();
    expect(outcome.resumed, isTrue);
    expect(outcome.agentSessionId, 'earlier-session');
    expect(
      process.agent.resumeSessionParams.single['sessionId'],
      'earlier-session',
    );
    expect(process.agent.loadSessionParams, isEmpty);
    expect(process.agent.newSessionParams, isEmpty);

    await runtime.stop();
    expect(process.agent.closedSessions, ['earlier-session']);
    expect(
      process.agent.receivedMethods,
      containsAllInOrder([AcpMethods.sessionResume, AcpMethods.sessionClose]),
    );
  });

  test('a release older than the trusted one keeps session/load, is never '
      'closed, and the log says why', () async {
    final process = FakeAcpProcess(agy(version: '1.5.14'));
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: temp.path,
      host: host,
      spec: trusted,
      resumeSessionId: 'earlier-session',
    );
    final outcome = await runtime.start();
    expect(outcome.resumed, isTrue);
    expect(process.agent.resumeSessionParams, isEmpty);
    expect(
      process.agent.loadSessionParams.single['sessionId'],
      'earlier-session',
    );
    expect(host.logged, contains(contains('1.5.14 is older than 1.5.15')));
    await runtime.stop();
    expect(process.agent.closedSessions, isEmpty);
  });

  test('a trusted agent that does not advertise resume is loaded', () async {
    final process = FakeAcpProcess(agy(resume: false));
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: temp.path,
      host: host,
      spec: trusted,
      resumeSessionId: 'earlier-session',
    );
    await runtime.start();
    expect(process.agent.loadSessionParams, hasLength(1));
    expect(process.agent.resumeSessionParams, isEmpty);
    await runtime.stop();
  });

  test('an agent with no lifecycle declared is unchanged: load, no close, '
      'whatever it advertises', () async {
    final process = FakeAcpProcess(agy());
    final runtime = runtimeOver(
      process,
      database: database,
      workingDirectory: temp.path,
      host: host,
      resumeSessionId: 'earlier-session',
    );
    await runtime.start();
    expect(process.agent.loadSessionParams, hasLength(1));
    expect(process.agent.resumeSessionParams, isEmpty);
    await runtime.stop();
    expect(process.agent.closedSessions, isEmpty);
  });
}
