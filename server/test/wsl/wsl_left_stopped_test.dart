import 'package:agent_cli/process.dart';
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_environments/store.dart';
import 'package:karmashala_git/git.dart';

import 'package:karmashala_host/data.dart';
import 'package:karmashala_host/src/agents/server_detection.dart';
import 'package:karmashala_host/src/attention/delivery_watch.dart';
import 'package:karmashala_host/src/mcp/tools/checkout_reach.dart';
import 'package:karmashala_host/src/sessions/session_transcripts.dart';
import 'package:karmashala_host/src/wsl/wsl_helpers.dart';
import 'package:karmashala_host/src/wsl/wsl_running.dart';
import 'package:karmashala_session/delivery.dart';
import 'package:karmashala_session/session.dart';
import 'package:karmashala_session_engine/store.dart' show SessionDao;
import 'package:karmashala_store/database.dart';
import 'package:test/test.dart';

import '../agents/agent_work_support.dart';

/// What the server does on its own leaves a stopped distribution stopped.
/// Nothing here starts `wsl.exe`: the distribution is made up, and every
/// command and file look is answered and counted.
void main() {
  final at = DateTime.utc(2026, 12, 30);
  final distribution = ExecutionEnvironment(
    id: 'wsl:made-up',
    kind: EnvironmentKind.wsl,
    name: 'made-up',
    wslDistribution: 'made-up',
    createdAt: at,
  );
  const checkout = EnvironmentPath(
    environmentId: 'wsl:made-up',
    path: '/home/u/shop',
  );

  late WslRunning wsl;
  setUp(() {
    wsl = WslRunning(
      helpers: NoWslHelpers.new,
      run: (_) async =>
          const CommandResult(exitCode: 0, stdout: '', stderr: ''),
    );
  });

  test('a row\'s git presence is not looked up in it', () async {
    final db = AppDatabase.memory();
    addTearDown(db.close);
    ExecutionEnvironmentDao(db).upsert(distribution);
    final files = _Files();
    final reach = CheckoutReach(db, windows: true, files: files, wsl: wsl);
    expect(await reach.presenceOf(checkout), GitPresence.unknown);
    expect(await reach.mayReach(checkout), isFalse);
    expect(files.looks, 0);
  });

  test('its stores are not asked where they are', () async {
    final runner = _Runner();
    final locator = RunningStoreLocator(
      wsl: wsl,
      runnerFor: (_) => runner,
      environment: const {},
    );
    final environments = [
      ExecutionEnvironment(
        id: 'windows',
        kind: EnvironmentKind.windowsNative,
        name: 'Windows',
        createdAt: at,
      ),
      distribution,
    ];
    expect(await locator.locate(environments), isEmpty);
    expect(runner.ran, 0);

    wsl = WslRunning(
      helpers: NoWslHelpers.new,
      run: (_) async =>
          const CommandResult(exitCode: 0, stdout: 'made-up', stderr: ''),
    );
    final running = RunningStoreLocator(
      wsl: wsl,
      runnerFor: (_) => runner,
      environment: const {},
    );
    expect(await running.locate(environments), hasLength(1));
    expect(runner.ran, 1);
  });

  test('the check of the agents at start does not look into it', () async {
    final db = AppDatabase.memory();
    addTearDown(db.close);
    final data = DataService(db)
      ..ensureEnvironment(localHostEnvironment(at))
      ..ensureEnvironment(distribution);
    final asked = <String>[];
    ServerDetection detection(
      Future<bool> Function(ExecutionEnvironment?)? mayReach,
    ) => ServerDetection(
      data: data,
      runnerFor: (environment) {
        asked.add(environment.id);
        return _Runner();
      },
      ids: CountingIds(),
      mayReach: mayReach,
    );
    await detection(wsl.mayReach).startup();
    expect(asked, contains(localHostEnvironmentId));
    expect(asked, isNot(contains(distribution.id)));
    await detection(null).startup();
    expect(asked, contains(distribution.id));
  });

  test('a pull-request sweep passes its checkout by, and reads it once it '
      'may', () async {
    final db = AppDatabase.memory();
    addTearDown(db.close);
    db.execute('PRAGMA foreign_keys = OFF;');
    db.execute(
      'INSERT INTO repositories (id, project_id, name, environment_id, path, '
      "created_at) VALUES ('r1', 'p1', 'shop', 'wsl:made-up', "
      "'/home/u/shop', ?);",
      [at.toIso8601String()],
    );
    SessionDao(db).insert(
      Session(
        id: 's1',
        repositoryId: 'r1',
        agentInstallationId: 'a1',
        title: 'Shop',
        useWorktree: false,
        status: SessionStatus.running,
        createdAt: at,
      ),
    );
    var may = false;
    var asked = 0;
    final watch = DeliveryWatch(
      database: db,
      git: (_) async {
        asked++;
        return const SessionDelivery();
      },
      tell: (_) {},
      news: (_, _) {},
      mayReach: (path) async {
        expect(path, checkout);
        return may;
      },
      clock: () => at,
    );
    addTearDown(watch.stop);
    await watch.sweep();
    expect(asked, 0);
    may = true;
    await watch.sweep();
    expect(asked, 1);
  });

  test(
    'a chat left open stops being polled, though opening it reads',
    () async {
      var lookups = 0;
      var polls = 0;
      final transcripts = SessionTranscripts(
        lookUp: (_) async {
          lookups++;
          return (path: null, agentId: null, absence: null);
        },
        searchInterval: Duration.zero,
        interval: const Duration(milliseconds: 20),
        tick: const Duration(milliseconds: 5),
        mayPoll: (_, _) async {
          polls++;
          return false;
        },
      );
      addTearDown(transcripts.close);
      await transcripts.watch(_Link(), 's1');
      expect(lookups, 1);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(polls, greaterThan(1));
      expect(lookups, 1);
    },
  );
}

class _Link implements TranscriptWatchLink {
  @override
  void tell(List<DataChange> changes) {}
}

class _Runner implements CommandRunner {
  int ran = 0;
  @override
  String get environmentId => 'wsl:made-up';
  @override
  Future<CommandResult> run(CommandRequest request) async {
    ran++;
    return const CommandResult(exitCode: 0, stdout: '/home/u', stderr: '');
  }

  @override
  Future<ProcessHandle> start(CommandRequest request) =>
      throw UnimplementedError();
}

class _Files extends HostGitFiles {
  int looks = 0;
  @override
  Future<String?> readString(String path) async {
    looks++;
    return null;
  }

  @override
  Future<PathEntry> typeOf(String path) async {
    looks++;
    return PathEntry.none;
  }
}
