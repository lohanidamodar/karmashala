@Tags(['cost'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:agent_cli/descriptors.dart';
import 'package:karmashala_host/karmashala_host.dart';
import 'package:karmashala_host/src/status/daemon_agent_status.dart';
import 'package:karmashala_session/session.dart';
import 'package:karmashala_session_engine/store.dart';
import 'package:karmashala_store/database.dart';
import 'package:test/test.dart';

/// **What the server pays for sessions that are open and doing nothing** —
/// the 1.2 s status tick over every held screen, and the memory each held
/// PTY session costs before and after it has printed a screenful.
///
/// Opt-in: `KARMASHALA_IDLE_BENCH=1` (`KARMASHALA_IDLE_SESSIONS`, default 20).
/// Nothing is stubbed but the PTY, which is fed a real Claude Code's idle
/// screen. The printed numbers are the reading; the thresholds are a loose
/// regression guard.
void main() {
  final enabled = Platform.environment['KARMASHALA_IDLE_BENCH'] == '1';
  final count =
      int.tryParse(Platform.environment['KARMASHALA_IDLE_SESSIONS'] ?? '') ??
      20;

  test('idle sessions cost the server little', () async {
    final t0 = DateTime.utc(2026, 12, 1, 12);
    final database = AppDatabase.memory();
    addTearDown(database.close);
    database.execute('PRAGMA foreign_keys = OFF;');
    database.execute(
      'INSERT INTO agent_installations (id, agent_kind, environment_id, '
      'executable_path, created_at, executable_by_user) '
      'VALUES (?, ?, ?, ?, ?, ?);',
      ['a1', AgentIds.claudeCode, 'local', '/bin/claude', '$t0', 1],
    );
    final launcher = FakePtyLauncher();
    final registry = SessionRegistry(launcher: launcher);
    addTearDown(() async {
      for (final handle in launcher.handles) {
        handle.finish(0);
      }
      await registry.shutdown();
    });
    final status = DaemonAgentStatus(
      registry: registry,
      database: database,
      publish: (_, _) {},
      interval: const Duration(hours: 1),
    );
    addTearDown(status.close);

    final raw = File(
      '../app/test/features/agents/fixtures/claude-code-tui.raw',
    ).readAsStringSync();
    final cut = raw.indexOf('Session terminated');
    final screen = utf8.encode(cut < 0 ? raw : raw.substring(0, cut));

    int rss() => ProcessInfo.currentRss;
    final before = rss();
    for (var i = 0; i < count; i++) {
      final id = '00000000-0000-4000-8000-${'$i'.padLeft(12, '0')}';
      SessionDao(database).insert(
        Session(
          id: id,
          repositoryId: 'r1',
          agentInstallationId: 'a1',
          title: 'Idle $i',
          useWorktree: false,
          status: SessionStatus.running,
          createdAt: t0,
        ),
      );
      registry.open(
        'karmashala_$id',
        PtySpawnRequest(
          argv: const ['claude'],
          workingDirectory: '/src',
          environment: const {},
          columns: 160,
          rows: 45,
        ),
      );
    }
    await pumpEventQueue();
    final opened = rss();
    for (final handle in launcher.handles) {
      handle.emit(screen);
    }
    await pumpEventQueue();
    final printed = rss();

    // Warm up, then time the ticks an idle minute holds (50 at 1.2 s).
    for (var i = 0; i < 20; i++) {
      status.tick();
    }
    const ticks = 500;
    final watch = Stopwatch()..start();
    for (var i = 0; i < ticks; i++) {
      status.tick();
    }
    watch.stop();
    final perTickUs = watch.elapsedMicroseconds / ticks;
    final perSessionUs = perTickUs / count;
    // Of one core, at the tick's own pace.
    final coreShare = perTickUs / kDaemonStatusInterval.inMicroseconds;

    String mb(int bytes) => (bytes / (1024 * 1024)).toStringAsFixed(2);
    // ignore: avoid_print
    print(
      'idle sessions: $count\n'
      '  status tick: ${perTickUs.toStringAsFixed(0)} µs '
      '(${perSessionUs.toStringAsFixed(1)} µs a session), '
      '${(coreShare * 100).toStringAsFixed(2)}% of a core at '
      '${kDaemonStatusInterval.inMilliseconds} ms\n'
      '  memory: ${mb((opened - before) ~/ count)} MB a session opened, '
      '${mb((printed - before) ~/ count)} MB once it has drawn its screen',
    );
    expect(perSessionUs, lessThan(5000));
  }, skip: enabled ? null : 'set KARMASHALA_IDLE_BENCH=1 to run');
}
