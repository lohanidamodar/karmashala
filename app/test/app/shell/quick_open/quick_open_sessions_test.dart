/// **Quick Open's session list: ordered by last activity, and it says so.**
///
/// It used to sort by `updatedAt ?? createdAt` and draw no time at all, because
/// the age it wanted cost a transcript stat per session and this list rebuilds
/// on every keystroke. The status registry already holds that reading, so both
/// halves are now free: the palette orders by the same value the sidebar and
/// the phone do, and prints it beside the row.
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:agent_cli/descriptors.dart';
import 'package:karmashala/src/app/shell/quick_open/quick_open.dart';
import 'package:karmashala/src/core/util/clock_provider.dart';
import 'package:karmashala/src/features/overview/application/overview_prefs.dart';
import 'package:karmashala/src/features/overview/application/overview_search.dart';
import 'package:agent_cli/read.dart';
import 'package:karmashala/src/features/git/application/changes_providers.dart';
import 'package:karmashala/src/features/projects/application/projects_controller.dart';
import 'package:karmashala/src/features/sessions/application/session_status_providers.dart';
import 'package:karmashala_session/session.dart';

import '../../../features/terminal/fake_instance.dart';
import '../../../support/fakes.dart';
import '../../../support/fixtures.dart';
import '../../../support/fake_data_server.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import '../../../support/test_machine.dart';
import 'package:agent_cli/process.dart';

