import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/features/sessions/presentation/chat_transcript.dart';
import 'package:karmashala_ui/theme.dart';

/// **Markers to jump between your messages** (owner, 2026-12-10: "markers to
/// jump between messages", as the ChatGPT desktop app has). A rail on the
/// chat's right edge, one tick per message the person sent; hovering it lists
/// them, a click lands that message at the top of the view, and Alt+↑/↓ step
/// between them. A phone, with no hover, has a button and a sheet.
void main() {
  final t0 = DateTime.utc(2026, 12, 10, 9);

  /// [turns] turns: the person asks, the agent answers at length.
  List<ChatMessage> conversation(int turns, {int paragraphs = 12}) => [
    for (var i = 0; i < turns; i++) ...[
      ChatMessage(
        role: 'user',
        text: 'Ask number $i\nwith a second line',
        at: t0.add(Duration(minutes: i)),
      ),
      ChatMessage(
        role: 'agent',
        text: List.generate(
          paragraphs,
          (p) => 'Answer $i, paragraph $p, long enough to wrap a line.',
        ).join('\n\n'),
        at: t0.add(Duration(minutes: i, seconds: 30)),
      ),
    ],
  ];

  Future<void> pump(
    WidgetTester tester,
    List<ChatMessage> messages, {
    Size size = const Size(1200, 900),
    TargetPlatform platform = TargetPlatform.windows,
    double textScale = 1,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark().copyWith(platform: platform),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: Scaffold(
          body: ChatTranscriptView(
            messages: messages,
            // The composer sits here; the keys are pressed in it.
            footer: const TextField(key: ValueKey('composer')),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  final rail = find.byKey(const ValueKey('chat-markers-rail'));
  final panel = find.byKey(const ValueKey('chat-markers-list'));

  Rect viewport(WidgetTester tester) =>
      tester.getRect(find.byType(Scrollable).first);

  /// Where the top of the message that starts "Ask number [i]" sits, below
  /// the top of the chat.
  double topOfAsk(WidgetTester tester, int i) =>
      tester
          .getRect(
            find
                .descendant(
                  of: find.byKey(const ValueKey('chat-transcript-list')),
                  matching: find.textContaining(RegExp('Ask number $i\\b')),
                )
                .first,
          )
          .top -
      viewport(tester).top;

  /// The row for ask [i] in the list, scrolled to: the list builds lazily.
  Future<Finder> listed(WidgetTester tester, int i) async {
    final row = find.descendant(
      of: panel,
      matching: find.text('Ask number $i'),
    );
    await tester.scrollUntilVisible(
      row,
      40,
      scrollable: find.descendant(of: panel, matching: find.byType(Scrollable)),
    );
    return row;
  }

  Future<TestGesture> hoverRail(WidgetTester tester) async {
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(rail));
    await tester.pumpAndSettle();
    return mouse;
  }

  testWidgets('one marker per message the person sent; none for one', (
    tester,
  ) async {
    await pump(tester, conversation(1));
    expect(rail, findsNothing);

    await pump(tester, conversation(12));
    expect(rail, findsOneWidget);
    await hoverRail(tester);
    expect(panel, findsOneWidget);
    // Each listed by its first line, never the agent's words.
    for (final i in [11, 6, 0]) {
      expect(await listed(tester, i), findsOneWidget);
    }
    expect(
      find.descendant(of: panel, matching: find.textContaining('Answer')),
      findsNothing,
    );
  });

  testWidgets('the list opens over the ticks alone, not down the whole edge', (
    tester,
  ) async {
    await pump(tester, conversation(3));
    final ticks = tester.getRect(rail);
    final view = viewport(tester);
    expect(ticks.height, lessThan(100));

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: Offset.zero);
    for (final y in [view.top + 60, ticks.top - 20, ticks.bottom + 20]) {
      await mouse.moveTo(Offset(ticks.center.dx, y));
      await tester.pumpAndSettle();
      expect(panel, findsNothing, reason: 'at $y');
    }
    await mouse.moveTo(ticks.center);
    await tester.pumpAndSettle();
    expect(panel, findsOneWidget);

    // On to the list and a row in it: still open.
    await mouse.moveTo(tester.getCenter(panel));
    await tester.pumpAndSettle();
    expect(panel, findsOneWidget);
    await mouse.moveTo(Offset(ticks.center.dx, view.top + 60));
    await tester.pumpAndSettle(const Duration(seconds: 1));
    expect(panel, findsNothing);
  });

  testWidgets('a background run\'s notice is not a message of theirs', (
    tester,
  ) async {
    await pump(tester, [
      ...conversation(2),
      const ChatMessage(
        role: 'user',
        text:
            '<task-notification>\n<task-id>b1</task-id>\n'
            '<summary>Build finished</summary>\n</task-notification>',
      ),
    ]);
    await hoverRail(tester);
    expect(
      find.descendant(of: panel, matching: find.byType(InkWell)),
      findsNWidgets(2),
    );
    expect(
      find.descendant(
        of: panel,
        matching: find.textContaining('task-notification'),
      ),
      findsNothing,
    );
  });

  testWidgets('a click lands that message at the top of the view', (
    tester,
  ) async {
    await pump(tester, conversation(12));
    await hoverRail(tester);
    await tester.tap(await listed(tester, 3));
    await tester.pumpAndSettle();

    final top = topOfAsk(tester, 3);
    expect(top, greaterThanOrEqualTo(0));
    expect(top, lessThan(48));
    // And it stays there: nothing pulls the reader back to the end.
    await tester.pump(const Duration(seconds: 1));
    expect(topOfAsk(tester, 3), top);
  });

  testWidgets('Alt+Up and Alt+Down step between the person\'s messages', (
    tester,
  ) async {
    await pump(tester, conversation(12, paragraphs: 40));
    await tester.tap(find.byKey(const ValueKey('composer')));
    await tester.pumpAndSettle();
    // From the end: the latest ask first, then the one before it.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(topOfAsk(tester, 11), lessThan(48));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(topOfAsk(tester, 10), lessThan(48));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(topOfAsk(tester, 11), lessThan(48));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
  });

  testWidgets('a phone has a button and a sheet, not a rail', (tester) async {
    await pump(
      tester,
      conversation(8),
      size: const Size(360, 740),
      platform: TargetPlatform.android,
      textScale: 1.6,
    );
    expect(rail, findsNothing);
    await tester.tap(find.byKey(const ValueKey('chat-markers-button')));
    await tester.pumpAndSettle();
    expect(panel, findsOneWidget);
    await tester.tap(await listed(tester, 7));
    await tester.pumpAndSettle();
    expect(panel, findsNothing);
    expect(topOfAsk(tester, 7), lessThan(80));
    expect(tester.takeException(), isNull);
  });

  testWidgets('the rail and its list fit a narrow desktop pane at 1.6', (
    tester,
  ) async {
    await pump(
      tester,
      conversation(80),
      size: const Size(640, 500),
      textScale: 1.6,
    );
    await hoverRail(tester);
    expect(panel, findsOneWidget);
    expect(tester.takeException(), isNull);
    final room = viewport(tester);
    final list = tester.getRect(panel);
    expect(list.left, greaterThanOrEqualTo(room.left));
    expect(list.bottom, lessThanOrEqualTo(room.bottom + 0.5));
  });
}
