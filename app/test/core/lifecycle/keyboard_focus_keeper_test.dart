import 'dart:ui' show ViewFocusDirection, ViewFocusEvent, ViewFocusState;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/core/lifecycle/keyboard_focus_keeper.dart';

/// **A focus asked for while another app is in front waits for the window**
/// (owner, 2026-12-10: "app comes into focus as soon as my typed message
/// reaches the agent … I type, hit send and switch window, few seconds and
/// I'm back to this window"). The composer takes the keys back once a send
/// has gone; by then the person had switched away, and a node gaining focus
/// in an unfocused view makes Flutter ask the OS to focus the view — on
/// Windows, `SetFocus` on the window, which brings it to the front.
void main() {
  setUpAll(KeyboardFocusKeeper.install);

  Future<void> windowFocus(WidgetTester tester, ViewFocusState state) async {
    tester.binding.platformDispatcher.onViewFocusChange?.call(
      ViewFocusEvent(
        viewId: tester.view.viewId,
        state: state,
        direction: ViewFocusDirection.undefined,
      ),
    );
    await tester.pump();
  }

  testWidgets('focused now when the window has the keyboard', (tester) async {
    final node = FocusNode();
    addTearDown(node.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Material(child: TextField(focusNode: node)),
      ),
    );
    await windowFocus(tester, ViewFocusState.focused);
    KeyboardFocusKeeper.requestFocusQuietly(node);
    await tester.pump();
    expect(node.hasFocus, isTrue);
  });

  testWidgets('kept for the window\'s return, never pulling it to the front', (
    tester,
  ) async {
    final node = FocusNode();
    addTearDown(node.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Material(child: TextField(focusNode: node)),
      ),
    );
    await windowFocus(tester, ViewFocusState.unfocused);
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();

    KeyboardFocusKeeper.requestFocusQuietly(node);
    await tester.pump();
    // Nothing gained focus, so nothing asked the OS to focus the window.
    expect(node.hasFocus, isFalse, reason: 'another app is in front');

    // Back in the window: the box has the keys, with nothing typed first.
    await windowFocus(tester, ViewFocusState.focused);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1));
    expect(node.hasFocus, isTrue);
  });
}
