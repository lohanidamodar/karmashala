import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/features/sessions/domain/image_annotation.dart';

/// The marks drawn on a picture: undo and redo, how pins are numbered, and
/// the notes as the words an agent reads.
void main() {
  const ink = MarkInk(color: Color(0xFF112233), onColor: Color(0xFFFFFFFF));
  const box = BoxMark(ink, Rect.fromLTWH(1, 2, 3, 4));

  test('undo and redo walk the marks; a new mark ends the redo', () {
    final marks = ImageAnnotation()
      ..addPin(ink, Offset.zero)
      ..add(box);
    expect(marks.marks, hasLength(2));
    marks.undo();
    expect(marks.marks, hasLength(1));
    expect(marks.canRedo, isTrue);
    marks.redo();
    expect(marks.marks.last, box);
    marks
      ..undo()
      ..addPin(ink, const Offset(5, 5));
    expect(marks.canRedo, isFalse);
    marks
      ..undo()
      ..undo();
    expect(marks.marks, isEmpty);
    expect(marks.canUndo, isFalse);
    marks.undo();
    expect(marks.marks, isEmpty);
  });

  test('pins are numbered in order, and again when one goes', () {
    final marks = ImageAnnotation();
    final first = marks.addPin(ink, Offset.zero);
    marks.add(box);
    final second = marks.addPin(ink, const Offset(9, 9));
    expect(marks.numberOf(second), 2);
    marks.removePin(first);
    expect(marks.numberOf(second), 1);
    marks.undo();
    expect(marks.numberOf(second), 2);
  });

  test('a note outlives an undo of another mark', () {
    final marks = ImageAnnotation();
    final pin = marks.addPin(ink, Offset.zero);
    marks
      ..add(box)
      ..setNote(pin, 'Too wide')
      ..undo();
    expect(marks.noteOf(pin), 'Too wide');
  });

  test('the notes are a numbered list naming the picture', () {
    final marks = ImageAnnotation();
    marks
      ..setNote(marks.addPin(ink, Offset.zero), ' Too\nwide ')
      ..addPin(ink, Offset.zero);
    expect(
      marks.notesFor('a.png'),
      'Pins on a.png:\n1. Too wide\n2. (no note)',
    );
    expect((ImageAnnotation()..add(box)).notesFor('a.png'), isEmpty);
  });

  test('a picture marked up again goes on from its last number', () {
    expect(pinsAlreadyIn('img_12.png'), 0);
    final name = annotatedName(stamp: 12, pins: 3);
    expect(pinsAlreadyIn(name), 3);
    final marks = ImageAnnotation(firstPin: 4);
    final pin = marks.addPin(ink, Offset.zero);
    expect(marks.numberOf(pin), 4);
    expect(marks.lastPin, 4);
    expect(marks.notesFor(name), contains('\n4. '));
  });
}
