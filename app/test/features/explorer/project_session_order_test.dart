import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/core/process/command_runner_providers.dart';
import 'package:karmashala/src/core/util/clock_provider.dart';
import 'package:karmashala/src/core/util/id_generator_provider.dart';
import 'package:karmashala/src/features/explorer/presentation/explorer_panel.dart';
import 'package:karmashala_session/session.dart';
import 'package:karmashala_ui/theme.dart';

import '../../support/fake_command_runner.dart';
import '../../support/fake_data_server.dart';
import '../../support/fakes.dart';
import '../../support/fixtures.dart';
import '../../support/test_machine.dart';
import '../terminal/fake_instance.dart';

/// Owner, 2026-12-15: "projects panel sessions list for projects not sorted
/// properly". A project's rows read top to bottom as most recently used first,
/// and the age in each row's corner is the time they are ordered by.
void main() {
  late TestMachine db;
  late FakeDataServer server;

  void insert(
    String id, {
    required Duration created,
    Duration? used,
    String? parent,
  }) => db.server.sessionRows.insert(
    Session(
      id: id,
      repositoryId: 'r1',
      agentInstallationId: 'a1',
      title: 'Chat $id',
      useWorktree: false,
      status: SessionStatus.cancelled,
      createdAt: testTime.subtract(created),
      lastActiveAt: used == null ? null : testTime.subtract(used),
      parentSessionId: parent,
    ),
  );

  setUp(() {
    db = TestMachine();
    server = FakeDataServer()..runsOn(db);
    server.environmentRows.upsert(windowsEnv());
    server.installationRows.insert(agentInstallation());
    server.projectRows.insert(project(id: 'p1', name: 'Alpha'));
    server.repositoryRows.insert(repository(id: 'r1', projectId: 'p1'));
  });

  Future<void> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final container = ProviderContainer(
      overrides: [
        ...fakeTerminalOverrides(machine: db, data: await server.override()),
        idGeneratorProvider.overrideWithValue(SequentialIdGenerator('w-')),
        clockProvider.overrideWithValue(FixedClock(testTime)),
        commandRunnerFactoryProvider.overrideWithValue(
          FakeCommandRunnerFactory(),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: AppTheme.dark(),
          home: const Scaffold(body: ExplorerPanel(terminals: false)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Alpha'));
    await tester.pumpAndSettle();
  }

  double y(WidgetTester tester, String title) =>
      tester.getTopLeft(find.text(title)).dy;

  testWidgets('a stopped session used an hour ago says 1h and sits above one '
      'used yesterday', (tester) async {
    insert('old', created: const Duration(days: 30), used: Duration(hours: 1));
    insert('new', created: const Duration(days: 2), used: Duration(days: 1));
    await open(tester);

    expect(y(tester, 'Chat old'), lessThan(y(tester, 'Chat new')));
    expect(find.text('1h'), findsOneWidget, reason: 'its use, not its birth');
    expect(find.text('30d'), findsNothing);
  });

  testWidgets('a session nothing was observed of is placed by its creation, '
      'among the others, not under all of them', (tester) async {
    insert('week', created: const Duration(days: 40), used: Duration(days: 7));
    insert('unseen', created: const Duration(days: 1));
    await open(tester);

    expect(y(tester, 'Chat unseen'), lessThan(y(tester, 'Chat week')));
  });

  testWidgets('a family is as recent as its most recent member', (
    tester,
  ) async {
    insert('boss', created: const Duration(days: 9), used: Duration(days: 9));
    insert(
      'round',
      created: const Duration(days: 8),
      used: const Duration(minutes: 5),
      parent: 'boss',
    );
    insert('solo', created: const Duration(days: 3), used: Duration(hours: 1));
    await open(tester);

    expect(y(tester, 'Chat boss'), lessThan(y(tester, 'Chat solo')));
  });
}
