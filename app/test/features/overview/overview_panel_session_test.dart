import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/features/explorer/application/session_context.dart';
import 'package:karmashala/src/features/overview/application/overview_providers.dart';
import 'package:karmashala/src/features/terminal/application/terminal_sessions_controller.dart';
import 'package:karmashala_terminal_core/profiles.dart';

import 'mission_fixture.dart';

/// **The side panel describes the card you are working on** (owner,
/// 2026-12-02: "with working on dashboard, now the sidebar media, artifacts,
/// files etc don't work"). The panel followed the tab on screen's session
/// pane, and the dashboard's tab has none, so its Media, Artifacts and Files
/// stayed on whatever was there before. The session the dashboard has open —
/// the card peeked, or else the one the keyboard is on — is now the one on
/// screen while the dashboard's tab is.
void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('ks-overview-panel');
  });
  tearDown(() async {
    try {
      await dir.delete(recursive: true);
    } on FileSystemException {
      // The prefs file may still be held open on Windows; the OS sweeps temp.
    }
  });

  testWidgets('a card peeked on the dashboard is the side panel\'s session', (
    tester,
  ) async {
    final fixture = MissionFixture.full();
    final id = fixture.sessions.first.id;
    final container = await pumpMission(
      tester,
      fixture: fixture,
      prefsDir: dir,
    );
    container
        .read(terminalSessionsControllerProvider.notifier)
        .openOverviewTab();
    await settleMission(tester);
    expect(container.read(panelSessionIdProvider), isNull);

    container.read(overviewFocusProvider.notifier).peek(id);
    await settleMission(tester);
    expect(container.read(onScreenSessionIdProvider), id);
    expect(container.read(panelSessionIdProvider), id);

    // Closing the peek keeps the card the keyboard is on.
    container.read(overviewFocusProvider.notifier).closePeek();
    await settleMission(tester);
    expect(container.read(panelSessionIdProvider), id);
    await unmountMission(tester);
  });

  testWidgets('another tab in front of the dashboard is its own session', (
    tester,
  ) async {
    final fixture = MissionFixture.full();
    final id = fixture.sessions.first.id;
    final container = await pumpMission(
      tester,
      fixture: fixture,
      prefsDir: dir,
    );
    final terminals = container.read(
      terminalSessionsControllerProvider.notifier,
    );
    terminals.openOverviewTab();
    container.read(overviewFocusProvider.notifier).peek(id);
    await settleMission(tester);
    expect(container.read(panelSessionIdProvider), id);

    terminals.openTab(TerminalProfile.powerShell);
    await settleMission(tester);
    expect(container.read(onScreenSessionIdProvider), isNull);
    await unmountMission(tester);
  });

  testWidgets('a dashboard no longer drawn names no session', (tester) async {
    final fixture = MissionFixture.full();
    final id = fixture.sessions.first.id;
    final container = await pumpMission(
      tester,
      fixture: fixture,
      prefsDir: dir,
    );
    container
        .read(terminalSessionsControllerProvider.notifier)
        .openOverviewTab();
    container.read(overviewFocusProvider.notifier).peek(id);
    await settleMission(tester);
    expect(container.read(dashboardSessionIdProvider), id);

    await unmountMission(tester);
    expect(container.read(dashboardSessionIdProvider), isNull);
  });
}
