import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala_ui/primitives.dart';
import 'package:karmashala_ui/tokens.dart';

/// The house segmented picker: [CompactSegmented.tight] narrows the padding
/// beside each label, never the target's height.
void main() {
  Future<Size> segmentSize(WidgetTester tester, {required bool tight}) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: CompactSegmented<int>(
              tight: tight,
              segments: const [
                ButtonSegment(value: 0, label: Text('Automations')),
                ButtonSegment(value: 1, label: Text('Runs')),
              ],
              selected: 0,
              onChanged: (_) {},
            ),
          ),
        ),
      ),
    );
    return tester.getSize(find.byType(SegmentedButton<int>));
  }

  testWidgets('tight is narrower, and as tall', (tester) async {
    final roomy = await segmentSize(tester, tight: false);
    final tight = await segmentSize(tester, tight: true);
    expect(tight.width, lessThan(roomy.width));
    expect(tight.height, roomy.height);
    expect(tight.width, greaterThan(Insets.xs * 4));
  });

  testWidgets('expanded fills its width, on a phone at large text too', (
    tester,
  ) async {
    for (final (width, scale) in [(328.0, 1.0), (328.0, 1.6), (720.0, 1.6)]) {
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(scale)),
            child: Scaffold(
              body: Center(
                child: SizedBox(
                  width: width,
                  child: CompactSegmented<int>(
                    expanded: true,
                    segments: const [
                      ButtonSegment(value: 0, label: Text('Same folder')),
                      ButtonSegment(value: 1, label: Text('New worktree')),
                    ],
                    selected: 0,
                    onChanged: (_) {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(tester.getSize(find.byType(SegmentedButton<int>)).width, width);
    }
  });

  testWidgets('with no onChanged it is disabled and still marks the choice', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: CompactSegmented<int>(
            segments: [
              ButtonSegment(value: 0, label: Text('A')),
              ButtonSegment(value: 1, label: Text('B')),
            ],
            selected: 1,
            onChanged: null,
          ),
        ),
      ),
    );
    final button = tester.widget<SegmentedButton<int>>(
      find.byType(SegmentedButton<int>),
    );
    expect(button.onSelectionChanged, isNull);
    expect(button.selected, {1});
  });
}
