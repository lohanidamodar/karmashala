import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart' show kPrimaryButton, kTouchSlop;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:karmashala_ui/dialogs.dart';
import 'package:karmashala_ui/icons.dart';
import 'package:karmashala_ui/primitives.dart';
import 'package:karmashala_ui/tokens.dart';

import '../../editor/presentation/media/image_viewer.dart';
import '../domain/image_annotation.dart';

/// What marking up a picture made: the picture with its marks drawn in.
@immutable
class AnnotatedImage {
  const AnnotatedImage({
    required this.png,
    required this.notes,
    required this.pins,
  });

  final Uint8List png;

  /// The pins' notes, as [ImageAnnotation.notes] lists them.
  final String notes;

  /// How many pins the picture now has drawn in it.
  final int pins;
}

/// Opens [bytes] over the whole window to be marked up. Null when it is
/// closed without saving. [firstPin] goes on from pins already drawn in it.
Future<AnnotatedImage?> showImageAnnotator(
  BuildContext context, {
  required Uint8List bytes,
  required String name,
  int firstPin = 1,
}) => showDialog<AnnotatedImage>(
  context: context,
  builder: (_) => Dialog.fullscreen(
    child: SafeArea(
      child: ImageAnnotator(bytes: bytes, name: name, firstPin: firstPin),
    ),
  ),
);

enum _Tool { pin, box, pen }

/// The markup editor: numbered pins with a note each, boxes and a pen, over
/// the picture on the lightbox's dark ground.
class ImageAnnotator extends StatefulWidget {
  const ImageAnnotator({
    required this.bytes,
    required this.name,
    this.firstPin = 1,
    super.key,
  });

  final Uint8List bytes;
  final String name;
  final int firstPin;

  @override
  State<ImageAnnotator> createState() => _ImageAnnotatorState();
}

class _ImageAnnotatorState extends State<ImageAnnotator> {
  late final _drawn = ImageAnnotation(firstPin: widget.firstPin);
  final _note = TextEditingController();
  final _noteFocus = FocusNode();
  final _keys = FocusNode();

  ui.Image? _image;
  bool _unreadable = false;
  bool _saving = false;

  _Tool _tool = _Tool.pin;
  int _ink = 0;

  /// The pin whose note is open.
  int? _pin;

  /// The stroke under the pointer that started it, in the picture's pixels.
  final _stroke = <Offset>[];
  int? _pointer;
  final _down = <int>{};

  @override
  void initState() {
    super.initState();
    unawaited(_decode());
  }

  @override
  void dispose() {
    _image?.dispose();
    _drawn.dispose();
    _note.dispose();
    _noteFocus.dispose();
    _keys.dispose();
    super.dispose();
  }

  Future<void> _decode() async {
    try {
      final codec = await ui.instantiateImageCodec(widget.bytes);
      final image = (await codec.getNextFrame()).image;
      codec.dispose();
      if (!mounted) return image.dispose();
      setState(() => _image = image);
    } on Object {
      if (mounted) setState(() => _unreadable = true);
    }
  }

  /// The scheme's accents, the one that stands out most first. Not tertiary:
  /// this app's is its primary again.
  List<({String name, MarkInk ink})> _inks(ColorScheme scheme) => [
    (name: 'Red', ink: MarkInk(color: scheme.error, onColor: scheme.onError)),
    (
      name: 'Accent',
      ink: MarkInk(color: scheme.primary, onColor: scheme.onPrimary),
    ),
    (
      name: 'Grey',
      ink: MarkInk(color: scheme.secondary, onColor: scheme.onSecondary),
    ),
  ];

  MarkInk get _chosen => _inks(Theme.of(context).colorScheme)[_ink].ink;

