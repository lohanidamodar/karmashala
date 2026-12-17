import 'package:agent_cli/descriptors.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/app/shell/session_more_button.dart';
import 'package:karmashala/src/core/capabilities/capabilities.dart';
import 'package:karmashala/src/features/explorer/presentation/session_row_menu.dart';
import 'package:karmashala/src/features/overview/presentation/session_fact_list.dart';
import 'package:karmashala/src/features/sessions/application/host_lifecycle/host_lifecycle_providers.dart';
import 'package:karmashala/src/features/sessions/application/session_status_providers.dart';
import 'package:karmashala/src/features/sessions/application/session_ui_providers.dart';
import 'package:karmashala/src/features/sessions/presentation/move_session_form_action.dart';
import 'package:karmashala/src/features/terminal/application/system_terminal_providers.dart';
import 'package:karmashala_session/session.dart';
import 'package:karmashala_ui/menus.dart';
import 'package:karmashala_ui/theme.dart';

import '../../support/fake_data_server.dart';
import '../../support/fixtures.dart';
import '../../support/test_machine.dart';
import '../terminal/fake_instance.dart';

/// "Move to Chat" and "Move to Terminal", wherever a session has its menu:
/// when each is offered, what it says when it cannot be picked, and what
/// picking it asks of the server.
void main() {
  late TestMachine db;
  late FakeDataServer server;
  var activity = AgentActivityStatus.idle;
  var runs = false;

  setUp(() {
    runs = false;
    activity = AgentActivityStatus.idle;
    db = TestMachine();
    server = FakeDataServer()..runsOn(db);
    server.environmentRows.upsert(windowsEnv());
    server.projectRows.insert(project());
    server.repositoryRows.insert(repository());
    server.installationRows
      ..insert(agentInstallation(id: 'cc'))
      ..insert(
        agentInstallation(
          id: 'acp',
          agentId: AgentIds.claudeAcp,
          path: r'C:\bin\claude.exe',
        ),
      )
      ..insert(
        agentInstallation(
          id: 'ag',
          agentId: AgentIds.antigravity,
          path: r'C:\bin\agy.exe',
        ),
      )
      ..insert(
        agentInstallation(
          id: 'agx',
          agentId: AgentIds.antigravityAcp,
          path: r'C:\bin\agy_acp_server.exe',
        ),
      )
      ..insert(
        agentInstallation(
          id: 'cx',
          agentId: AgentIds.codex,
          path: r'C:\bin\codex.exe',
        ),
      )
      ..insert(
        agentInstallation(
          id: 'gr',
          agentId: AgentIds.grok,
          path: r'C:\bin\grok.exe',
        ),
      );
    db.server.sessionRows.insert(
      session(
        id: 's1',
        agentInstallationId: 'cc',
        status: SessionStatus.running,
      ).copyWith(externalSessionId: 'conv-1'),
    );
  });

  void runOn(String installation) => db.server.sessionRows.put(
    db.server.sessionRows
        .getById('s1')!
        .copyWith(agentInstallationId: installation),
  );

  Future<ProviderContainer> pump(
    WidgetTester tester, {
    required Widget child,
    Size size = const Size(1440, 900),
    double textScale = 1,
    bool offered = true,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final container = ProviderContainer(
      overrides: [
        ...fakeTerminalOverrides(machine: db, data: await server.override()),
        serverOfferProvider.overrideWithValue(
          ServerOffer(
            sameMachine: true,
            serverOs: 'windows',
            features: {if (offered) 'sessions.switchForm'},
          ),
        ),
        sessionRunningOnHostProvider.overrideWithValue((_) => runs),
        sessionActivityLookupProvider.overrideWithValue((_) => activity),
        availableSystemTerminalsProvider.overrideWith((ref) async => const []),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.dark(),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(textScale)),
            child: child!,
          ),
          home: Scaffold(body: child),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return container;
  }

  /// The menu's own item for row s1 as it stands.
  Future<DesktopMenuItem<String>?> itemFor(
    WidgetTester tester, {
    bool offered = true,
    Session Function(Session row)? as,
    bool resuming = false,
  }) async {
    DesktopMenuItem<String>? found;
    final container = await pump(
      tester,
      offered: offered,
      child: Consumer(
        builder: (context, ref, _) {
          ref.watch(sessionsStartingProvider);
          final row = db.server.sessionRows.getById('s1')!;
          found =
              sessionMenuItems(ref, as?.call(row) ?? row, terminals: const [])
                  .whereType<DesktopMenuItem<String>>()
                  .where((i) => i.value == 'move-form')
                  .firstOrNull;
          return const SizedBox.shrink();
        },
      ),
    );
    if (resuming) {
      container.read(sessionsStartingProvider.notifier).add('s1');
      await tester.pump();
      // The providers that build read are let go on a timer of their own.
      await tester.pump(const Duration(milliseconds: 1));
    }
    return found;
  }

  testWidgets('a terminal session is offered its chat, and a chat its '
      'terminal', (tester) async {
    final toChat = await itemFor(tester);
    expect(toChat!.label, 'Move to Chat');
    expect(toChat.enabled, isTrue);

    runOn('acp');
    final toTerminal = await itemFor(tester);
    expect(toTerminal!.label, 'Move to Terminal');
    expect(toTerminal.enabled, isTrue);
  });

  testWidgets('a form that is not installed, one that keeps its own '
      'conversations, a busy agent and a resume each say so, disabled', (
    tester,
  ) async {
    Future<void> says(String why, {bool resuming = false}) async {
      final item = await itemFor(tester, resuming: resuming);
      expect(item!.label, 'Move to Chat — $why');
      expect(item.enabled, isFalse);
    }

    runOn('cx');
    await says('not installed here');
    runOn('ag');
    await says('keeps its own conversations');
    runOn('cc');
    runs = true;
    activity = AgentActivityStatus.working;
    await says('agent working…');
    activity = AgentActivityStatus.awaitingApproval;
    await says('waiting for you');
    activity = AgentActivityStatus.idle;
    await says('resuming…', resuming: true);
  });

  testWidgets('a stopped session whose last report said working can move', (
    tester,
  ) async {
    activity = AgentActivityStatus.working;
    expect((await itemFor(tester))!.enabled, isTrue);
  });

  testWidgets('it is left out for an agent with one form, an archived '
      'session, and a server that cannot', (tester) async {
    expect(await itemFor(tester, offered: false), isNull);
    expect(
      await itemFor(
        tester,
        as: (row) => row.copyWith(archivedAt: DateTime.utc(2026)),
      ),
      isNull,
    );
    runOn('gr');
    expect(await itemFor(tester), isNull);
  });

  Widget mover() => Consumer(
    builder: (context, ref, _) => TextButton(
      onPressed: () => moveSessionFormFromUi(
        context,
        ref,
        db.server.sessionRows.getById('s1')!,
      ),
      child: const Text('move'),
    ),
  );

  testWidgets('a stopped session moves without asking, and the result is '
      'said', (tester) async {
    await pump(tester, child: mover());
    await tester.tap(find.text('move'));
    await tester.pumpAndSettle();
    expect(server.sessionWork.formSwitches.single.form, AgentRunForm.chat);
    expect(find.textContaining('goes on in the chat'), findsOneWidget);
  });

  testWidgets('a running one asks first; Cancel moves nothing', (tester) async {
    runs = true;
    await pump(tester, child: mover());
    await tester.tap(find.text('move'));
    await tester.pumpAndSettle();
    expect(find.textContaining('same conversation'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(server.sessionWork.formSwitches, isEmpty);

    await tester.tap(find.text('move'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Move to Chat'));
    await tester.pumpAndSettle();
    expect(server.sessionWork.formSwitches, hasLength(1));
  });

  testWidgets('a refusal is said in the server\'s words', (tester) async {
    server.sessionWork.formSwitchRefusesWith =
        'Claude Code did not start as a chat. It is still on its conversation.';
    await pump(tester, child: mover());
    await tester.tap(find.text('move'));
    await tester.pumpAndSettle();
    expect(find.textContaining('still on its conversation'), findsOneWidget);
  });

  for (final (name, size, scale) in [
    ('a 360 px phone', const Size(360, 780), 1.0),
    ('a 360 px phone at text scale 1.6', const Size(360, 780), 1.6),
    ('a wide desktop', const Size(1440, 900), 1.0),
    ('a wide desktop at text scale 1.6', const Size(1440, 900), 1.6),
  ]) {
    testWidgets('on $name the session sheet and the bar\'s ⋯ both hold it, '
        'with no overflow, its reason too', (tester) async {
      await pump(
        tester,
        size: size,
        textScale: scale,
        child: const SingleChildScrollView(
          child: SessionFactList(sessionId: 's1'),
        ),
      );
      expect(
        find.byKey(const ValueKey('session-list:move-form')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);

      for (final installation in ['cc', 'ag']) {
        runOn(installation);
        await pump(
          tester,
          size: size,
          textScale: scale,
          child: const Align(
            alignment: Alignment.topLeft,
            child: SessionMoreButton(sessionId: 's1'),
          ),
        );
        await tester.tap(find.byKey(const ValueKey('session-more')));
        await tester.pumpAndSettle();
        final button = find.byKey(const ValueKey('session-move-form'));
        expect(button, findsOneWidget);
        expect(
          tester.widget<TextButton>(button).onPressed == null,
          installation == 'ag',
        );
        expect(tester.takeException(), isNull);
        // The card stays open across a re-pump otherwise.
        await tester.pumpWidget(const SizedBox.shrink());
      }
    });
  }
}