void main() {
  late TestMachine db;
  late FakeDataServer server;
  late Override data;

  /// "Now" for the rendered ages, and the instant every reading below is
  /// measured back from. Fixed, because an age drawn from a real clock is a
  /// test that fails at midnight.
  final now = DateTime.utc(2026, 8, 31, 12);

  /// The status registry's cached report per session id — the reading the
  /// production `sessionLastActiveProvider` reads. Overriding here rather than
  /// the last-active provider itself keeps the real rule under test.
  final reports = <String, AgentStatusReport>{};

  setUp(() async {
    db = TestMachine();
    server = FakeDataServer()..runsOn(db);
    data = await server.override();
    reports.clear();
    server.environmentRows.upsert(
      localHostEnvironment(FixedClock(testTime).nowUtc()),
    );
    server.projectRows.insert(project(name: 'Karmashala'));
    server.repositoryRows.insert(repository(name: 'app'));
    server.installationRows.insert(
      agentInstallation(agentId: AgentIds.claudeCode),
    );
  });

  void active(String sessionId, Duration ago) {
    reports[sessionId] = AgentStatusReport(
      agentId: AgentIds.claudeCode,
      sessionId: sessionId,
      status: AgentActivityStatus.working,
      // A transcript, dated by the file rather than by the moment we read it.
      source: AgentStatusSource.stateFile,
      observedAt: now,
      sourceModifiedAt: now.subtract(ago),
    );
  }

  void session(
    String id, {
    required String title,
    Duration createdAgo = Duration.zero,
  }) => db.server.sessionRows.insert(
    Session(
      id: id,
      repositoryId: 'r1',
      agentInstallationId: 'a1',
      title: title,
      useWorktree: false,
      status: SessionStatus.running,
      createdAt: now.subtract(createdAgo),
    ),
  );

  Future<ProviderContainer> open(WidgetTester tester) async {
    final container = ProviderContainer(
      overrides: [
        data,
        ...fakeTerminalOverrides(machine: db),
        clockProvider.overrideWithValue(FixedClock(now)),
        sessionStatusLookupProvider.overrideWithValue((id) => reports[id]),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => QuickOpen.show(context),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    container.read(selectedProjectIdProvider.notifier).select('p1');
    container.read(selectedRepositoryIdProvider.notifier).select('r1');
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    return container;
  }

  Future<void> type(WidgetTester tester, String query) async {
    await tester.enterText(find.byType(TextField), query);
    await tester.pumpAndSettle();
  }

  /// The order the palette actually offers, top to bottom. A title with a
  /// fuzzy hit in it is a `Text.rich`, so the spans are flattened rather than
  /// the row being missed.
  List<String> listed(WidgetTester tester) => [
    for (final text in tester.widgetList<Text>(find.byType(Text)))
      ?(text.data ?? text.textSpan?.toPlainText()),
  ];

  testWidgets('the row says when the session was last active', (tester) async {
    session('s1', title: 'Rebuild the index');
    active('s1', const Duration(minutes: 3));
    await open(tester);

    await type(tester, 'Rebuild');

    expect(find.textContaining('active 3m ago'), findsOneWidget);
  });

  testWidgets('an archived session is still found, badged archived', (
    tester,
  ) async {
    db.server.sessionRows.insert(
      Session(
        id: 'old',
        repositoryId: 'r1',
        agentInstallationId: 'a1',
        title: 'Retired work',
        useWorktree: false,
        status: SessionStatus.completed,
        createdAt: now,
        archivedAt: now,
      ),
    );
    await open(tester);

    await type(tester, 'Retired');

    expect(find.text('Retired work'), findsOneWidget);
    expect(find.text('archived'), findsOneWidget);
  });

  testWidgets('and a day-old reading is worded the same way', (tester) async {
    session('s1', title: 'Rebuild the index');
    active('s1', const Duration(days: 2));
    await open(tester);

    await type(tester, 'Rebuild');

    expect(find.textContaining('active 2d ago'), findsOneWidget);
  });

  testWidgets('a session we hold no reading for is given no age', (
    tester,
  ) async {
    session('s1', title: 'Rebuild the index');
    await open(tester);

    await type(tester, 'Rebuild');

    // §19: no reading is not a zero one, and "just now" for a session nothing
    // has been observed of is the confident false statement the rule refuses.
    expect(find.text('Rebuild the index'), findsOneWidget);
    expect(find.textContaining('active '), findsNothing);
  });

  testWidgets('the most recently active session is offered first', (
    tester,
  ) async {
    // Deliberately crossed: the session created most recently is the one that
    // has been silent, which is the report — "the sessions were supposed to be
    // ordered by last active time".
    session(
      'quiet',
      title: 'Match quiet',
      createdAgo: const Duration(hours: 1),
    );
    session('busy', title: 'Match busy', createdAgo: const Duration(days: 30));
    active('quiet', const Duration(hours: 20));
    active('busy', const Duration(minutes: 1));
    await open(tester);

    await type(tester, 'Match');

    final rows = listed(tester);
    expect(
      rows.indexOf('Match busy'),
      lessThan(rows.indexOf('Match quiet')),
      reason: 'recency is a rank over last activity, not over creation',
    );
  });

  testWidgets('a stopped session is ranked by the time the server kept on its '
      'row', (tester) async {
    // Owner, 2026-12-12: "I can't find the session if they were recently
    // active but archived or stopped after that." Neither has a live status;
    // the one used an hour ago was created a month ago.
    for (final (id, title, created, used) in [
      ('used', 'Match used', const Duration(days: 30), const Duration(hours: 1)),
      ('fresh', 'Match fresh', const Duration(days: 2), const Duration(days: 2)),
    ]) {
      db.server.sessionRows.insert(
        Session(
          id: id,
          repositoryId: 'r1',
          agentInstallationId: 'a1',
          title: title,
          useWorktree: false,
          status: SessionStatus.cancelled,
          createdAt: now.subtract(created),
          lastActiveAt: now.subtract(used),
        ),
      );
    }
    await open(tester);

    await type(tester, 'Match');

    final rows = listed(tester);
    expect(rows.indexOf('Match used'), lessThan(rows.indexOf('Match fresh')));
    expect(find.textContaining('active 1h ago'), findsOneWidget);
  });

  testWidgets('with nothing typed, recency alone orders the sessions — the '
      'repository on screen is not a reason to come first', (tester) async {
    server.repositoryRows.insert(
      repository(id: 'r2', name: 'site', path: r'C:\src\demo\site'),
    );
    for (var i = 0; i < 6; i++) {
      session('here$i', title: 'Here $i', createdAgo: Duration(days: 10 + i));
      active('here$i', Duration(days: 5 + i));
    }
    db.server.sessionRows.insert(
      Session(
        id: 'elsewhere',
        repositoryId: 'r2',
        agentInstallationId: 'a1',
        title: 'Elsewhere',
        useWorktree: false,
        status: SessionStatus.running,
        createdAt: now.subtract(const Duration(days: 40)),
      ),
    );
    active('elsewhere', const Duration(minutes: 5));
    await open(tester);

    final rows = listed(tester);
    expect(rows.indexOf('Elsewhere'), isNonNegative);
    expect(rows.indexOf('Elsewhere'), lessThan(rows.indexOf('Here 0')));
  });

  testWidgets('a session with no reading is placed by its creation', (
    tester,
  ) async {
    // Owner, 2026-12-15: a session made today sinking under one idle for two
    // months is a list that reads as unsorted.
    session('silent', title: 'Match silent', createdAgo: Duration.zero);
    session(
      'ancient',
      title: 'Match ancient',
      createdAgo: const Duration(days: 90),
    );
    active('ancient', const Duration(days: 60));
    await open(tester);

    await type(tester, 'Match');

    final rows = listed(tester);
    expect(
      rows.indexOf('Match silent'),
      lessThan(rows.indexOf('Match ancient')),
    );
  });

  testWidgets('imported history is dated by its own file', (tester) async {
    db.server.importedRows.insertIfAbsent(
      ImportedSession(
        id: 'i1',
        repositoryId: 'r1',
        cli: AgentIds.claudeCode,
        externalId: 'conv-9',
        environmentId: 'windows',
        filePath: r'C:\store\conv-9.jsonl',
        storeHome: r'C:\store',
        isSubagent: false,
        preview: 'preview',
        title: 'Match imported',
        createdAt: now.subtract(const Duration(days: 4)),
        updatedAt: now.subtract(const Duration(hours: 5)),
      ),
    );
    await open(tester);

    await type(tester, 'Match');

    expect(find.textContaining('active 5h ago'), findsOneWidget);
  });

  testWidgets('Show on dashboard: Alt+Enter asks the board to show it', (
    tester,
  ) async {
    session('s1', title: 'Rebuild the index');
    final c = await open(tester);
    await type(tester, 'Rebuild');
    expect(find.byTooltip('Show on dashboard (Alt+Enter)'), findsOneWidget);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.pumpAndSettle();

    expect(find.byType(QuickOpen), findsNothing);
    expect(c.read(overviewPrefsProvider).view, OverviewView.board);
    // Kept until the board is up to unfold, select and scroll to it.
    expect(c.read(overviewRevealProvider)?.id, 's1');
  });

  testWidgets('an archived session has no Show on dashboard', (tester) async {
    db.server.sessionRows.insert(
      Session(
        id: 'old',
        repositoryId: 'r1',
        agentInstallationId: 'a1',
        title: 'Retired work',
        useWorktree: false,
        status: SessionStatus.completed,
        createdAt: now,
        archivedAt: now,
      ),
    );
    await open(tester);
    await type(tester, 'Retired');
    expect(find.byTooltip('Show on dashboard (Alt+Enter)'), findsNothing);
  });
}
