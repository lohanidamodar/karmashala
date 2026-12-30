import 'dart:async';

import 'package:agent_cli/process.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/app/shell/quick_open/quick_open.dart';
import 'package:karmashala/src/core/process/command_runner_providers.dart';
import 'package:karmashala/src/features/environments/application/wsl_distributions.dart';
import 'package:karmashala/src/features/file_explorer/application/file_explorer_providers.dart';
import 'package:karmashala/src/features/files/data/files_client.dart'
    show kListingRefocusFloor;
import 'package:karmashala/src/features/notifications/application/notification_providers.dart'
    show windowFocusedProvider;
import 'package:karmashala/src/features/server/application/server_overview.dart';
import 'package:karmashala/src/features/server/application/wsl_control.dart';
import 'package:karmashala/src/features/server/presentation/server_status_section.dart';
import 'package:karmashala/src/features/server/presentation/wsl_stop_action.dart';
import 'package:karmashala/src/features/sessions/application/host_lifecycle/host_lifecycle_providers.dart';
import 'package:karmashala/src/features/terminal/application/local_host_providers.dart';
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_files/values.dart';
import 'package:karmashala_host_protocol/host_access.dart';
import 'package:karmashala_session/session.dart';

import '../../support/fake_command_runner.dart';
import '../../support/fake_data_server.dart';
import '../../support/fixtures.dart';
import '../../support/test_machine.dart';
import '../terminal/fake_instance.dart';

