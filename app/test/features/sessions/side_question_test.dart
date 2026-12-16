import 'package:agent_cli/descriptors.dart';
import 'package:agent_cli/read.dart' show TranscriptMessage;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/app/shell/side_panel_state.dart';
import 'package:karmashala/src/features/explorer/application/session_context.dart';
import 'package:karmashala/src/features/sessions/application/session_handoff_service.dart';
import 'package:karmashala/src/features/sessions/application/session_launcher.dart';
import 'package:karmashala/src/features/sessions/application/session_providers.dart';
import 'package:karmashala/src/features/sessions/application/side_questions.dart';
import 'package:karmashala/src/features/sessions/domain/message_reply.dart';
import 'package:karmashala/src/features/sessions/presentation/reply_quote.dart';
import 'package:karmashala/src/features/sessions/presentation/session_transcript_view.dart';
import 'package:karmashala/src/features/sessions/presentation/side_question_panel.dart';
import 'package:karmashala/src/features/terminal/application/terminal_sessions_controller.dart';
import 'package:karmashala_session/lineage.dart'
    show HandoffSourceBrief, SessionLink;
import 'package:karmashala_session/session.dart';
import 'package:karmashala_ui/theme.dart';
import 'package:karmashala_ui/tokens.dart';

import '../../support/fixtures.dart';
import '../../support/window_matrix.dart';
import 'chat_cards_support.dart';

