// Replying to a message: what is quoted of it, and the way back to it.

part of '../chat_transcript.dart';

/// What a reply to [message] quotes, or null when it is nobody's words: a
/// tool call, a notice, or a message the agent has not read yet.
MessageReply? replyTo(ChatMessage message) {
  switch (message.role) {
    case 'agent':
      final (_, words) = splitThinking(
        message.text,
        explicit: message.thinking,
      );
      final excerpt = replyExcerptOf(words);
      return excerpt.isEmpty
          ? null
          : MessageReply(author: ReplyAuthor.agent, excerpt: excerpt);
    case 'user':
      if (message.queueState == QueuedState.waiting ||
          botNoticeLine(message.text) != null ||
          taskNotificationLine(message.text) != null ||
          _interruptionNote.hasMatch(message.text.trim())) {
        return null;
      }
      final (:text, :images) = splitAttachedImages(
        splitReply(_personsWords(message)).rest,
      );
      var excerpt = replyExcerptOf(text);
      if (excerpt.isEmpty && (images.isNotEmpty || message.images.isNotEmpty)) {
        excerpt = 'An image';
      }
      return excerpt.isEmpty
          ? null
          : MessageReply(author: ReplyAuthor.person, excerpt: excerpt);
    default:
      return null;
  }
}

/// A row's place in the list, for scrolling back to it: known by its ordinal
/// while it is built, and washed for a moment once a reply led there.
class _RowAnchor extends StatefulWidget {
  const _RowAnchor({
    required this.ordinal,
    required this.rows,
    required this.lit,
    required this.onPressed,
    required this.child,
    super.key,
  });

  final int ordinal;
  final Map<int, BuildContext> rows;
  final ValueListenable<int?> lit;

  /// A pointer went down on the row: the message a menu then opens on.
  final ValueChanged<int> onPressed;
  final Widget child;

  @override
  State<_RowAnchor> createState() => _RowAnchorState();
}

class _RowAnchorState extends State<_RowAnchor> {
  @override
  void initState() {
    super.initState();
    widget.rows[widget.ordinal] = context;
  }

  @override
  void didUpdateWidget(_RowAnchor old) {
    super.didUpdateWidget(old);
    if (old.ordinal == widget.ordinal) return;
    if (identical(widget.rows[old.ordinal], context)) {
      widget.rows.remove(old.ordinal);
    }
    widget.rows[widget.ordinal] = context;
  }

  @override
  void dispose() {
    if (identical(widget.rows[widget.ordinal], context)) {
      widget.rows.remove(widget.ordinal);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Listener(
    onPointerDown: (_) => widget.onPressed(widget.ordinal),
    child: ValueListenableBuilder<int?>(
      valueListenable: widget.lit,
      builder: (context, lit, child) => ColoredBox(
        color: lit == widget.ordinal
            ? StateLayers.selected(Theme.of(context).colorScheme)
            : Colors.transparent,
        child: child,
      ),
      child: widget.child,
    ),
  );
}

mixin _TranscriptReplies on State<ChatTranscriptView>, _TranscriptTurnMemo {
  ScrollController get _scroll;
  bool get _canLoadEarlier;

  /// Draws every held message from [index] on.
  void _showFrom(int index);

  /// The built rows, by their ordinal in the whole conversation.
  final _rows = <int, BuildContext>{};

  /// The row a reply led to, washed while it is set.
  final _lit = ValueNotifier<int?>(null);
  Timer? _unlight;

  /// How long the row stays washed.
  static const _litFor = Duration(seconds: 2);

  /// The most views walked up for one row.
  static const _seekLimit = 400;

  /// Where an original lands: a little under the top edge.
  static const _originalAlignment = 0.1;

  /// The row last pressed, which the selection's menu is about.
  int? _pressed;

  void _press(int ordinal) => _pressed = ordinal;

  void _disposeReplies() {
    _unlight?.cancel();
    _lit.dispose();
  }

  /// Reply and Ask on the side, in the menu a long press or a right click
  /// opens on a message.
  List<ContextMenuButtonItem> _messageMenuItems() {
    final onReply = widget.onReply;
    final onAskAside = widget.onAskAside;
    final index = (_pressed ?? -1) - widget.firstOrdinal;
    if (index < 0 || index >= widget.messages.length) return const [];
    final reply = replyTo(widget.messages[index]);
    if (reply == null) return const [];
    return [
      if (onReply != null)
        ContextMenuButtonItem(label: 'Reply', onPressed: () => onReply(reply)),
      if (onAskAside != null)
        ContextMenuButtonItem(
          label: 'Ask on the side',
          onPressed: () => onAskAside(reply),
        ),
    ];
  }

  /// The message the reply at [index] quotes: the nearest one before it that
  /// reads the same.
  int? _originalOf(int index) {
    final reply = splitReply(_personsWords(widget.messages[index])).reply;
    if (reply == null) return null;
    for (var i = index - 1; i >= 0; i--) {
      if (replyTo(widget.messages[i]) == reply) return i;
    }
    return null;
  }

  /// Scrolls to the message the reply at [index] quotes. A lazy list does
  /// not know where an unbuilt row is, so it is walked up a view at a time.
  Future<void> _toOriginal(int index) async {
    final at = _originalOf(index);
    if (at == null) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            _canLoadEarlier
                ? 'That message is further back. Load earlier messages to '
                      'reach it.'
                : 'That message is no longer in this conversation.',
          ),
        ),
      );
      return;
    }
    final ordinal = widget.firstOrdinal + at;
    _readFolds();
    if (_folds[at] case final fold?
        when !_openFolds.contains(widget.firstOrdinal + fold)) {
      _toggleFold(fold);
    }
    _showFrom(at);
    await WidgetsBinding.instance.endOfFrame;
    for (var step = 0; step < _seekLimit; step++) {
      if (!mounted || !_scroll.hasClients) return;
      final row = _rows[ordinal];
      if (row != null && row.mounted) {
        await Scrollable.ensureVisible(
          row,
          alignment: _originalAlignment,
          duration: Motion.of(context).base,
          curve: Motion.enter,
        );
        if (mounted) _light(ordinal);
        return;
      }
      final position = _scroll.position;
      final next = math.max(
        position.minScrollExtent,
        position.pixels - position.viewportDimension,
      );
      if (next == position.pixels) return;
      position.jumpTo(next);
      await WidgetsBinding.instance.endOfFrame;
    }
  }

  void _light(int ordinal) {
    _unlight?.cancel();
    _lit.value = ordinal;
    _unlight = Timer(_litFor, () => _lit.value = null);
  }
}
