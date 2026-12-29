import 'package:agent_cli/process.dart' show EnvironmentPath;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/features/sessions/application/file_preview_loader.dart';
import 'package:karmashala/src/features/sessions/domain/file_preview_kind.dart';
import 'package:karmashala/src/features/sessions/presentation/chat_transcript.dart';
import 'package:karmashala/src/features/sessions/presentation/transcript_image_card.dart';
import 'package:karmashala/src/features/sessions/presentation/transcript_inline_images.dart';
import 'package:karmashala_ui/primitives.dart';
import 'package:karmashala_ui/theme.dart';

/// **A row changing height above the reader never moves what they read.** A
/// sub-session's report names pictures its own folder holds; each drew a tall
/// frame while it was read and one line once it was found missing, every time
/// it scrolled into view. The text fell back by more than a wheel step, and
/// near the end the chat was back at its newest message: it could not be
/// scrolled up at all (owner, 2026-12-29).
void main() {
  // One picture, named with no folder and not there, in every third row.
  final messages = [
    for (var i = 0; i < 40; i++)
      ChatMessage(
        role: i.isEven ? 'user' : 'agent',
        text: i % 3 == 0 ? 'turn $i saved shot-$i.jpg' : 'turn $i\nline\nline',
      ),
  ];

  Widget view() => ProviderScope(
    overrides: [filePreviewLoaderProvider.overrideWithValue(_Missing())],
    child: MaterialApp(
      theme: AppTheme.dark(),
      home: Scaffold(
        body: TranscriptInlineImages(
          place: _place,
          child: ChatTranscriptView(messages: messages),
        ),
      ),
    ),
  );

  ScrollPosition position(WidgetTester tester) => tester
      .state<ScrollableState>(
        find
            .descendant(
              of: find.byKey(const ValueKey('chat-transcript-list')),
              matching: find.byType(Scrollable),
            )
            .first,
      )
      .position;

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  Future<void> open(WidgetTester tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1000, 700);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(view());
    await settle(tester);
  }

  /// Where each turn's text in the view's lower part is on screen.
  Map<int, double> tops(WidgetTester tester) => {
    for (var i = 0; i < messages.length; i++)
      if (find
              .textContaining(RegExp('turn $i\\b'), findRichText: true)
              .evaluate()
          case final found when found.isNotEmpty)
        if ((found.first.renderObject! as RenderBox)
                .localToGlobal(Offset.zero)
                .dy
            case final y when y > 200 && y < 550)
          i: y,
  };

  testWidgets('every wheel step up moves the text by that step', (
    tester,
  ) async {
    await open(tester);
    final centre = tester.getCenter(find.byType(ChatTranscriptView));
    for (var step = 0; step < 10; step++) {
      final before = tops(tester);
      final jumps = ChatTranscriptView.debugBottomJumps;
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: centre,
          scrollDelta: const Offset(0, -100),
        ),
      );
      await settle(tester);
      final after = tops(tester);
      final both = before.keys.where(after.containsKey);
      expect(both, isNotEmpty, reason: 'step $step');
      for (final i in both) {
        expect(
          after[i]! - before[i]!,
          moreOrLessEquals(100, epsilon: 1),
          reason: 'turn $i at step $step',
        );
      }
      expect(ChatTranscriptView.debugBottomJumps, jumps, reason: '$step');
    }
    expect(find.byTooltip('Jump to latest'), findsOneWidget);
    expect(position(tester).extentAfter, greaterThan(900));
  });

  testWidgets('a picture known to be missing is one line from its first '
      'frame when its row is built again', (tester) async {
    await open(tester);
    final pos = position(tester);
    expect(find.byType(TranscriptImageNote), findsWidgets);
    pos.jumpTo(pos.minScrollExtent);
    await settle(tester);
    pos.jumpTo(pos.maxScrollExtent);
    await tester.pump();
    expect(find.byType(TranscriptImageNote), findsWidgets);
    expect(find.byType(InlineSpinner), findsNothing);
    await settle(tester);
  });

  /// The chat with a row that can open 300 px taller, its Open button put
  /// [top] px down the view.
  Future<ValueNotifier<bool>> openable(WidgetTester tester, double top) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1000, 700);
    addTearDown(tester.view.reset);
    final open = ValueNotifier(false);
    addTearDown(open.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(),
        home: Scaffold(
          body: ChatTranscriptView(
            messages: messages,
            detailBuilder: (message, ordinal) => ordinal != 23
                ? null
                : Column(
                    children: [
                      const SizedBox(height: 200),
                      TextButton(
                        onPressed: () => open.value = true,
                        child: const Text('Open'),
                      ),
                      ValueListenableBuilder(
                        valueListenable: open,
                        builder: (_, isOpen, _) =>
                            SizedBox(height: isOpen ? 300 : 0),
                      ),
                    ],
                  ),
          ),
        ),
      ),
    );
    await settle(tester);
    final button = find.text('Open');
    final pos = position(tester);
    while (button.evaluate().isEmpty && pos.extentBefore > 0) {
      pos.jumpTo(pos.pixels - 200);
      await tester.pump();
    }
    pos.jumpTo(pos.pixels + tester.getTopLeft(button).dy - top);
    await settle(tester);
    return open;
  }

  for (final (where, top) in [
    ('above the view', -60.0),
    ('at its edge', 0.0),
  ]) {
    testWidgets('a row $where growing leaves the text below it in place', (
      tester,
    ) async {
      final open = await openable(tester, top);
      final before = tops(tester);
      expect(before, isNotEmpty);
      open.value = true;
      await settle(tester);
      expect(tops(tester), before);
      open.value = false;
      await settle(tester);
      expect(tops(tester), before);
    });
  }

  testWidgets('what is pressed in a row crossing the top edge opens in place', (
    tester,
  ) async {
    final open = await openable(tester, 60);
    final button = find.text('Open');
    final before = tester.getTopLeft(button).dy;
    expect(before, inInclusiveRange(20, 120));
    await tester.tap(button);
    await settle(tester);
    expect(open.value, isTrue);
    expect(tester.getTopLeft(button).dy, moreOrLessEquals(before));
  });
}

EnvironmentPath? _place(String path) =>
    EnvironmentPath(environmentId: 'local', path: '/repo/$path');

class _Missing implements FilePreviewLoader {
  @override
  Future<FilePreviewData> load(EnvironmentPath path) async {
    await Future<void>.delayed(const Duration(milliseconds: 60));
    return const FilePreviewData(kind: FilePreviewKind.image, missing: true);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
