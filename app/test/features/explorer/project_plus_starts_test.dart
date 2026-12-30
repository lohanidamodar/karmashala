import 'package:karmashala/src/core/process/command_runner_providers.dart';
import 'package:karmashala/src/features/cli_detection/application/cli_detection_providers.dart';
import 'package:karmashala/src/features/explorer/presentation/explorer_panel.dart';
import 'package:karmashala/src/features/sessions/application/session_ui_providers.dart';
import 'package:karmashala/src/features/overview/application/overview_on_screen.dart';
import 'package:karmashala/src/features/overview/application/overview_prefs.dart';
import 'package:karmashala/src/features/overview/application/overview_providers.dart';
import 'package:karmashala/src/features/terminal/application/terminal_sessions_controller.dart';
import 'package:karmashala_ui/rows.dart';
import 'package:karmashala/src/features/sessions/application/new_session_memory.dart';
import 'package:karmashala/src/features/sessions/presentation/new_session_dialog.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/test_machine.dart';
import '../../support/fake_data_server.dart';
import '../../support/fake_command_runner.dart';
import '../../support/fixtures.dart';
import '../terminal/fake_instance.dart';

/// **The `+` on a project row starts a session. The menu beside it asks.**
///
/// The owner's words: *"the plus icon on a project in the Explorer should start
/// a new session with defaults, without dialogs. 'More' already has an option
/// to start a session with the dialog."* It did not — the `+` opened the same
/// dialog the menu did, so the row had two doors onto one question and no way
/// to simply start.
///
/// The one thing a one-click start must never do is guess. When the defaults
/// are not enough to start on — here, no agent installed where the session
/// would run — the button opens the dialog instead of starting something
/// nobody asked for.
void main() {
  const plus = 'Start a session here with the default agent';

  late TestMachine db;
  late FakeDataServer server;

  TestMachine seed({bool withAgent = true}) {
    final database = TestMachine();
    server = FakeDataServer()..runsOn(database);
    server.environmentRows.upsert(windowsEnv());
    server.projectRows.insert(project(name: 'Alpha', path: r'C:\src\alpha'));
    server.repositoryRows.insert(
      repository(name: 'alpha-app', path: r'C:\src\alpha\app'),
    );
    if (withAgent) server.installationRows.insert(agentInstallation());
    return database;
  }

  Future<ProviderContainer> pump(WidgetTester tester) async {
    final container = ProviderContainer(
      overrides: [
        ...fakeTerminalOverrides(machine: db),
        await server.override(),
        // A session card asks git what its checkout has changed, and the
        // picker asks it which rows are worktrees. Neither may spawn one.
        commandRunnerFactoryProvider.overrideWithValue(
          FakeCommandRunnerFactory(),
        ),
        hostCommandRunnerProvider.overrideWithValue(FakeCommandRunner()),
        // Expanding a project scans the CLI stores for sessions started
        // outside the app. That is a real filesystem walk, and the header's
        // spinner runs for as long as it does — which no `pumpAndSettle` can
        // outlast.
        autoImportRunnerProvider.overrideWithValue(
          (_) async => const ImportSummary(),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: ExplorerPanel())),
      ),
    );
    await tester.pumpAndSettle();
    return container;
  }

  testWidgets('the + starts a session, and opens no dialog', (tester) async {
    db = seed();
    await pump(tester);

    // The + takes the count's place while a pointer is on the row.
    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: Offset.zero);
    addTearDown(() => gesture.removePointer());
    await gesture.moveTo(tester.getCenter(find.byType(ProjectCard)));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip(plus));
    await tester.pumpAndSettle();

    expect(find.byType(NewSessionDialog), findsNothing);
    final started = db.server.sessionRows.getByRepository('r1');
    expect(started, hasLength(1));
    expect(
      started.single.agentInstallationId,
      'a1',
      reason: 'the default agent for the environment it runs in',
    );
    expect(
      NewSessionMemory(server.store).installationFor('p1'),
      'a1',
      reason: 'the next start in Alpha, from anywhere, opens on it',
    );
    expect(
      find.text('Work'),
      findsNothing,
      reason: 'no other session was already here to be confused with it',
    );
  });

  testWidgets('the menu still asks, and starts nothing on its own', (
    tester,
  ) async {
    db = seed();
    await pump(tester);

    // The overflow is drawn on demand: a pointer on the row reveals it.
    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: Offset.zero);
    addTearDown(() => gesture.removePointer());
    await gesture.moveTo(tester.getCenter(find.byType(ProjectCard)));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Project actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('New session…'));
    await tester.pumpAndSettle();

    expect(find.byType(NewSessionDialog), findsOneWidget);
    expect(
      db.server.sessionRows.getByRepository('r1'),
      isEmpty,
      reason: 'the dialog has not been told to start anything yet',
    );
  });

  testWidgets('with no agent to run, the + opens the dialog instead', (
    tester,
  ) async {
    db = seed(withAgent: false);
    await pump(tester);

    // The + takes the count's place while a pointer is on the row.
    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: Offset.zero);
    addTearDown(() => gesture.removePointer());
    await gesture.moveTo(tester.getCenter(find.byType(ProjectCard)));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip(plus));
    await tester.pumpAndSettle();

    expect(
      find.byType(NewSessionDialog),
      findsOneWidget,
      reason:
          'the defaults could not answer "which agent", so the button asks '
          'rather than guessing',
    );
    expect(db.server.sessionRows.getByRepository('r1'), isEmpty);
    expect(find.textContaining('No agent is installed in'), findsOneWidget);
  });

  group('with the Agent dashboard showing', () {
    /// The dashboard as the shell has it: drawn, with its focus alive.
    Future<ProviderContainer> onDashboard(WidgetTester tester) async {
      final container = await pump(tester);
      container.read(overviewOnScreenProvider.notifier).add();
      container.listen(overviewFocusProvider, (_, _) {});
      return container;
    }

    Future<void> press(WidgetTester tester) async {
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await gesture.addPointer(location: Offset.zero);
      addTearDown(() => gesture.removePointer());
      await gesture.moveTo(tester.getCenter(find.byType(ProjectCard)));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip(plus));
      await tester.pumpAndSettle();
    }

    int tabs(ProviderContainer container) =>
        container.read(terminalSessionsControllerProvider).tabs.length;

    testWidgets('the + opens no tab and shows the session there', (
      tester,
    ) async {
      db = seed();
      final container = await onDashboard(tester);
      final before = tabs(container);
      await press(tester);

      final started = db.server.sessionRows.getByRepository('r1').single;
      expect(tabs(container), before);
      expect(container.read(overviewFocusProvider).peeked, started.id);
      expect(
        container.read(selectedSessionIdProvider),
        isNull,
        reason: 'following the row would bring a tab up over the dashboard',
      );
    });

    testWidgets('the + opens a tab when background starts are turned off', (
      tester,
    ) async {
      db = seed();
      final container = await onDashboard(tester);
      container
          .read(overviewPrefsProvider.notifier)
          .setLaunchInBackground(false);
      final before = tabs(container);
      await press(tester);

      expect(tabs(container), before + 1);
      expect(container.read(overviewFocusProvider).peeked, isNull);
    });

    testWidgets('the dialog a + falls back to stays on the dashboard too', (
      tester,
    ) async {
      db = seed(withAgent: false);
      await onDashboard(tester);
      await press(tester);

      final dialog = tester.widget<NewSessionDialog>(
        find.byType(NewSessionDialog),
      );
      expect(dialog.keepHere, isTrue);
      expect(dialog.preferChat, isTrue);
    });
  });

  testWidgets('away from the dashboard the + opens a tab', (tester) async {
    db = seed();
    final container = await pump(tester);
    final before = container.read(terminalSessionsControllerProvider).tabs;
    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: Offset.zero);
    addTearDown(() => gesture.removePointer());
    await gesture.moveTo(tester.getCenter(find.byType(ProjectCard)));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip(plus));
    await tester.pumpAndSettle();

    expect(
      container.read(terminalSessionsControllerProvider).tabs,
      hasLength(before.length + 1),
    );
  });
}