/// **A question beside the conversation**: it forks the session at where it
/// stands, with the question as the fork's opening prompt, and is read in the
/// side panel or a sheet. The main thread is left as it was.
void main() {
  late _Forks forks;

  Future<ChatCardHarness> open({
    ChatCardSession kind = ChatCardSession.terminalCli,
  }) async {
    final asked = forks = _Forks();
    final harness = await ChatCardHarness.open(
      kind,
      messages: [
        TranscriptMessage(role: 'user', text: 'Add a test', at: testTime),
        TranscriptMessage(role: 'agent', text: 'Done.', at: testTime),
      ],
      overrides: [
        panelSessionIdProvider.overrideWithValue('s1'),
        sessionHandoffServiceProvider.overrideWith(
          (ref) => _Handoffs(ref, asked),
        ),
      ],
    );
    addTearDown(harness.dispose);
    return harness;
  }

  Widget app(
    ChatCardHarness harness, {
    bool touch = false,
    bool docked = true,
  }) {
    final density = touch ? UiDensity.touch : UiDensity.pointer;
    return UncontrolledProviderScope(
      key: ValueKey((touch, docked)),
      container: harness.container,
      child: MaterialApp(
        theme: density.themeFor(AppTheme.dark()),
        home: UiDensityScope(
          density: density,
          child: Scaffold(
            body: Row(
              children: [
                const Expanded(child: SessionTranscriptView(sessionId: 's1')),
                if (docked)
                  Consumer(
                    builder: (context, ref, _) =>
                        ref.watch(sidePanelProvider) ==
                            SidePanelSurface.sideQuestion
                        ? const SizedBox(
                            width: 360,
                            child: SideQuestionSurface(),
                          )
                        : const SizedBox.shrink(),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void size(WidgetTester tester, Size size) {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  final panel = find.byType(SideQuestionPanel);
  Finder inPanel(Finder matching) =>
      find.descendant(of: panel, matching: matching);
  final box = inPanel(find.byType(TextField));
  final aside = find.byKey(const ValueKey('chat-turn-aside'));

  Future<void> ask(WidgetTester tester, String question) async {
    await tester.enterText(box, question);
    await tester.tap(inPanel(find.byTooltip(RegExp('^Send'))));
    await tester.pumpAndSettle();
  }

  testWidgets('on a desktop it is asked in the docked panel, about the '
      'message it was opened from, and answered there', (tester) async {
    size(tester, const Size(1440, 900));
    final harness = await open();
    await tester.pumpWidget(app(harness));
    await tester.pumpAndSettle();
    final tabs = harness.container
        .read(terminalSessionsControllerProvider)
        .tabs
        .length;

    await tester.tap(aside.last);
    await tester.pumpAndSettle();
    expect(
      harness.container.read(sidePanelProvider),
      SidePanelSurface.sideQuestion,
    );
    const about = MessageReply(author: ReplyAuthor.agent, excerpt: 'Done.');
    expect(
      tester.widget<ReplyQuote>(inPanel(find.byType(ReplyQuote))).reply,
      about,
    );

    await ask(tester, 'What is a fork?');
    expect(forks.asked.single.sessionId, 's1');
    expect(forks.asked.single.openTab, isFalse);
    final split = splitReply(forks.asked.single.instruction);
    expect(split.reply, about);
    expect(split.rest, 'What is a fork?\n\n$kSideQuestionNote');

    final chat = inPanel(find.byType(SessionTranscriptView));
    expect(tester.widget<SessionTranscriptView>(chat).sessionId, 'side-1');
    expect(
      harness.container.read(terminalSessionsControllerProvider).tabs,
      hasLength(tabs),
      reason: 'no main tab was opened',
    );
    expect(inPanel(aside), findsNothing, reason: 'no side of a side');
  });

  testWidgets('the fork the server starts opens no tab', (tester) async {
    final harness = await ChatCardHarness.open(
      ChatCardSession.terminalCli,
      messages: const [],
    );
    addTearDown(harness.dispose);
    final container = harness.container;
    int tabs() =>
        container.read(terminalSessionsControllerProvider).tabs.length;
    final before = tabs();
    await container
        .read(sideQuestionsProvider.notifier)
        .ask('s1', 'What is a fork?');
    final fork = container.read(sideQuestionsProvider)['s1']!.sessionId!;
    expect(
      container.read(sessionsDataProvider).getById(fork)!.parentSessionId,
      's1',
    );
    expect(tabs(), before);
  });

  testWidgets('from the composer it takes the typed words with it', (
    tester,
  ) async {
    size(tester, const Size(1440, 900));
    final harness = await open();
    await tester.pumpWidget(app(harness));
    await tester.pumpAndSettle();
    final main = find.byType(TextField);
    await tester.enterText(main, 'What is a fork?');
    await tester.tap(find.byKey(const ValueKey('composer-aside')));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(box).controller!.text, 'What is a fork?');
    expect(tester.widget<TextField>(main.first).controller!.text, isEmpty);
  });

  testWidgets('a fork that fails says why and keeps the question', (
    tester,
  ) async {
    size(tester, const Size(1440, 900));
    final harness = await open();
    await tester.pumpWidget(app(harness));
    await tester.pumpAndSettle();
    await tester.tap(aside.last);
    await tester.pumpAndSettle();
    forks.refuse = 'No room for another agent.';
    await ask(tester, 'What is a fork?');
    expect(inPanel(find.textContaining('No room for')), findsOneWidget);
    expect(tester.widget<TextField>(box).controller!.text, 'What is a fork?');
    expect(inPanel(find.byType(SessionTranscriptView)), findsNothing);
  });

  testWidgets('an agent that cannot fork says so, and keeps the words where '
      'they were', (tester) async {
    size(tester, const Size(1440, 900));
    final harness = await open(kind: ChatCardSession.acp);
    await tester.pumpWidget(app(harness));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'What is a fork?');
    await tester.tap(find.byKey(const ValueKey('composer-aside')));
    await tester.pumpAndSettle();
    expect(inPanel(find.textContaining('no verified way to fork')), findsOne);
    expect(box, findsNothing);
    expect(find.text('What is a fork?'), findsOneWidget);
  });

  testWidgets('on a phone it is a sheet, opened from the turn\'s menu or "+"', (
    tester,
  ) async {
    size(tester, const Size(390, 844));
    final harness = await open();
    await tester.pumpWidget(app(harness, touch: true, docked: false));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Done.'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('chat-turn-more')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ask on the side'));
    await tester.pumpAndSettle();
    expect(panel, findsOneWidget);
    expect(harness.container.read(sidePanelProvider), isNull);
    await ask(tester, 'What is a fork?');
    expect(inPanel(find.byType(SessionTranscriptView)), findsOneWidget);

    await tester.tapAt(const Offset(20, 20));
    await tester.pumpAndSettle();
    expect(panel, findsNothing);
    await tester.tap(find.byKey(const ValueKey('composer-tools')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('composer-tool-aside')));
    await tester.pumpAndSettle();
    expect(
      inPanel(find.byType(SessionTranscriptView)),
      findsOneWidget,
      reason: 'the open question is still there',
    );
  });

  testWidgets('End and archive puts it away; Ask another starts afresh', (
    tester,
  ) async {
    size(tester, const Size(1440, 900));
    final harness = await open();
    await tester.pumpWidget(app(harness));
    await tester.pumpAndSettle();
    await tester.tap(aside.last);
    await tester.pumpAndSettle();
    await ask(tester, 'What is a fork?');

    await tester.tap(find.byKey(const ValueKey('side-question-another')));
    await tester.pumpAndSettle();
    expect(inPanel(find.byType(SessionTranscriptView)), findsNothing);
    await ask(tester, 'And a branch?');

    await tester.tap(find.byKey(const ValueKey('side-question-archive')));
    await tester.pumpAndSettle();
    final confirm = find.text('End session');
    if (confirm.evaluate().isNotEmpty) {
      await tester.tap(confirm);
      await tester.pumpAndSettle();
    }
    final sessions = harness.container.read(sessionsDataProvider);
    expect(sessions.getById('side-2')!.isArchived, isTrue);
    expect(sessions.getById('s1')!.isArchived, isFalse);
    expect(harness.container.read(sidePanelProvider), isNull);
  });

  testWidgets('fits a phone at text 1.6 and a desktop, asked or not', (
    tester,
  ) async {
    for (final touch in [true, false]) {
      for (final asked in [false, true]) {
        final harness = await open();
        final density = touch ? UiDensity.touch : UiDensity.pointer;
        harness.container
            .read(sideQuestionsProvider.notifier)
            .begin(
              's1',
              about: const MessageReply(
                author: ReplyAuthor.agent,
                excerpt: 'A long line that says what was done, and then why',
              ),
            );
        if (asked) {
          await harness.container
              .read(sideQuestionsProvider.notifier)
              .ask('s1', 'What is a fork?');
        }
        await expectSurvivesWindowMatrix(
          tester,
          because: 'the panel is as narrow as a phone',
          matrix: phoneToDesktopMatrix,
          checkFocus: false,
          build: () => UncontrolledProviderScope(
            key: UniqueKey(),
            container: harness.container,
            child: MaterialApp(
              theme: density.themeFor(AppTheme.dark()),
              home: UiDensityScope(
                density: density,
                child: Scaffold(
                  body: SideQuestionPanel(sessionId: 's1', onClose: () {}),
                ),
              ),
            ),
          ),
        );
      }
    }
  });
}

/// What was asked to fork, kept over the provider's rebuilds.
class _Forks {
  final asked = <({String sessionId, String instruction, bool openTab})>[];
  String? refuse;
}

/// Forks by starting a plain row, as the server's answer would.
class _Handoffs extends SessionHandoffService {
  _Handoffs(this.ref, this.forks) : super(ref);

  final Ref ref;
  final _Forks forks;

  @override
  Future<SessionLaunchResult> forkSession({
    required String sessionId,
    String instruction = '',
    List<String> unresolvedTasks = const [],
    bool intoNewWorktree = false,
    PermissionSelection? permissionMode,
    HandoffSourceBrief? sourceBrief,
    bool openTab = true,
  }) async {
    if (forks.refuse case final why?) throw StateError(why);
    forks.asked.add((
      sessionId: sessionId,
      instruction: instruction,
      openTab: openTab,
    ));
    final sessions = ref.read(sessionsDataProvider);
    final parent = sessions.getById(sessionId)!;
    final row = Session(
      id: 'side-${forks.asked.length}',
      repositoryId: parent.repositoryId,
      agentInstallationId: parent.agentInstallationId,
      title: '${parent.title} (fork)',
      useWorktree: false,
      status: SessionStatus.completed,
      createdAt: testTime,
      parentSessionId: sessionId,
      parentLink: SessionLink.fork,
    );
    sessions.insert(row);
    return SessionLaunchResult(session: row);
  }
}
