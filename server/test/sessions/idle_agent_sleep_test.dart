import 'package:agent_cli/descriptors.dart';
import 'package:karmashala_host/src/sessions/idle_agent_sleep.dart';
import 'package:karmashala_session/session.dart';
import 'package:test/test.dart';

/// The opt-in idle sleep: an agent idle past the person's minutes is stopped
/// to free its memory, its conversation kept for the next message — and
/// nothing that could lose work or surprise anyone is ever put to sleep.
void main() {
  final t0 = DateTime.utc(2026, 12, 1, 12);
  late DateTime now;
  late Duration? after;
  late Map<String, AgentStatusReport> reports;
  late Map<String, Session> rows;
  late Map<String, DateTime> activity;
  late Set<String> busy;
  late Set<String> keepAwake;
  late List<String> slept;
  late IdleAgentSleep sleep;

  AgentStatusReport report(
    String id, {
    AgentActivityStatus status = AgentActivityStatus.idle,
    AgentWaitKind waiting = AgentWaitKind.input,
  }) => AgentStatusReport(
    agentId: AgentIds.claudeCode,
    sessionId: 'conv-$id',
    status: status,
    source: AgentStatusSource.hook,
    observedAt: t0,
    waiting: waiting,
  );

  Session row(String id, {String? conversation, String? role}) => Session(
    id: id,
    repositoryId: 'r1',
    agentInstallationId: 'a1',
    title: id,
    useWorktree: false,
    status: SessionStatus.running,
    createdAt: t0,
    externalSessionId: conversation ?? 'conv-$id',
    role: role,
  );

  void hold(String id, {Session? asRow}) {
    rows[id] = asRow ?? row(id);
    reports[id] = report(id);
    activity[id] = t0;
  }

  setUp(() {
    now = t0;
    after = const Duration(minutes: 30);
    reports = {};
    rows = {};
    activity = {};
    busy = {};
    keepAwake = {};
    slept = [];
    sleep = IdleAgentSleep(
      runningHere: () => rows.keys,
      reportOf: (id) => reports[id],
      rowOf: (id) => rows[id],
      lastActivityOf: (id) => activity[id],
      busy: busy.contains,
      keepAwake: keepAwake.contains,
      after: () => after,
      sleep: (id) async => slept.add(id),
      now: () => now,
    );
  });

  test('an agent idle past the minutes is put to sleep, once', () async {
    hold('s1');
    await sleep.tick();
    expect(slept, isEmpty, reason: 'first seen idle now');
    now = t0.add(const Duration(minutes: 29));
    await sleep.tick();
    expect(slept, isEmpty);
    now = t0.add(const Duration(minutes: 31));
    await sleep.tick();
    expect(slept, ['s1']);
    await sleep.tick();
    expect(slept, ['s1'], reason: 'not asked twice');
  });

  test('off by default: no minutes, nothing sleeps', () async {
    after = null;
    hold('s1');
    now = t0.add(const Duration(days: 1));
    await sleep.tick();
    await sleep.tick();
    expect(slept, isEmpty);
  });

  test('screen output or typing restarts the wait', () async {
    hold('s1');
    await sleep.tick();
    now = t0.add(const Duration(minutes: 20));
    activity['s1'] = now;
    now = t0.add(const Duration(minutes: 40));
    await sleep.tick();
    expect(slept, isEmpty, reason: 'active 20 minutes ago');
    now = t0.add(const Duration(minutes: 51));
    await sleep.tick();
    expect(slept, ['s1']);
  });

  test('a working turn, an open prompt or a question restarts it', () async {
    for (final (status, waiting) in [
      (AgentActivityStatus.working, AgentWaitKind.input),
      (AgentActivityStatus.awaitingApproval, AgentWaitKind.approval),
      (AgentActivityStatus.awaitingApproval, AgentWaitKind.question),
      (AgentActivityStatus.unknown, AgentWaitKind.input),
    ]) {
      slept.clear();
      now = t0;
      hold('s1');
      await sleep.tick();
      now = t0.add(const Duration(minutes: 20));
      reports['s1'] = report('s1', status: status, waiting: waiting);
      await sleep.tick();
      expect(slept, isEmpty, reason: '$status $waiting');
      now = t0.add(const Duration(minutes: 45));
      reports['s1'] = report('s1');
      await sleep.tick();
      expect(slept, isEmpty, reason: 'idle again only at minute 45');
      now = t0.add(const Duration(minutes: 76));
      await sleep.tick();
      expect(slept, ['s1'], reason: '$status $waiting');
      rows.clear();
      await sleep.tick();
    }
  });

  test('never one whose conversation could not be resumed, the bot, one '
      'with queued messages, or one kept awake', () async {
    hold('fresh', asRow: row('fresh', conversation: ''));
    hold('bot', asRow: row('bot', role: kSessionRoleBot));
    hold('queued');
    busy.add('queued');
    hold('parent');
    keepAwake.add('parent');
    hold('plain');
    await sleep.tick();
    now = t0.add(const Duration(hours: 5));
    await sleep.tick();
    expect(slept, ['plain']);
  });

  test('a session that stops running is forgotten, and starts its wait '
      'over when it runs again', () async {
    hold('s1');
    await sleep.tick();
    rows.remove('s1');
    now = t0.add(const Duration(minutes: 31));
    await sleep.tick();
    hold('s1');
    activity['s1'] = t0;
    await sleep.tick();
    expect(slept, isEmpty, reason: 'its idle wait began on its return');
  });

  test('a failed sleep is logged and tried again on a later tick', () async {
    final logged = <String>[];
    var fail = true;
    final failing = IdleAgentSleep(
      runningHere: () => rows.keys,
      reportOf: (id) => reports[id],
      rowOf: (id) => rows[id],
      lastActivityOf: (id) => activity[id],
      busy: busy.contains,
      keepAwake: keepAwake.contains,
      after: () => after,
      sleep: (id) async {
        if (fail) throw StateError('no');
        slept.add(id);
      },
      now: () => now,
      log: logged.add,
    );
    hold('s1');
    await failing.tick();
    now = t0.add(const Duration(minutes: 31));
    await failing.tick();
    expect(logged.single, contains('s1'));
    fail = false;
    await failing.tick();
    expect(slept, ['s1']);
  });

  test('the setting reads minutes from the settings JSON', () {
    expect(idleAgentSleepAfter(null), isNull);
    expect(idleAgentSleepAfter('{}'), isNull);
    expect(idleAgentSleepAfter('not json'), isNull);
    expect(idleAgentSleepAfter('{"idleAgentSleepMinutes": 0}'), isNull);
    expect(idleAgentSleepAfter('{"idleAgentSleepMinutes": -5}'), isNull);
    expect(
      idleAgentSleepAfter('{"idleAgentSleepMinutes": 60}'),
      const Duration(minutes: 60),
    );
  });
}
