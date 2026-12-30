// The markers for jumping between the person's own messages: a rail on the
// chat's right edge with a list on hover, and a button and sheet on a phone.

part of '../chat_transcript.dart';

/// One message the person sent, as the markers show it.
@immutable
class _Marker {
  const _Marker(this.index, this.line, this.at);

  /// Its place among the held messages.
  final int index;

  /// Its first line that has words on it.
  final String line;
  final DateTime? at;
}

/// The person's own messages among [messages], each by its first line;
/// [hidden] leaves out the ones a closed rewind fold hides. A background run's
/// notice comes in the person's name and is not theirs.
List<_Marker> _markersOf(
  List<ChatMessage> messages, {
  bool Function(int index)? hidden,
}) => [
  for (var i = 0; i < messages.length; i++)
    if (messages[i].role == 'user' &&
        messages[i].queueState != QueuedState.retired &&
        !(hidden?.call(i) ?? false) &&
        taskNotificationLine(messages[i].text) == null)
      if (_firstLineOf(messages[i].text) case final line?)
        _Marker(i, line, messages[i].at),
];

String? _firstLineOf(String text) {
  for (final line in text.split('\n')) {
    final words = line.trim();
    if (words.isNotEmpty) return words;
  }
  return null;
}

String _markerTime(DateTime at) {
  final local = at.toLocal();
  return '${local.hour.toString().padLeft(2, '0')}:'
      '${local.minute.toString().padLeft(2, '0')}';
}

/// Enters a built row in [rows] under its [ordinal] for as long as it is
/// built, so the markers can read where it sits.
class _RowMark extends StatefulWidget {
  const _RowMark({
    required this.ordinal,
    required this.rows,
    required this.child,
  });

  final int ordinal;
  final Map<int, BuildContext> rows;
  final Widget child;

  @override
  State<_RowMark> createState() => _RowMarkState();
}

class _RowMarkState extends State<_RowMark> {
  @override
  void initState() {
    super.initState();
    widget.rows[widget.ordinal] = context;
  }

  @override
  void didUpdateWidget(_RowMark old) {
    super.didUpdateWidget(old);
    if (old.ordinal != widget.ordinal || !identical(old.rows, widget.rows)) {
      if (identical(old.rows[old.ordinal], context)) {
        old.rows.remove(old.ordinal);
      }
      widget.rows[widget.ordinal] = context;
    }
  }

