import 'package:agent_cli/read.dart' show TranscriptMessage;
import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/features/sessions/application/session_actions.dart';
import 'package:karmashala/src/features/sessions/domain/message_reply.dart';
import 'package:karmashala/src/features/sessions/presentation/chat_transcript.dart';
import 'package:karmashala/src/features/sessions/presentation/reply_quote.dart';
import 'package:karmashala/src/features/sessions/presentation/session_transcript_view.dart';
import 'package:karmashala_ui/theme.dart';
import 'package:karmashala_ui/tokens.dart';

import '../../support/fixtures.dart';
import '../../support/window_matrix.dart';
import 'chat_cards_support.dart';

/// Replying to one message: the action on each message, the chip over the
/// box, the quote the agent is sent, and the sent bubble's way back to it.
void main() {
  const toDone = MessageReply(author: ReplyAuthor.agent, excerpt: 'Done.');

  Widget chat(
    List<ChatMessage> messages, {
    void Function(MessageReply reply)? onReply,
    bool touch = false,
  }) {
    final density = touch ? UiDensity.touch : UiDensity.pointer;
    return MaterialApp(
      theme: density.themeFor(AppTheme.dark()),
      home: UiDensityScope(
        density: density,
        child: Scaffold(
          body: ChatTranscriptView(
            messages: messages,
            turn: TranscriptTurn.idle,
            onReply: onReply,
          ),
        ),
      ),
    );
  }

  final reply = find.byKey(const ValueKey('chat-reply'));
  final quote = find.byType(ReplyQuote);

  group('each message', () {
    const messages = [
      ChatMessage(role: 'user', text: 'Add a test'),
      ChatMessage(role: 'agent', text: 'Done.'),
    ];

    testWidgets('of the agent or the person can be replied to', (tester) async {
      final asked = <MessageReply>[];
      await tester.pumpWidget(chat(messages, onReply: asked.add));
      expect(reply, findsNWidgets(2));
      await tester.tap(reply.first);
      await tester.tap(reply.last);
      expect(asked, const [
        MessageReply(author: ReplyAuthor.person, excerpt: 'Add a test'),
        toDone,
      ]);
    });

    testWidgets('offers none where nothing can be sent', (tester) async {
      await tester.pumpWidget(chat(messages));
      expect(reply, findsNothing);
    });

    testWidgets('replying to a reply quotes its own words', (tester) async {
      final asked = <MessageReply>[];
      await tester.pumpWidget(
        chat([
          ...messages,
          ChatMessage(role: 'user', text: toDone.render('Why?')),
        ], onReply: asked.add),
      );
      await tester.tap(reply.last);
      expect(asked.single.excerpt, 'Why?');
    });

    testWidgets('on a phone: Reply shows on a tap, and in a long press\'s '
        'menu', (tester) async {
      final asked = <MessageReply>[];
      await tester.pumpWidget(chat(messages, onReply: asked.add, touch: true));
      expect(reply, findsNothing);
      await tester.tap(find.text('Done.'));
      await tester.pumpAndSettle();
      expect(tester.getSize(reply).height, greaterThanOrEqualTo(Touch.target));
      await tester.tap(reply);
      expect(asked, [toDone]);

      final press = await tester.startGesture(
        tester.getCenter(find.text('Add a test')),
      );
      await tester.pump(kLongPressTimeout * 2);
      await press.up();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Reply'));
      await tester.pumpAndSettle();
      expect(asked.last.excerpt, 'Add a test');
    });
  });

  group('a sent reply', () {
    testWidgets('draws the quote as a chip over its words', (tester) async {
      await tester.pumpWidget(
        chat([
          const ChatMessage(role: 'agent', text: 'Done.'),
          ChatMessage(role: 'user', text: toDone.render('Why?')),
        ]),
      );
      expect(quote, findsOneWidget);
      expect(tester.widget<ReplyQuote>(quote).reply, toDone);
      expect(find.text('Why?'), findsOneWidget);
      expect(find.textContaining('Replying to your message'), findsNothing);
    });

    testWidgets('a tap goes back to the message, past what is loaded', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(900, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      const original = MessageReply(
        author: ReplyAuthor.agent,
        excerpt: 'The original answer',
      );
      await tester.pumpWidget(
        chat([
          const ChatMessage(role: 'agent', text: 'The **original** answer'),
          for (var i = 0; i < 90; i++)
            ChatMessage(
              role: i.isEven ? 'user' : 'agent',
              text: 'Message $i\n\nwith a second paragraph',
            ),
          ChatMessage(role: 'user', text: original.render('About this')),
        ]),
      );
      await tester.pumpAndSettle();
      expect(find.text('The original answer'), findsNothing);
      await tester.tap(quote);
      await tester.pumpAndSettle();
      final row = find.text('The original answer');
      expect(row, findsOneWidget);
      expect(tester.getRect(row).top, inInclusiveRange(0, 700));
      // The highlight's own timer.
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('says so when the message is not here', (tester) async {
      await tester.pumpWidget(
        chat([ChatMessage(role: 'user', text: toDone.render('Why?'))]),
      );
      await tester.tap(quote);
      await tester.pump();
      expect(find.byType(SnackBar), findsOneWidget);
    });
  });

  for (final kind in ChatCardSession.values) {
    group('in a ${kind.name} session', () {
      late _Sends actions;

      Future<ChatCardHarness> open(WidgetTester tester) async {
        final sends = actions = _Sends();
        final harness = await ChatCardHarness.open(
          kind,
          messages: [
            TranscriptMessage(role: 'user', text: 'Add a test', at: testTime),
            TranscriptMessage(role: 'agent', text: 'Done.', at: testTime),
          ],
          overrides: [
            sessionActionsProvider.overrideWith((ref) => _Actions(ref, sends)),
          ],
        );
        addTearDown(harness.dispose);
        await harness.pump(tester);
        return harness;
      }

      testWidgets('the chip sits over the box, and Send takes it along', (
        tester,
      ) async {
        await open(tester);
        await tester.tap(reply.last);
        await tester.pumpAndSettle();
        expect(tester.widget<ReplyQuote>(quote).reply, toDone);
        expect(
          tester.getBottomLeft(quote).dy,
          lessThanOrEqualTo(tester.getTopLeft(find.byType(TextField)).dy),
        );

        await tester.enterText(find.byType(TextField), 'Why?');
        await tester.tap(find.byTooltip(RegExp('^Send')));
        await tester.pumpAndSettle();
        expect(actions.sent, [toDone.render('Why?')]);
        expect(quote, findsNothing);
      });

      testWidgets('it can be dismissed, and a failed send keeps it', (
        tester,
      ) async {
        await open(tester);
        await tester.tap(reply.last);
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('Cancel the reply'));
        await tester.pumpAndSettle();
        expect(quote, findsNothing);

        await tester.tap(reply.last);
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), 'Why?');
        actions.refuse = true;
        await tester.tap(find.byTooltip(RegExp('^Send')));
        await tester.pumpAndSettle();
        expect(quote, findsOneWidget);
        expect(find.text('Why?'), findsOneWidget);
      });

      testWidgets('it waits with the draft while the chat is closed', (
        tester,
      ) async {
        final harness = await open(tester);
        await tester.tap(reply.last);
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), 'Why?');
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: harness.container,
            child: const SizedBox(),
          ),
        );
        await harness.pump(tester);
        expect(tester.widget<ReplyQuote>(quote).reply, toDone);
        expect(find.text('Why?'), findsOneWidget);
      });
    });
  }

  testWidgets('every action stays in a side panel at text 1.6', (tester) async {
    const width = 280.0;
    tester.view.physicalSize = const Size(width, 700);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1.6;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(),
        home: Scaffold(
          body: ChatTranscriptView(
            messages: [
              ChatMessage(role: 'user', text: 'Add a test', at: testTime),
              ChatMessage(role: 'agent', text: 'Done.', at: testTime),
            ],
            turn: TranscriptTurn.idle,
            onReply: (_) {},
            onSaveNote: (_, _) {},
            turnActions: TranscriptTurnActions(
              onRetry: (_) {},
              onEdit: (_) {},
              onFork: (_) {},
              onRewind: (_) {},
            ),
          ),
        ),
      ),
    );
    final actions = find.byType(IconButton).evaluate().toList();
    expect(actions.length, greaterThanOrEqualTo(12));
    for (final action in actions) {
      final rect = tester.getRect(find.byElementPredicate((e) => e == action));
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.right, lessThanOrEqualTo(width));
    }
  });

  testWidgets('Edit and resend puts the reply back with its words', (
    tester,
  ) async {
    final harness = await ChatCardHarness.open(
      ChatCardSession.acp,
      messages: [
        TranscriptMessage(role: 'agent', text: 'Done.', at: testTime),
        TranscriptMessage(
          role: 'user',
          text: toDone.render('Why?'),
          at: testTime,
        ),
      ],
    );
    addTearDown(harness.dispose);
    await harness.pump(tester);
    await tester.tap(find.byKey(const ValueKey('chat-turn-edit')));
    await tester.pumpAndSettle();
    expect(quote, findsNWidgets(2), reason: 'the bubble\'s and the box\'s');
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'Why?',
    );
  });

  testWidgets('fits a phone at text 1.6 and a desktop', (tester) async {
    const long = MessageReply(
      author: ReplyAuthor.agent,
      excerpt:
          'A long first line that says what was done and why, over more words '
          'than a phone has room for on a line',
    );
    for (final touch in [true, false]) {
      final density = touch ? UiDensity.touch : UiDensity.pointer;
      final harness = await ChatCardHarness.open(
        ChatCardSession.acp,
        messages: [
          TranscriptMessage(role: 'agent', text: long.excerpt, at: testTime),
          TranscriptMessage(
            role: 'user',
            text: long.render('Why?'),
            at: testTime,
          ),
          TranscriptMessage(role: 'agent', text: 'Done.', at: testTime),
        ],
      );
      addTearDown(harness.dispose);
      await expectSurvivesWindowMatrix(
        tester,
        because: 'the chip shares the composer\'s card',
        matrix: phoneToDesktopMatrix,
        checkFocus: false,
        warmUp: (tester) async {
          await tester.pumpAndSettle();
          if (touch) {
            await tester.tap(find.text('Done.'));
            await tester.pumpAndSettle();
          }
          await tester.tap(reply.last, warnIfMissed: false);
          await tester.pumpAndSettle();
          expect(quote, findsNWidgets(2));
        },
        build: () => UncontrolledProviderScope(
          key: UniqueKey(),
          container: harness.container,
          child: MaterialApp(
            theme: density.themeFor(AppTheme.dark()),
            home: UiDensityScope(
              density: density,
              child: const Scaffold(
                body: SessionTranscriptView(sessionId: 's1'),
              ),
            ),
          ),
        ),
      );
    }
  });
}

/// What was sent, kept over the provider's rebuilds.
class _Sends {
  final sent = <String>[];
  bool refuse = false;
}

class _Actions extends SessionActions {
  _Actions(super.ref, this.sends);

  final _Sends sends;

  @override
  Future<void> continueSession(
    String sessionId,
    String text, {
    String? requestId,
  }) async {
    if (sends.refuse) throw StateError('Nothing runs it.');
    sends.sent.add(text);
  }
}
