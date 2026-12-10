@Tags(['cost'])
library;

import 'package:agent_cli/stream.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/features/sessions/presentation/chat_transcript.dart';
import 'package:karmashala_ui/theme.dart';

/// **What the reader sees move** (owner, 2026-12-10: "our chat view
/// sometimes flickers on scroll, and sometimes lags when I open it").
///
/// Counted, not timed: how often opening has to chase the list's end, how
/// many frames until the newest message rests at the bottom, and how far a
/// row the reader is looking at moves other than by the reader's own scroll
/// — while scrolling up through rows of mixed height, and while a reply
/// streams in below a reader who has scrolled away.
const _turns = 400;

List<ChatMessage> _conversation({String last = 'streaming'}) => [
  for (var i = 0; i < _turns; i++)
    switch (i % 4) {
      0 => ChatMessage(role: 'user', text: 'Question $i: what does it do?'),
      1 => ChatMessage(
        role: 'tool',
        text: '',
        tool: ToolActivity(
          name: 'Bash',
          subject: 'rg -n "thing$i" lib',
          output: List.generate(
            5 + i % 30,
            (l) => 'lib/file$l.dart:$l: thing',
          ).join('\n'),
        ),
      ),
      2 => ChatMessage(
        role: 'agent',
        text: [
          'Here is **turn $i**, with `code` and a list:',
          for (var p = 0; p < 1 + i % 5; p++)
            'A paragraph of prose number $p that wraps across a line or two '
                'at this width, so that rows differ in height.',
          '- one\n- two',
          '```dart\n${List.generate(1 + i % 12, (l) => 'final x$l = $i;').join('\n')}\n```',
          if (i % 3 == 0) '| a | b |\n|---|---|\n| $i | ${i * 2} |',
        ].join('\n\n'),
      ),
      _ => ChatMessage(
        role: 'agent',
        text: i == _turns - 1 ? '$last $i' : 'Done with $i.',
      ),
    },
];

void main() {
  late WidgetTester t;

  Widget view(List<ChatMessage> messages) => MaterialApp(
    theme: AppTheme.dark(),
    home: Scaffold(body: ChatTranscriptView(messages: messages)),
  );

  ScrollPosition position() =>
      t.state<ScrollableState>(find.byType(Scrollable).first).position;

  Rect viewport() => t.getRect(find.byType(Scrollable).first);

  /// The top of the first "Question" row wholly in view, by its turn.
  (int, double)? reference() {
    final room = viewport();
    for (var i = 0; i < _turns; i += 4) {
      final found = find.textContaining('Question $i:');
      if (found.evaluate().isEmpty) continue;
      final rect = t.getRect(found.first);
      if (rect.top >= room.top && rect.bottom <= room.bottom) {
        return (i, rect.top);
      }
    }
    return null;
  }

  double topOf(int turn) =>
      t.getRect(find.textContaining('Question $turn:').first).top;

  testWidgets('what moves on open, scrolling up, and streaming below', (
    tester,
  ) async {
    t = tester;
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1200, 900);
    addTearDown(tester.view.reset);

    // Open: frames until the newest message rests at the bottom.
    ChatTranscriptView.debugBottomJumps = 0;
    await tester.pumpWidget(view(_conversation()));
    // The first frame the list is drawn at all: is the newest message there?
    bool shown() =>
        tester
            .widget<Opacity>(
              find
                  .ancestor(
                    of: find.byType(Scrollable).first,
                    matching: find.byType(Opacity),
                  )
                  .first,
            )
            .opacity >
        0;
    bool newestInView() {
      final found = find.textContaining('streaming ${_turns - 1}');
      if (found.evaluate().isEmpty) return false;
      final rect = tester.getRect(found.first);
      final room = viewport();
      return rect.top >= room.top && rect.bottom <= room.bottom;
    }

    var settleFrames = 0;
    bool? newestOnFirstFrame = shown() ? newestInView() : null;
    var lastPixels = -1.0;
    var still = 0;
    final trace = <String>[];
    while (settleFrames < 60 && still < 3) {
      await tester.pump(const Duration(milliseconds: 16));
      settleFrames++;
      if (newestOnFirstFrame == null && shown()) {
        newestOnFirstFrame = newestInView();
      }
      final pos = position();
      final atEnd = pos.pixels >= pos.maxScrollExtent - 0.5;
      still = atEnd && pos.pixels == lastPixels ? still + 1 : 0;
      trace.add('${pos.pixels.round()}/${pos.maxScrollExtent.round()}');
      lastPixels = pos.pixels;
    }
    final openJumps = ChatTranscriptView.debugBottomJumps;

    // Scrolling up, 300 px a step: the row in view should move 300 px.
    var drifted = 0;
    var worst = 0.0;
    for (var step = 0; step < 40; step++) {
      final before = reference();
      final pos = position();
      if (before == null || pos.pixels <= pos.minScrollExtent) break;
      pos.jumpTo(pos.pixels - 300);
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 16));
      if (find.textContaining('Question ${before.$1}:').evaluate().isEmpty) {
        continue;
      }
      final moved = topOf(before.$1) - before.$2;
      final drift = (moved - 300).abs();
      if (drift > 0.5) drifted++;
      if (drift > worst) worst = drift;
    }

    // A reply streams in below a reader 1,500 px up: what they read stays.
    await tester.pumpWidget(view(_conversation()));
    await tester.pumpAndSettle();
    final pos = position();
    pos.jumpTo(pos.maxScrollExtent - 1500);
    await tester.pump();
    var streamDrift = 0.0;
    ChatTranscriptView.debugBottomJumps = 0;
    for (var i = 0; i < 30; i++) {
      final before = reference()!;
      await tester.pumpWidget(
        view(_conversation(last: 'streaming ${'word ' * (i * 8)}')),
      );
      await tester.pump(const Duration(milliseconds: 16));
      streamDrift += (topOf(before.$1) - before.$2).abs();
    }
    final streamJumpsAway = ChatTranscriptView.debugBottomJumps;

    // And at the bottom: each tick ends with the newest line in view.
    position().jumpTo(position().maxScrollExtent);
    await tester.pump();
    var behind = 0;
    for (var i = 0; i < 30; i++) {
      await tester.pumpWidget(
        view(_conversation(last: 'streaming ${'word ' * (240 + i * 8)}')),
      );
      await tester.pump(const Duration(milliseconds: 16));
      final p = position();
      if (p.pixels < p.maxScrollExtent - 0.5) behind++;
    }

    debugPrint(
      'chat scroll: open — newest on first frame: $newestOnFirstFrame, '
      '$settleFrames frames to rest, $openJumps jumps to the end · '
      'scroll up — $drifted of 40 steps moved the row read '
      '(worst ${worst.toStringAsFixed(1)} px) · '
      'stream away — ${streamDrift.toStringAsFixed(1)} px moved, '
      '$streamJumpsAway jumps · stream at bottom — $behind of 30 ticks '
      'left short of the end',
    );
    // Countable, so asserted: no flash of the top, no slide, no drift.
    expect(newestOnFirstFrame, isTrue);
    expect(settleFrames, lessThanOrEqualTo(6));
    expect(drifted, 0);
    expect(streamDrift, lessThan(0.5));
    expect(behind, 0);
    debugPrint('open trace (pixels/max): ${trace.join(' ')}');
  });
}