  @override
  void dispose() {
    if (identical(widget.rows[widget.ordinal], context)) {
      widget.rows.remove(widget.ordinal);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// **The rail**: a tick per message the person sent, the one in view longer
/// and in the accent; hovering the ticks opens the list beside them, a click on a
/// tick or a row jumps there. The edge above and below them is the chat's.
class _MarkerRail extends StatefulWidget {
  const _MarkerRail({
    required this.markers,
    required this.current,
    required this.onJump,
  });

  final List<_Marker> markers;

  /// The index of the message in view, among the held messages.
  final ValueListenable<int?> current;
  final ValueChanged<int> onJump;

  @override
  State<_MarkerRail> createState() => _MarkerRailState();
}

class _MarkerRailState extends State<_MarkerRail> {
  bool _open = false;
  Timer? _closing;

  void _show() {
    _closing?.cancel();
    if (!_open) setState(() => _open = true);
  }

  /// A moment's grace: the pointer crossing the gap between the rail and
  /// the list must not close it.
  void _hideSoon() {
    _closing?.cancel();
    _closing = Timer(Motion.base, () {
      if (mounted) setState(() => _open = false);
    });
  }

  void _jump(int index) {
    _closing?.cancel();
    setState(() => _open = false);
    widget.onJump(index);
  }

  @override
  void dispose() {
    _closing?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      // The list takes what the pane can spare beside the rail.
      final room = constraints.maxWidth - Chrome.chatMarkerRail - Insets.sm;
      final count = widget.markers.length;
      final height = math.min(
        constraints.maxHeight,
        Chrome.chatMarkerGap * (count - 1) + Insets.md * 2,
      );
      return MouseRegion(
        hitTestBehavior: HitTestBehavior.deferToChild,
        onEnter: (_) => _show(),
        onExit: (_) => _hideSoon(),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_open && room > 0)
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: math.min(DialogWidth.popover, room),
                    maxHeight: constraints.maxHeight,
                  ),
                  child: _MarkerList(
                    markers: widget.markers,
                    current: widget.current,
                    onJump: _jump,
                    floating: true,
                  ),
                ),
              ),
            Center(
              child: Semantics(
                label: 'Your messages',
                child: GestureDetector(
                  key: const ValueKey('chat-markers-rail'),
                  behavior: HitTestBehavior.opaque,
                  onTapUp: (details) {
                    final at = _tickAt(details.localPosition.dy, height, count);
                    if (at != null) _jump(widget.markers[at].index);
                  },
                  child: SizedBox(
                    width: Chrome.chatMarkerRail,
                    height: height,
                    child: ValueListenableBuilder<int?>(
                      valueListenable: widget.current,
                      builder: (context, current, _) => CustomPaint(
                        painter: _MarkerTicks(
                          count: widget.markers.length,
                          current: widget.markers.indexWhere(
                            (m) => m.index == current,
                          ),
                          tick: Theme.of(context).colorScheme.outline,
                          accent: Theme.of(context).colorScheme.primary,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    },
  );
}

/// Where tick [i] of [count] sits down a rail [height] tall: spaced at most
/// [Chrome.chatMarkerGap] apart, closer when that does not fit, and centred.
double _tickY(int i, int count, double height) {
  final gap = count < 2
      ? 0.0
      : math.min(Chrome.chatMarkerGap, height / (count - 1) * 0.98);
  final span = gap * (count - 1);
  return (height - span) / 2 + gap * i;
}

/// The tick nearest [dy] on a rail [height] tall, or null for none.
int? _tickAt(double dy, double height, int count) {
  if (count == 0) return null;
  var best = 0;
  var bestDistance = double.infinity;
  for (var i = 0; i < count; i++) {
    final distance = (_tickY(i, count, height) - dy).abs();
    if (distance < bestDistance) {
      best = i;
      bestDistance = distance;
    }
  }
  return best;
}

class _MarkerTicks extends CustomPainter {
  const _MarkerTicks({
    required this.count,
    required this.current,
    required this.tick,
    required this.accent,
  });

  final int count;

  /// The tick in view, by its place among the ticks; -1 for none.
  final int current;
  final Color tick;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..strokeWidth = Chrome.chatMarkerTickWeight
      ..strokeCap = StrokeCap.round;
    for (var i = 0; i < count; i++) {
      final y = _tickY(i, count, size.height);
      final own = i == current;
      final length = own ? Chrome.chatMarkerTickCurrent : Chrome.chatMarkerTick;
      paint.color = own ? accent : tick;
      canvas.drawLine(
        Offset(size.width - Insets.xs - length, y),
        Offset(size.width - Insets.xs, y),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_MarkerTicks old) =>
      old.count != count ||
      old.current != current ||
      old.tick != tick ||
      old.accent != accent;
}

/// The person's messages, newest last, each by its first line and time; the
/// one in view marked. Floating beside the rail, or the body of the phone's
/// sheet.
class _MarkerList extends StatelessWidget {
  const _MarkerList({
    required this.markers,
    required this.current,
    required this.onJump,
    this.floating = false,
  });

  final List<_Marker> markers;
  final ValueListenable<int?> current;
  final ValueChanged<int> onJump;
  final bool floating;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final touch = UiDensity.of(context).isTouch || !floating;
    final now = current.value;
    // Opened where the reader is: the row in view, or the newest.
    final focus = markers.indexWhere((m) => m.index == now);
    final rowHeight = touch ? Touch.target : Chrome.menuRow;
    final list = ListView.builder(
      key: const ValueKey('chat-markers-list'),
      shrinkWrap: true,
      padding: const EdgeInsets.symmetric(vertical: Insets.xs),
      controller: ScrollController(
        initialScrollOffset:
            math.max(0, (focus < 0 ? markers.length : focus) - 3) * rowHeight,
      ),
      itemExtent: rowHeight,
      itemCount: markers.length,
      itemBuilder: (context, i) {
        final marker = markers[i];
        final own = marker.index == now;
        return Material(
          color: own ? StateLayers.selected(scheme) : Colors.transparent,
          child: InkWell(
            onTap: () => onJump(marker.index),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: Insets.md),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      marker.line,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium,
                    ),
                  ),
                  if (marker.at case final at?) ...[
                    const SizedBox(width: Insets.sm),
                    Text(
                      _markerTime(at),
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
    if (!floating) return list;
    return Material(
      elevation: Elevations.popup,
      color: scheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(Radii.md),
      clipBehavior: Clip.antiAlias,
      child: list,
    );
  }
}

/// A phone's way to the list: a button over the chat's top corner, opening
/// the list as a sheet.
class _MarkerButton extends StatelessWidget {
  const _MarkerButton({
    required this.markers,
    required this.current,
    required this.onJump,
  });

  final List<_Marker> markers;
  final ValueListenable<int?> current;
  final ValueChanged<int> onJump;

  @override
  Widget build(BuildContext context) => FloatingActionButton.small(
    key: const ValueKey('chat-markers-button'),
    heroTag: null,
    tooltip: 'Your messages',
    onPressed: () => showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheet) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(sheet).height * 0.6,
          ),
          child: _MarkerList(
            markers: markers,
            current: current,
            onJump: (index) {
              Navigator.of(sheet).pop();
              onJump(index);
            },
          ),
        ),
      ),
    ),
    child: const Icon(AppIcons.list, semanticLabel: 'Your messages'),
  );
}
