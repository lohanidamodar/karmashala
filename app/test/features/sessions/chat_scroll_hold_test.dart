import 'package:agent_cli/stream.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/features/sessions/presentation/chat_transcript.dart';
import 'package:karmashala_ui/theme.dart';

/// **Scrolled up, nothing moves the reader.** New messages, a growing
/// stream, a row above them changing height: the message being read stays
/// where it is on screen until the reader goes back down themselves.
void main() {
  void size(WidgetTester tester, Size logical) {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = logical;
    addTearDown(tester.view.reset);
  }

  Widget view(
    List<ChatMessage> messages, {
    MessageDetailBuilder? detail,
    TranscriptTurn turn = TranscriptTurn.unknown,
    double textScale = 1,
  }) => MaterialApp(
    theme: AppTheme.dark(),
    home: MediaQuery(
      data: MediaQueryData(textScaler: TextScaler.linear(textScale)),
      child: Scaffold(
        body: ChatTranscriptView(
          messages: messages,
          detailBuilder: detail,
          turn: turn,
        ),
      ),
    ),
  );

  // Rows of different heights, as a real conversation has.
  ChatMessage said(int i) => ChatMessage(
    role: i.isEven ? 'user' : 'agent',
    text: 'turn $i${'\nline' * (i % 4)}',
  );

  List<ChatMessage> conversation(int n) => [
    for (var i = 0; i < n; i++) said(i),
  ];

  ChatMessage tool(int i, {bool pending = false}) => ChatMessage(
    role: 'tool',
    text: 'Read',
    pending: pending,
    tool: ToolActivity(name: 'Read', subject: 'file$i.dart', output: 'done'),
  );

  Finder text(String value) => find.textContaining(value, findRichText: true);

  ScrollPosition position(WidgetTester tester) =>
      tester.state<ScrollableState>(find.byType(Scrollable).first).position;

  /// Scrolls [label] to the top of the view, the way a reader leaves the end.
  Future<Offset> readAt(WidgetTester tester, String label) async {
    await tester.scrollUntilVisible(
      text(label),
      -200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pump(const Duration(seconds: 2));
    await tester.ensureVisible(text(label).first);
    await tester.pump();
    final pos = position(tester);
    expect(pos.pixels, lessThan(pos.maxScrollExtent - 100));
    return tester.getTopLeft(text(label).first);
  }

  for (final (name, viewport, scale) in const [
    ('desktop', Size(1440, 900), 1.0),
    ('phone', Size(360, 760), 1.6),
  ]) {
    group('$name: scrolled up, the reader stays put', () {
      testWidgets('while new messages arrive', (tester) async {
        size(tester, viewport);
        var messages = conversation(60);
        await tester.pumpWidget(view(messages, textScale: scale));
        await tester.pump();
        final before = await readAt(tester, 'turn 30');
        for (var i = 60; i < 75; i++) {
          messages = [...messages, said(i)];
          await tester.pumpWidget(view(messages, textScale: scale));
          await tester.pump();
          expect(tester.getTopLeft(text('turn 30').first), before);
        }
        expect(find.byTooltip('Jump to latest'), findsOneWidget);
        expect(find.text('15'), findsOneWidget, reason: 'the count of new');
        // And they are all there below.
        await tester.tap(find.byTooltip('Jump to latest'));
        await tester.pump();
        await tester.pump();
        expect(text('turn 74'), findsOneWidget);
        expect(find.text('15'), findsNothing);
      });

      testWidgets('while a live run of tool calls grows below', (tester) async {
        size(tester, viewport);
        var messages = conversation(60);
        await tester.pumpWidget(
          view(messages, turn: TranscriptTurn.working, textScale: scale),
        );
        await tester.pump();
        final before = await readAt(tester, 'turn 30');
        for (var i = 0; i < 12; i++) {
          messages = [...messages, tool(i, pending: true)];
          await tester.pumpWidget(
            view(messages, turn: TranscriptTurn.working, textScale: scale),
          );
          await tester.pump();
          expect(tester.getTopLeft(text('turn 30').first), before);
        }
        // The turn ends: the live run settles into one folded row.
        await tester.pumpWidget(
          view(
            [...messages, said(99)],
            turn: TranscriptTurn.idle,
            textScale: scale,
          ),
        );
        await tester.pump();
        expect(tester.getTopLeft(text('turn 30').first), before);
      });

      testWidgets('while a row just above grows', (tester) async {
        size(tester, viewport);
        final messages = conversation(60);
        var grown = 0.0;
        Widget? detail(ChatMessage message, int ordinal) =>
            ordinal == 29 ? SizedBox(height: grown) : null;
        await tester.pumpWidget(
          view(messages, detail: detail, textScale: scale),
        );
        await tester.pump();
        final before = await readAt(tester, 'turn 30');
        for (var i = 1; i <= 5; i++) {
          grown = 60.0 * i;
          await tester.pumpWidget(
            view([...messages], detail: detail, textScale: scale),
          );
          await tester.pump();
          expect(tester.getTopLeft(text('turn 30').first), before);
        }
      });

      testWidgets('after earlier messages loaded above', (tester) async {
        size(tester, viewport);
        var messages = conversation(100);
        await tester.pumpWidget(view(messages, textScale: scale));
        await tester.pump();
        // To the top: the held page loads and anchors the list.
        position(tester).jumpTo(0);
        await tester.pump();
        await tester.pump();
        final before = await readAt(tester, 'turn 45');
        for (var i = 100; i < 110; i++) {
          messages = [...messages, said(i)];
          await tester.pumpWidget(view(messages, textScale: scale));
          await tester.pump();
          expect(tester.getTopLeft(text('turn 45').first), before);
        }
      });
    });
  }

  testWidgets('back at the bottom it follows new messages again', (
    tester,
  ) async {
    size(tester, const Size(1440, 900));
    var messages = conversation(60);
    await tester.pumpWidget(view(messages));
    await tester.pump();
    await readAt(tester, 'turn 30');
    messages = [...messages, said(60)];
    await tester.pumpWidget(view(messages));
    await tester.pump();
    await tester.tap(find.byTooltip('Jump to latest'));
    await tester.pump();
    await tester.pump();
    for (var i = 61; i < 66; i++) {
      messages = [...messages, said(i)];
      await tester.pumpWidget(view(messages));
      await tester.pump();
      await tester.pump();
    }
    final pos = position(tester);
    expect(pos.pixels, pos.maxScrollExtent);
    expect(find.byTooltip('Jump to latest'), findsNothing);
  });

  testWidgets('a toLatest signal, as sending gives, follows again', (
    tester,
  ) async {
    size(tester, const Size(390, 844));
    final toLatest = ValueNotifier<int>(0);
    addTearDown(toLatest.dispose);
    Widget sent(List<ChatMessage> messages) => MaterialApp(
      theme: AppTheme.dark(),
      home: Scaffold(
        body: ChatTranscriptView(messages: messages, toLatest: toLatest),
      ),
    );
    var messages = conversation(60);
    await tester.pumpWidget(sent(messages));
    await tester.pump();
    await readAt(tester, 'turn 30');
    toLatest.value++;
    messages = [...messages, said(60)];
    await tester.pumpWidget(sent(messages));
    await tester.pump();
    await tester.pump();
    final pos = position(tester);
    expect(pos.pixels, pos.maxScrollExtent);
    expect(text('turn 60'), findsOneWidget);
  });

  testWidgets('tool calls below do not count as new messages', (tester) async {
    size(tester, const Size(1440, 900));
    var messages = conversation(60);
    await tester.pumpWidget(view(messages, turn: TranscriptTurn.working));
    await tester.pump();
    await readAt(tester, 'turn 30');
    messages = [...messages, tool(1, pending: true), tool(2), said(61)];
    await tester.pumpWidget(view(messages, turn: TranscriptTurn.working));
    await tester.pump();
    expect(find.text('1'), findsOneWidget);
  });
}
