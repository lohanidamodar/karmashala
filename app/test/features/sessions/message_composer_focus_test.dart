import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/features/sessions/presentation/message_composer.dart';
import 'package:karmashala_ui/theme.dart';

/// A 1x1 transparent PNG: a real image, so the thumbnail decodes.
final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA'
  '60e6kgAAAABJRU5ErkJggg==',
);

void main() {
  Future<void> pump(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(),
        home: Scaffold(
          body: Column(
            children: [
              const Expanded(child: SizedBox()),
              MessageComposer(hintText: 'Message', onSend: (_) async {}),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('focusing the box redraws its border, not the text field', (
    tester,
  ) async {
    await pump(tester);
    final before = tester.widget<TextField>(find.byType(TextField));

    await tester.tap(find.byType(TextField));
    await tester.pumpAndSettle();

    expect(
      tester.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus,
      isTrue,
    );
    expect(
      identical(tester.widget<TextField>(find.byType(TextField)), before),
      isTrue,
      reason: 'a focus change rebuilt the whole composer, text field included',
    );
  });

  /// Owner, 2026-12-12: "while typing in the message box sometimes dashboard
  /// shortcuts are triggered". A box shut under the caret — the agent asked
  /// something, or a send is on its way — gave the keys up, and the next
  /// letters went to whatever was above it: on the dashboard, its letter keys.
  group('the box never gives up the keys under the caret', () {
    Future<(ValueNotifier<bool>, Completer<void>)> typing(
      WidgetTester tester,
    ) async {
      final enabled = ValueNotifier(true);
      final slow = Completer<void>();
      addTearDown(enabled.dispose);
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Column(
              children: [
                const Expanded(child: SizedBox()),
                ValueListenableBuilder<bool>(
                  valueListenable: enabled,
                  builder: (context, on, _) => MessageComposer(
                    hintText: 'Message',
                    enabled: on,
                    onSend: (_) => slow.future,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.tap(find.byType(TextField));
      await tester.pumpAndSettle();
      return (enabled, slow);
    }

    bool hasKeys(WidgetTester tester) =>
        tester.widget<EditableText>(find.byType(EditableText)).focusNode.hasFocus;

    testWidgets('while a message sends, and what is typed then stays for the '
        'next one', (tester) async {
      final (_, slow) = await typing(tester);
      await tester.enterText(find.byType(TextField), 'first');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(hasKeys(tester), isTrue, reason: 'while it sends');

      await tester.enterText(find.byType(TextField), 'firstsecond');
      slow.complete();
      await tester.pumpAndSettle();
      expect(hasKeys(tester), isTrue);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'second',
      );
    });

    testWidgets('when the box is shut under the caret', (tester) async {
      final (enabled, _) = await typing(tester);
      enabled.value = false;
      await tester.pumpAndSettle();
      expect(hasKeys(tester), isTrue);
      // Shut is still shut: nothing typed goes in, and Enter sends nothing.
      expect(
        tester.widget<TextField>(find.byType(TextField)).readOnly,
        isTrue,
      );
    });
  });

  testWidgets('the whole drawn remove button takes a tap', (tester) async {
    // The clipboard holds an image, so Attach takes it without a picker.
    final messenger = tester.binding.defaultBinaryMessenger;
    const channel = MethodChannel('pasteboard');
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'image') return null;
      if (!Platform.isWindows) return _png;
      final file = File(
        '${Directory.systemTemp.createTempSync('composer').path}/clip.png',
      )..writeAsBytesSync(_png);
      return file.path;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await pump(tester);
    await tester.runAsync(() async {
      await tester.tap(
        find.byTooltip('Attach a file (paste an image with Ctrl+V)'),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await tester.pump();
    final remove = find.byTooltip('Remove');
    expect(remove, findsOneWidget);

    // The corner furthest from the thumbnail: outside the Stack it sat in.
    final corner = tester.getRect(remove).topRight + const Offset(-2, 2);
    final previous = WidgetController.hitTestWarningShouldBeFatal;
    WidgetController.hitTestWarningShouldBeFatal = true;
    addTearDown(() => WidgetController.hitTestWarningShouldBeFatal = previous);
    await tester.tapAt(corner);
    await tester.pump();

    expect(remove, findsNothing);
  });
}
