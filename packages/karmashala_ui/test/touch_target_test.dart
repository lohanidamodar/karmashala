import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala_ui/dialogs.dart';
import 'package:karmashala_ui/theme.dart';
import 'package:karmashala_ui/tokens.dart';
import 'package:karmashala_ui/transcript.dart';

/// A thumb gets its 48dp on the small controls a pointer draws compact, and a
/// phone at large text still holds the rows they sit in.
void main() {
  Future<void> pump(
    WidgetTester tester,
    Widget child, {
    required TargetPlatform platform,
    double scale = 1,
  }) async {
    final phone = platform == TargetPlatform.android;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = phone
        ? const Size(360, 800)
        : const Size(1440, 900);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light().copyWith(platform: platform),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: UiDensity.wrap(context, child!),
        ),
        home: Scaffold(body: ListView(children: [child])),
      ),
    );
    // The theme animates from one platform to the other.
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  }

  final controls = <String, (Widget, Finder)>{
    'an error banner\'s Dismiss': (
      DesktopErrorBanner(
        'Could not reach the server at a rather long address.',
        onDismiss: () {},
      ),
      find.byType(IconButton),
    ),
    'a JSON tree\'s Expand all': (
      const JsonTreeView({
        'a': {'b': 1},
      }),
      find.byKey(const ValueKey('json-expand-all')),
    ),
  };

  controls.forEach((name, control) {
    final (widget, finder) = control;
    testWidgets('$name is a full target under a thumb, compact under a '
        'pointer', (tester) async {
      for (final scale in [1.0, 1.6]) {
        await pump(
          tester,
          widget,
          platform: TargetPlatform.android,
          scale: scale,
        );
        final touch = tester.getSize(finder);
        expect(touch.height, greaterThanOrEqualTo(Touch.target));
        await pump(
          tester,
          widget,
          platform: TargetPlatform.windows,
          scale: scale,
        );
        expect(tester.getSize(finder).height, lessThan(touch.height));
      }
    });
  });
}
