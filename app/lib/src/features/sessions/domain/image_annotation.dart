import 'dart:ui';

import 'package:flutter/foundation.dart';

/// What a mark is drawn in: its colour, and one that reads on it.
@immutable
class MarkInk {
  const MarkInk({required this.color, required this.onColor});

  final Color color;
  final Color onColor;

  @override
  bool operator ==(Object other) =>
      other is MarkInk && other.color == color && other.onColor == onColor;

  @override
  int get hashCode => Object.hash(color, onColor);
}

/// One thing drawn on a picture, placed in the picture's own pixels.
@immutable
sealed class ImageMark {
  const ImageMark(this.ink);

  final MarkInk ink;
}

/// A numbered pin. Its note is kept by [id], apart from the drawing.
class PinMark extends ImageMark {
  const PinMark(super.ink, {required this.id, required this.at});

  final int id;
  final Offset at;
}

class BoxMark extends ImageMark {
  const BoxMark(super.ink, this.rect);

  final Rect rect;
}

class PenMark extends ImageMark {
  const PenMark(super.ink, this.points);

  final List<Offset> points;
}

/// The marks on one picture, with undo and redo.
class ImageAnnotation extends ChangeNotifier {
  ImageAnnotation({this.firstPin = 1});

  /// The number the first pin takes: past those already in the picture.
  final int firstPin;

  final _past = <List<ImageMark>>[];
  final _future = <List<ImageMark>>[];

  /// Apart from the marks: undoing a box must not undo a note's typing.
  final _notes = <int, String>{};
  var _marks = const <ImageMark>[];
  var _nextId = 0;

  List<ImageMark> get marks => _marks;
  bool get canUndo => _past.isNotEmpty;
  bool get canRedo => _future.isNotEmpty;

  Iterable<PinMark> get _pins => _marks.whereType<PinMark>();

  /// The number of the last pin in the picture, those before this included.
  int get lastPin => firstPin - 1 + _pins.length;

  void _become(List<ImageMark> marks) {
    _past.add(_marks);
    _future.clear();
    _marks = List.unmodifiable(marks);
    notifyListeners();
  }

  void add(ImageMark mark) => _become([..._marks, mark]);

  /// Drops a pin at [at] and answers its id.
  int addPin(MarkInk ink, Offset at) {
    final id = _nextId++;
    add(PinMark(ink, id: id, at: at));
    return id;
  }

  void removePin(int id) => _become([
    for (final mark in _marks)
      if (mark is! PinMark || mark.id != id) mark,
  ]);

  void undo() {
    if (!canUndo) return;
    _future.add(_marks);
    _marks = _past.removeLast();
    notifyListeners();
  }

  void redo() {
    if (!canRedo) return;
    _past.add(_marks);
    _marks = _future.removeLast();
    notifyListeners();
  }

  /// The number pin [id] wears, or null when it is not on the picture.
  int? numberOf(int id) {
    var number = firstPin;
    for (final pin in _pins) {
      if (pin.id == id) return number;
      number++;
    }
    return null;
  }

  String noteOf(int id) => _notes[id] ?? '';

  void setNote(int id, String note) => _notes[id] = note;

  /// The pins' notes as a numbered list, one line each; empty without pins.
  String get notes => [
    for (final pin in _pins)
      '${numberOf(pin.id)}. ${switch (noteOf(pin.id).replaceAll(RegExp(r'\s+'), ' ').trim()) {
        '' => '(no note)',
        final note => note,
      }}',
  ].join('\n');

  String notesFor(String name) => pinNotes(name, notes);
}

/// [notes] under the name of the picture they are on, as the agent reads
/// them; empty when there are none.
String pinNotes(String name, String notes) =>
    notes.isEmpty ? '' : '${pinHeading(name)}\n$notes';

String pinHeading(String name) => 'Pins on $name:';

/// The file a marked picture is saved under. It carries how many pins are
/// drawn in it, so marking it up again goes on from there.
String annotatedName({required int stamp, required int pins}) =>
    'annotated_${stamp}_$pins.png';

/// The pins already drawn in the picture called [name].
int pinsAlreadyIn(String name) => int.parse(
  RegExp(r'^annotated_\d+_(\d+)\.png$').firstMatch(name)?[1] ?? '0',
);