/// Stopping one WSL distribution from Settings and quick open: it asks first
/// with what it ends, ends that and nothing on Windows, and leaves the
/// distribution stopped.
void main() {
  const overview = ServerOverview(
    state: ServerRunState.running,
    appVersion: '1.34.39',
    liveSessions: 2,
    endedSessions: 0,
  );
  const elsewhere = ServerOverview(
    state: ServerRunState.running,
    appVersion: '1.34.39',
    controlsRefusal: 'This window is connected to a server on another machine.',
    usesAnotherMachine: true,
  );

  late FakeDataServer server;
  late FakeCommandRunner windows;
  late bool runs;
  late String? refusal;

  /// Everything done to the server and to Windows, in order.
  List<String> commands() => [
    for (final request in windows.requests)
      if (request.executable == 'wsl.exe') request.arguments.join(' '),
  ];

  TerminalRecord shell(String pane, String profile, String title) =>
      TerminalRecord(
        sessionId: terminalSessionId(paneId: pane),
        paneId: pane,
        profileId: profile,
        environmentId: profile.startsWith('wsl:') ? profile : 'windows',
        title: title,
        startedAt: DateTime.utc(2026, 12, 30),
      );

  setUp(() {
    runs = true;
    refusal = null;
    windows = FakeCommandRunner(
      responder: (request) {
        if (request.arguments.first == '--terminate') {
          if (refusal != null) {
            return CommandResult(exitCode: 1, stdout: refusal!, stderr: '');
          }
          runs = false;
        }
        return CommandResult(
          exitCode: 0,
          stdout: request.arguments.contains('--running') && runs
              ? 'Ubuntu\r\n'
              : '',
          stderr: '',
        );
      },
    );
    final machine = TestMachine();
    server = FakeDataServer()..runsOn(machine);
    server.environmentRows
      ..upsert(windowsEnv())
      ..upsert(wslEnv());
    server.projectRows.insert(project());
    server.repositoryRows.insert(repository());
    server.installationRows
      ..insert(agentInstallation())
      ..insert(
        agentInstallation(
          id: 'linux',
          environmentId: 'wsl:Ubuntu',
          path: '/usr/bin/claude',
        ),
      );
    server.sessionRows
      ..put(
        session(id: 'win', title: 'On Windows', status: SessionStatus.running),
      )
      ..put(
        session(
          id: 'lin',
          title: 'On Linux',
          agentInstallationId: 'linux',
          status: SessionStatus.running,
        ),
      )
      ..put(
        session(
          id: 'old',
          title: 'Finished',
          agentInstallationId: 'linux',
          status: SessionStatus.completed,
        ),
      );
    server.sessionWork.running.addAll(['win', 'lin']);
    server.terminals
      ..seed(shell('p1', 'wsl:Ubuntu', 'htop'))
      ..seed(shell('p2', 'powershell', 'PowerShell'));
  });

  Future<ProviderContainer> containerOf({
    ServerOverview reading = overview,
  }) async {
    final container = ProviderContainer(
      overrides: [
        await server.override(),
        ...fakeTerminalOverrides(machine: TestMachine()),
        localHostSessionAccessProvider.overrideWithValue(null),
        localHostStatusProvider.overrideWith(_NoHostStatus.new),
        serverOverviewProvider.overrideWith((ref) async => reading),
        sessionRunningOnHostProvider.overrideWithValue(
          (id) => id == 'win' || id == 'lin',
        ),
        hostCommandRunnerProvider.overrideWithValue(windows),
      ],
    );
    addTearDown(container.dispose);
    await container.read(serverOverviewProvider.future);
    return container;
  }

  Future<ProviderContainer> pump(
    WidgetTester tester, {
    ServerOverview reading = overview,
    Size size = const Size(1440, 900),
    double scale = 1,
    Widget child = const SingleChildScrollView(child: ServerStatusSection()),
  }) async {
    tester.view
      ..physicalSize = size
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final container = await containerOf(reading: reading);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: TextScaler.linear(scale)),
              child: Scaffold(body: child),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return container;
  }

  Finder wslStop() => find.widgetWithText(OutlinedButton, 'Stop').last;

  testWidgets('Settings says it runs, and Stop ends what is in it alone', (
    tester,
  ) async {
    await pump(tester);
    expect(find.text('WSL (Ubuntu)'), findsOneWidget);

    await tester.tap(wslStop());
    await tester.pumpAndSettle();
    expect(find.text('Stop WSL (Ubuntu)?'), findsOneWidget);
    expect(find.textContaining('1 session and 1 terminal'), findsOneWidget);
    expect(find.textContaining('• On Linux'), findsOneWidget);
    expect(find.textContaining('• htop'), findsOneWidget);
    expect(find.textContaining('On Windows'), findsNothing);
    expect(find.textContaining('Finished'), findsNothing);
    expect(commands(), isNot(contains('--terminate Ubuntu')));

    await tester.tap(find.text('Stop').last);
    await tester.pumpAndSettle();
    expect(server.sessionWork.running, {'win'});
    expect(server.terminals.closed, [terminalSessionId(paneId: 'p1')]);
    expect(commands(), contains('--terminate Ubuntu'));
    expect(find.text('Stopped'), findsOneWidget);
    expect(find.text('Stopped Ubuntu.'), findsOneWidget);
    // Nothing ran inside it, which would have started it again.
    expect(commands().where((c) => c.contains('-d ')), isEmpty);
  });

  testWidgets('Cancel stops nothing', (tester) async {
    await pump(tester);
    await tester.tap(wslStop());
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(server.sessionWork.running, {'win', 'lin'});
    expect(commands(), isNot(contains('--terminate Ubuntu')));
  });

  testWidgets('a stopped one says so, with nothing to press', (tester) async {
    runs = false;
    await pump(tester);
    expect(find.text('Stopped'), findsOneWidget);
    expect(tester.widget<OutlinedButton>(wslStop()).onPressed, isNull);
  });

  testWidgets('a refusal is shown in WSL\'s own words', (tester) async {
    refusal = 'Access is denied.';
    await pump(tester);
    await tester.tap(wslStop());
    await tester.pumpAndSettle();
    await tester.tap(find.text('Stop').last);
    await tester.pumpAndSettle();
    expect(
      find.text('Could not stop Ubuntu: Access is denied.'),
      findsOneWidget,
    );
  });

  testWidgets('no row while the window uses another machine\'s server', (
    tester,
  ) async {
    await pump(tester, reading: elsewhere);
    expect(find.text('WSL (Ubuntu)'), findsNothing);
  });

  for (final width in [360.0, 1440.0]) {
    testWidgets('the row fits $width wide at text scale 1.6', (tester) async {
      await pump(tester, size: Size(width, 900), scale: 1.6);
      expect(find.text('WSL (Ubuntu)'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('quick open stops it, asking first', (tester) async {
    await pump(
      tester,
      child: Builder(
        builder: (context) => TextButton(
          onPressed: () => QuickOpen.show(context),
          child: const Text('open'),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('Stop WSL (Ubuntu)'), findsNothing);
    await tester.enterText(find.byType(TextField), 'stop wsl');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Stop WSL (Ubuntu)'));
    await tester.pumpAndSettle();
    expect(find.text('Stop WSL (Ubuntu)?'), findsOneWidget);
    await tester.tap(find.text('Stop').last);
    await tester.pumpAndSettle();
    expect(commands(), contains('--terminate Ubuntu'));
  });

  test('a long list is counted after six', () {
    final text = describeWslStop(
      WslHeld(sessions: {for (var i = 0; i < 9; i++) '$i': 'Session $i'}),
    );
    expect(text, contains('This ends 9 sessions:'));
    expect(text, contains('• Session 5'));
    expect(text, isNot(contains('• Session 6')));
    expect(text, contains('• and 3 more'));
  });

  group('a read nobody asked for', () {
    test(
      'looks in a running distribution and never in a stopped one',
      () async {
        final container = await containerOf();
        final may = container.read(mayReadUnaskedProvider);
        expect(may('windows'), isTrue);
        expect(await may('wsl:Ubuntu'), isTrue);

        await container.read(wslDistributionsProvider).stop('Ubuntu');
        expect(await may('wsl:Ubuntu'), isFalse);
        expect(commands().where((c) => c.contains('-d ')), isEmpty);
      },
    );

    test(
      'coming back to the window lists a stopped one\'s folder no more',
      () async {
        server.filesWork.answer = (request) => request is FilesList
            ? const <FileEntry>[]
            : FakeFilesWork.unhandled;
        final container = await containerOf();
        const folder = EnvironmentPath(
          environmentId: 'wsl:Ubuntu',
          path: '/home',
        );
        var lists = 0;
        final held = container.listen(directoryListingProvider(folder), (
          _,
          next,
        ) {
          if (next.isLoading) lists++;
        });
        addTearDown(held.close);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        runs = false;
        container.read(windowFocusedProvider.notifier).set(false);
        await Future<void>.delayed(
          kListingRefocusFloor + const Duration(milliseconds: 100),
        );
        final before = lists;
        container.read(windowFocusedProvider.notifier).set(true);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(lists, before);
        expect(commands(), ['-l --running -q']);
      },
    );
  });
}

class _NoHostStatus extends LocalHostStatusController {
  @override
  HostDeployment? build() => null;

  @override
  Future<void> refresh() async {}
}
