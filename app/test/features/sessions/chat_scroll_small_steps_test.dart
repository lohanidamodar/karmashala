import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/features/sessions/presentation/chat_transcript.dart';
import 'package:karmashala_ui/theme.dart';

/// **Leaving the newest message is the reader's first step up**, however
/// small: a trackpad or a high-resolution wheel moves a few pixels at a time,
/// and a subagent's row changing height between two steps pulled the reader
/// back down before they had gone far enough to count as away.
void main() {
  final messages = [
    for (var i = 0; i < 60; i++)
      ChatMessage(role: i.isEven ? 'user' : 'agent', text: 'turn $i\nline'),
  ];

  Widget view(double grown) => MaterialApp(
    theme: AppTheme.dark(),
    home: Scaffold(
      body: ChatTranscriptView(
        messages: messages,
        turn: TranscriptTurn.working,
        detailBuilder: (message, ordinal) =>
            ordinal == 59 ? SizedBox(height: 20 + grown) : null,
      ),
    ),
  );

  ScrollPosition position(WidgetTester tester) =>
      tester.state<ScrollableState>(find.byType(Scrollable).first).position;

  Future<void> open(WidgetTester tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1200, 800);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(view(0));
    for (var i = 0; i < 4; i++) {
      await tester.pump();
    }
    expect(position(tester).pixels, position(tester).maxScrollExtent);
  }

  Future<void> wheel(WidgetTester tester, double dy) async {
    final centre = tester.getCenter(find.byType(ChatTranscriptView));
    await tester.sendEventToBinding(
      PointerScrollEvent(position: centre, scrollDelta: Offset(0, dy)),
    );
  }

  testWidgets('small wheel steps up are kept while a row keeps growing', (
    tester,
  ) async {
    await open(tester);
    final start = position(tester).pixels;
    for (var i = 1; i <= 10; i++) {
      await wheel(tester, -8);
      await tester.pumpWidget(view(6.0 * i));
      await tester.pump();
    }
    expect(position(tester).pixels, moreOrLessEquals(start - 80));
    expect(find.byTooltip('Jump to latest'), findsOneWidget);
  });

  testWidgets('a short drag up is kept while a row keeps growing', (
    tester,
  ) async {
    await open(tester);
    final start = position(tester).pixels;
    final finger = await tester.startGesture(
      tester.getCenter(find.byType(ChatTranscriptView)),
    );
    await finger.moveBy(const Offset(0, 20));
    await finger.moveBy(const Offset(0, 12));
    await tester.pump(const Duration(milliseconds: 200));
    await finger.up();
    await tester.pumpAndSettle();
    final left = position(tester).pixels;
    expect(left, inExclusiveRange(start - 24, start));
    await tester.pumpWidget(view(30));
    await tester.pump();
    await tester.pump();
    expect(position(tester).pixels, moreOrLessEquals(left));
  });

  testWidgets('scrolling back down near the end follows again', (tester) async {
    await open(tester);
    await wheel(tester, -200);
    await tester.pump();
    await wheel(tester, 190);
    await tester.pump();
    await tester.pumpWidget(view(40));
    await tester.pump();
    await tester.pump();
    expect(position(tester).pixels, position(tester).maxScrollExtent);
    expect(find.byTooltip('Jump to latest'), findsNothing);
  });
}