  void _openPin(int? id) {
    setState(() => _pin = id);
    _note.text = id == null ? '' : _drawn.noteOf(id);
    if (id == null) return _keys.requestFocus();
    // After the frame that enables it: a disabled field takes no focus.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _pin == id) _noteFocus.requestFocus();
    });
  }

  void _undo() => _step(_drawn.undo);
  void _redo() => _step(_drawn.redo);

  void _step(VoidCallback step) {
    step();
    final pin = _pin;
    if (pin != null && _drawn.numberOf(pin) == null) {
      _openPin(null);
    } else {
      setState(() {});
    }
  }

  void _pointerDown(PointerDownEvent event, double scale) {
    _down.add(event.pointer);
    // A second finger is a pinch: what the first began was not a mark.
    if (_down.length > 1 || event.buttons != kPrimaryButton) {
      _pointer = null;
      setState(_stroke.clear);
      return;
    }
    _pointer = event.pointer;
    setState(
      () => _stroke
        ..clear()
        ..add(event.localPosition / scale),
    );
  }

  void _pointerMove(PointerMoveEvent event, double scale) {
    if (event.pointer != _pointer) return;
    final image = _image!;
    final at = event.localPosition / scale;
    setState(
      () => _stroke.add(
        Offset(
          at.dx.clamp(0, image.width.toDouble()),
          at.dy.clamp(0, image.height.toDouble()),
        ),
      ),
    );
  }

  void _pointerGone(PointerEvent event, double scale, {bool lost = false}) {
    _down.remove(event.pointer);
    if (event.pointer != _pointer) return;
    _pointer = null;
    final points = [..._stroke];
    setState(_stroke.clear);
    if (lost || points.isEmpty) return;
    // A press that barely moved marks nothing but a pin.
    final still =
        (points.last - points.first).distance * scale < kTouchSlop / 2;
    switch (_tool) {
      case _Tool.pin:
        final at = points.last;
        // A picture shrunk to a phone has pins smaller than a fingertip.
        final reach = math.max(
          MarkSize.of(_image!).pinRadius,
          (UiDensity.of(context).isTouch ? Insets.lg : 0) / scale,
        );
        // The last drawn is the one on top.
        for (final pin in _drawn.marks.reversed.whereType<PinMark>()) {
          if ((pin.at - at).distance <= reach) return _openPin(pin.id);
        }
        _openPin(_drawn.addPin(_chosen, at));
      case _Tool.box:
        if (still) return;
        setState(
          () => _drawn.add(
            BoxMark(_chosen, Rect.fromPoints(points.first, points.last)),
          ),
        );
      case _Tool.pen:
        if (still && points.length < 3) return;
        setState(() => _drawn.add(PenMark(_chosen, points)));
    }
  }

  Future<void> _close() async {
    if (_drawn.marks.isNotEmpty) {
      final go = await showConfirmDialog(
        context,
        title: 'Discard the marks?',
        message: 'What you drew on ${widget.name} is not saved.',
        confirmLabel: 'Discard',
        destructive: true,
      );
      if (!go || !mounted) return;
    }
    Navigator.of(context).pop();
  }

  Future<void> _save() async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    final style = Theme.of(context).textTheme.labelLarge!;
    setState(() => _saving = true);
    try {
      final png = await _flatten(_image!, _drawn, style);
      if (!mounted) return;
      Navigator.of(context).pop(
        AnnotatedImage(png: png, notes: _drawn.notes, pins: _drawn.lastPin),
      );
    } on Object catch (error) {
      messenger?.showSnackBar(
        SnackBar(content: Text('The marks could not be saved: $error')),
      );
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: _drawn.marks.isEmpty,
    onPopInvokedWithResult: (popped, _) {
      if (!popped && !_saving) unawaited(_close());
    },
    child: CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): _close,
        for (final meta in [true, false]) ...{
          SingleActivator(LogicalKeyboardKey.keyZ, meta: meta, control: !meta):
              _undo,
          SingleActivator(
            LogicalKeyboardKey.keyZ,
            meta: meta,
            control: !meta,
            shift: true,
          ): _redo,
        },
        const SingleActivator(LogicalKeyboardKey.keyY, control: true): _redo,
      },
      child: Focus(
        focusNode: _keys,
        autofocus: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _bar(context),
            const Divider(height: 1),
            Expanded(child: _ground(context)),
            const Divider(height: 1),
            _noteRow(context),
            _tools(context),
          ],
        ),
      ),
    ),
  );

  Widget _bar(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Insets.xs,
        Insets.xs,
        Insets.sm,
        Insets.xs,
      ),
      child: Row(
        children: [
          IconButton(
            key: const ValueKey('annotate-close'),
            tooltip: 'Close without saving',
            icon: const Icon(AppIcons.x),
            onPressed: _saving ? null : _close,
          ),
          const SizedBox(width: Insets.xs),
          Expanded(
            child: Text(
              widget.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: MonoStyles.label.copyWith(
                color: theme.colorScheme.onSurface,
              ),
            ),
          ),
          IconButton(
            key: const ValueKey('annotate-undo'),
            tooltip: 'Undo',
            icon: const Icon(AppIcons.arrowCounterClockwise),
            onPressed: _drawn.canUndo && !_saving ? _undo : null,
          ),
          IconButton(
            key: const ValueKey('annotate-redo'),
            tooltip: 'Redo',
            icon: const Icon(AppIcons.arrowClockwise),
            onPressed: _drawn.canRedo && !_saving ? _redo : null,
          ),
          const SizedBox(width: Insets.xs),
          FilledButton(
            key: const ValueKey('annotate-save'),
            onPressed: _drawn.marks.isEmpty || _saving ? null : _save,
            child: _saving ? const InlineSpinner() : const Text('Save'),
          ),
        ],
      ),
    );
  }

  Widget _ground(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final image = _image;
    return ColoredBox(
      color: scheme.scrim,
      child: image == null
          ? Center(
              child: _unreadable
                  ? Text(
                      'This image could not be read.',
                      style: TextStyle(color: scheme.onSurfaceVariant),
                    )
                  : const InlineSpinner(
                      size: InlineSpinnerSize.large,
                      semanticsLabel: 'Reading image',
                    ),
            )
          : LayoutBuilder(
              builder: (context, box) {
                final scale = math.min(
                  1.0,
                  math.min(
                    box.maxWidth / image.width,
                    box.maxHeight / image.height,
                  ),
                );
                // One finger draws, so only a pinch or the wheel moves it.
                return InteractiveViewer(
                  panEnabled: false,
                  maxScale: ImageViewer.maxScale,
                  child: Center(
                    child: Listener(
                      key: const ValueKey('annotate-stage'),
                      behavior: HitTestBehavior.opaque,
                      onPointerDown: (event) => _pointerDown(event, scale),
                      onPointerMove: (event) => _pointerMove(event, scale),
                      onPointerUp: (event) => _pointerGone(event, scale),
                      onPointerCancel: (event) =>
                          _pointerGone(event, scale, lost: true),
                      child: CustomPaint(
                        size: Size(image.width * scale, image.height * scale),
                        painter: _MarksPainter(
                          image: image,
                          scale: scale,
                          drawn: _drawn,
                          marks: _drawn.marks,
                          stroke: _strokeMark(),
                          number: Theme.of(context).textTheme.labelLarge!,
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
    );
  }

  /// What the stroke under way will become, drawn as it goes.
  ImageMark? _strokeMark() => _stroke.length < 2
      ? null
      : switch (_tool) {
          _Tool.pin => null,
          _Tool.box => BoxMark(
            _chosen,
            Rect.fromPoints(_stroke.first, _stroke.last),
          ),
          _Tool.pen => PenMark(_chosen, [..._stroke]),
        };

  /// The open pin's note. Always there, or opening one would move the
  /// picture under the pointer; with none open it says what the tool does.
  Widget _noteRow(BuildContext context) {
    final pin = _pin;
    final number = pin == null ? null : _drawn.numberOf(pin);
    return Padding(
      padding: const EdgeInsets.fromLTRB(Insets.md, Insets.sm, Insets.xs, 0),
      child: Row(
        children: [
          Expanded(
            child: TextField(
              key: const ValueKey('annotate-note'),
              controller: _note,
              focusNode: _noteFocus,
              enabled: pin != null && !_saving,
              textInputAction: TextInputAction.done,
              decoration: InputDecoration(
                isDense: true,
                prefixText: number == null ? null : '$number.  ',
                hintText: number != null
                    ? 'Note for pin $number'
                    : switch (_tool) {
                        _Tool.pin => 'Press the picture to add a pin',
                        _Tool.box => 'Drag on the picture to draw a box',
                        _Tool.pen => 'Drag on the picture to draw',
                      },
              ),
              onChanged: pin == null
                  ? null
                  : (note) => _drawn.setNote(pin, note),
              onSubmitted: (_) => _openPin(null),
            ),
          ),
          IconButton(
            key: const ValueKey('annotate-remove-pin'),
            tooltip: number == null ? 'Remove the pin' : 'Remove pin $number',
            icon: const Icon(AppIcons.trash),
            onPressed: pin == null || _saving
                ? null
                : () {
                    _drawn.removePin(pin);
                    _openPin(null);
                  },
          ),
        ],
      ),
    );
  }

  Widget _tools(BuildContext context) {
    final inks = _inks(Theme.of(context).colorScheme);
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Insets.md,
        vertical: Insets.sm,
      ),
      child: Wrap(
        alignment: WrapAlignment.center,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: Insets.lg,
        runSpacing: Insets.xs,
        children: [
          CompactSegmented<_Tool>(
            segments: const [
              ButtonSegment(
                value: _Tool.pin,
                icon: Icon(
                  AppIcons.pushPin,
                  key: ValueKey('annotate-tool-pin'),
                ),
                label: Text('Pin'),
              ),
              ButtonSegment(
                value: _Tool.box,
                icon: Icon(AppIcons.square, key: ValueKey('annotate-tool-box')),
                label: Text('Box'),
              ),
              ButtonSegment(
                value: _Tool.pen,
                icon: Icon(
                  AppIcons.pencilSimple,
                  key: ValueKey('annotate-tool-pen'),
                ),
                label: Text('Pen'),
              ),
            ],
            selected: _tool,
            onChanged: (tool) {
              setState(() => _tool = tool);
              _openPin(null);
            },
          ),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final (i, (:name, :ink)) in inks.indexed)
                _InkButton(
                  key: ValueKey('annotate-ink-$i'),
                  name: name,
                  color: ink.color,
                  selected: i == _ink,
                  onPressed: () => setState(() => _ink = i),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _InkButton extends StatelessWidget {
  const _InkButton({
    required this.name,
    required this.color,
    required this.selected,
    required this.onPressed,
    super.key,
  });

  final String name;
  final Color color;
  final bool selected;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final density = UiDensity.of(context);
    return IconButton(
      tooltip: name,
      isSelected: selected,
      constraints: density.iconConstraints(Chrome.control),
      padding: EdgeInsets.zero,
      onPressed: onPressed,
      icon: Container(
        width: density.iconSize(Chrome.icon),
        height: density.iconSize(Chrome.icon),
        decoration: BoxDecoration(
          color: color,
          shape: BoxShape.circle,
          border: Border.all(
            color: selected ? scheme.onSurface : scheme.outlineVariant,
            width: selected ? 2 : 1,
          ),
        ),
      ),
    );
  }
}

/// How big marks are drawn: a share of the picture, so they read the same on
/// a thumbnail and on a 4K screenshot.
@immutable
class MarkSize {
  const MarkSize._(this.stroke, this.pinRadius);

  factory MarkSize.of(ui.Image image) {
    final longest = math.max(image.width, image.height).toDouble();
    return MarkSize._(math.max(2, longest / 300), math.max(10, longest / 40));
  }

  final double stroke;
  final double pinRadius;
}

class _MarksPainter extends CustomPainter {
  const _MarksPainter({
    required this.image,
    required this.scale,
    required this.drawn,
    required this.marks,
    required this.stroke,
    required this.number,
  });

  final ui.Image image;
  final double scale;
  final ImageAnnotation drawn;

  /// [drawn]'s marks when this was built: what a repaint is decided on.
  final List<ImageMark> marks;
  final ImageMark? stroke;
  final TextStyle number;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(scale);
    canvas.drawImage(
      image,
      Offset.zero,
      Paint()..filterQuality = FilterQuality.medium,
    );
    _paintMarks(canvas, [...marks, ?stroke], drawn, MarkSize.of(image), number);
  }

  @override
  bool shouldRepaint(_MarksPainter old) =>
      old.image != image ||
      old.scale != scale ||
      !identical(old.marks, marks) ||
      old.stroke != stroke ||
      old.number != number;
}

/// Draws [marks] in the picture's own pixels, each over an edge in the
/// colour that reads on it, so it shows on any picture.
void _paintMarks(
  Canvas canvas,
  List<ImageMark> marks,
  ImageAnnotation drawn,
  MarkSize size,
  TextStyle number,
) {
  for (final mark in marks) {
    void line(void Function(Paint paint) draw) {
      for (final (color, width) in [
        (mark.ink.onColor, size.stroke * 2),
        (mark.ink.color, size.stroke),
      ]) {
        draw(
          Paint()
            ..color = color
            ..style = PaintingStyle.stroke
            ..strokeWidth = width
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round,
        );
      }
    }

    switch (mark) {
      case BoxMark(:final rect):
        line((paint) => canvas.drawRect(rect, paint));
      case PenMark(:final points):
        final path = Path()..addPolygon(points, false);
        line((paint) => canvas.drawPath(path, paint));
      case PinMark(:final id, :final at):
        final radius = size.pinRadius;
        canvas
          ..drawCircle(at, radius, Paint()..color = mark.ink.onColor)
          ..drawCircle(
            at,
            radius - size.stroke,
            Paint()..color = mark.ink.color,
          );
        final text = TextPainter(
          text: TextSpan(
            text: '${drawn.numberOf(id)}',
            style: number.copyWith(
              color: mark.ink.onColor,
              fontSize: radius,
              height: 1,
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        text
          ..paint(canvas, at - Offset(text.width / 2, text.height / 2))
          ..dispose();
    }
  }
}

/// [image] with its marks drawn in, as a PNG of the same size.
Future<Uint8List> _flatten(
  ui.Image image,
  ImageAnnotation drawn,
  TextStyle number,
) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder)..drawImage(image, Offset.zero, Paint());
  _paintMarks(canvas, drawn.marks, drawn, MarkSize.of(image), number);
  final picture = recorder.endRecording();
  final flat = await picture.toImage(image.width, image.height);
  picture.dispose();
  try {
    final data = await flat.toByteData(format: ui.ImageByteFormat.png);
    if (data == null) throw StateError('the picture gave no bytes.');
    return data.buffer.asUint8List();
  } finally {
    flat.dispose();
  }
}
