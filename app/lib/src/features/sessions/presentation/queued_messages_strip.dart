import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_session/session.dart';
import 'package:karmashala_ui/icons.dart';
import 'package:karmashala_ui/tokens.dart';

import '../../../app/widgets/adaptive_modal.dart';
import '../../../core/capabilities/capabilities.dart';
import '../../../core/util/clock_provider.dart';
import '../../agents/presentation/usage_chip.dart' show formatResetClock;
import '../application/session_providers.dart';
import '../application/session_queue_providers.dart';
import '../domain/message_reply.dart';
import 'reply_quote.dart';
import 'session_queue_sheet.dart';

/// The messages [sessionId] holds at the server, below the transcript: each
/// a bubble on the sender's side, marked queued and when it will go, with
/// Edit and Cancel at its top while it waits. A delivered one leaves here and
/// shows in the transcript. Never taller than a quarter of the view: past
/// that its bubbles scroll, and with less room than one bubble needs (the
/// keyboard up) it folds to one line that opens the queue.
class QueuedMessagesStrip extends ConsumerWidget {
  const QueuedMessagesStrip({
    super.key,
    required this.sessionId,
    this.onBackToComposer,
    this.folded = false,
    this.inTranscript = const {},
  });

  final String sessionId;

  /// Folded to one line whatever the room: a question open above it needs
  /// the room more than the messages waiting behind it.
  final bool folded;

  /// Puts a failed message's text back in the composer; null offers only
  /// Dismiss.
  final ValueChanged<String>? onBackToComposer;

  /// The person's latest messages as the transcript shows them, by
  /// [sentMessageKey]: a delivered one already there is not shown twice.
  final Set<String> inTranscript;

  /// Below this much room one bubble no longer fits whole.
  static const foldBelow = 104.0;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final messages = ref.watch(sessionQueueProvider(sessionId));
    final delivered = [
      for (final message in ref.watch(recentlyDeliveredProvider(sessionId)))
        if (!inTranscript.contains(sentMessageKey(message.text))) message,
    ];
    if (messages.isEmpty && delivered.isEmpty) return const SizedBox.shrink();
    final quarter = MediaQuery.sizeOf(context).height / 4;
    return LayoutBuilder(
      builder: (context, box) =>
          (folded || box.maxHeight < foldBelow || quarter < foldBelow) &&
              messages.isNotEmpty
          ? _FoldedQueueLine(sessionId: sessionId, messages: messages)
          : _strip(messages, delivered, quarter),
    );
  }

  Widget _strip(
    List<QueuedMessage> messages,
    List<QueuedMessage> delivered,
    double quarter,
  ) {
    final hold = queueHoldOf(messages);
    var place = 0;
    return ConstrainedBox(
      key: const ValueKey('queued-strip'),
      constraints: BoxConstraints(maxHeight: quarter),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: Insets.md,
          vertical: Insets.xs,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (hold != null)
              _HoldLine(sessionId: sessionId, hold: hold, messages: messages),
            Flexible(
              child: SingleChildScrollView(
                primary: false,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // What just went, above what still waits.
                    for (final message in delivered)
                      if (!messages.any((m) => m.id == message.id))
                        _QueuedBubble(
                          key: ValueKey('delivered-${message.id}'),
                          message: message,
                          place: null,
                        ),
                    for (final message in messages)
                      _QueuedBubble(
                        key: ValueKey('queued-${message.id}'),
                        message: message,
                        place: message.state == QueuedMessageState.queued
                            ? ++place
                            : null,
                        onBackToComposer: onBackToComposer,
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The strip folded to one line — how many wait and when they go — that
/// opens the queue.
class _FoldedQueueLine extends ConsumerWidget {
  const _FoldedQueueLine({required this.sessionId, required this.messages});

  final String sessionId;
  final List<QueuedMessage> messages;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final now = ref.watch(clockProvider).nowUtc().toLocal();
    final waiting = messages
        .where((m) => m.state != QueuedMessageState.failed)
        .length;
    final words = waiting == 0
        ? '${messages.length} not sent'
        : '$waiting queued · ${queuedWhenWords(queueHoldOf(messages), now)}';
    final color = waiting == 0 ? scheme.error : scheme.onSurfaceVariant;
    return InkWell(
      key: const ValueKey('queued-strip'),
      onTap: () => showSessionQueue(context, sessionId),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: Insets.md,
          vertical: Insets.xs,
        ),
        child: Row(
          children: [
            Icon(AppIcons.stack, size: Chrome.iconSmall, color: color),
            const SizedBox(width: Insets.xs),
            Expanded(
              child: Text(
                words,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelMedium?.copyWith(color: color),
              ),
            ),
            Icon(
              AppIcons.caretUp,
              size: Chrome.iconSmall,
              color: scheme.onSurfaceVariant,
              semanticLabel: 'Open the queue',
            ),
          ],
        ),
      ),
    );
  }
}

/// Why the queue waits past the turn's end, over its messages.
class _HoldLine extends ConsumerStatefulWidget {
  const _HoldLine({
    required this.sessionId,
    required this.hold,
    required this.messages,
  });

  final String sessionId;
  final QueueHold hold;
  final List<QueuedMessage> messages;

  @override
  ConsumerState<_HoldLine> createState() => _HoldLineState();
}

class _HoldLineState extends ConsumerState<_HoldLine> {
  /// Set while Send next or Resume now is on its way: a resume takes seconds.
  String? _pending;

  String get sessionId => widget.sessionId;
  QueueHold get hold => widget.hold;
  List<QueuedMessage> get messages => widget.messages;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final now = ref.watch(clockProvider).nowUtc().toLocal();
    final caps = ref.watch(capabilitiesProvider);
    final controls = caps.sessionQueueControl;
    final pending = _pending;
    final actions = !controls
        ? const <Widget>[]
        : pending != null
        ? [
            TextButton(
              key: const ValueKey('queue-action-pending'),
              onPressed: null,
              child: Text(pending),
            ),
          ]
        : switch (hold.kind) {
            QueueHoldKind.paused => [
              TextButton(
                key: const ValueKey('queue-send-next'),
                onPressed: () => _sendNext(context),
                child: const Text('Send next'),
              ),
              TextButton(
                key: const ValueKey('queue-cancel-all'),
                onPressed: () => _cancelAll(context),
                child: const Text('Cancel all'),
              ),
            ],
            QueueHoldKind.stopped when caps.mayStart => [
              TextButton(
                key: const ValueKey('queue-resume-now'),
                onPressed: () => _sendNext(context, resuming: true),
                child: const Text('Resume now'),
              ),
            ],
            _ => const <Widget>[],
          };
    return Padding(
      key: const ValueKey('queue-hold'),
      padding: const EdgeInsets.only(bottom: Insets.xs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(
                hold.kind == QueueHoldKind.paused
                    ? AppIcons.pause
                    : AppIcons.clock,
                size: Touch.iconSmall,
                color: scheme.onSurfaceVariant,
              ),
              const SizedBox(width: Insets.xs),
              Expanded(
                child: Text(
                  queueHoldWords(hold, now),
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
          if (actions.isNotEmpty)
            Align(
              alignment: Alignment.centerRight,
              child: Wrap(spacing: Insets.xs, children: actions),
            ),
        ],
      ),
    );
  }

  Future<void> _sendNext(BuildContext context, {bool resuming = false}) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    setState(() => _pending = resuming ? 'Resuming…' : 'Sending…');
    try {
      await ref.read(sessionQueueActionsProvider).sendNext(sessionId);
    } on Object catch (error) {
      final what = resuming ? 'resume it' : 'send it';
      final why = error is DataRefused ? error.message : '$error';
      messenger?.showSnackBar(SnackBar(content: Text('Could not $what: $why')));
    } finally {
      if (mounted) setState(() => _pending = null);
    }
  }

  Future<void> _cancelAll(BuildContext context) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      await ref
          .read(sessionQueueActionsProvider)
          .cancelAll(sessionId, messages);
    } on DataRefused catch (refusal) {
      messenger?.showSnackBar(
        SnackBar(
          content: Text('Could not cancel them all: ${refusal.message}'),
        ),
      );
    }
  }
}

class _QueuedBubble extends ConsumerWidget {
  const _QueuedBubble({
    super.key,
    required this.message,
    required this.place,
    this.onBackToComposer,
  });

  final QueuedMessage message;

  /// Its turn among the queued messages, from 1; null for one that is not
  /// queued.
  final int? place;
  final ValueChanged<String>? onBackToComposer;

  static const _corners = BorderRadius.only(
    topLeft: Radius.circular(Radii.lg),
    topRight: Radius.circular(Radii.lg),
    bottomLeft: Radius.circular(Radii.lg),
    bottomRight: Radius.circular(Insets.xs),
  );

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final failed = message.state == QueuedMessageState.failed;
    final delivered = message.state == QueuedMessageState.delivered;
    final label = switch (message.state) {
      QueuedMessageState.delivering => 'Sending…',
      QueuedMessageState.failed => 'Not sent',
      QueuedMessageState.delivered => 'Delivered',
      _ => 'Queued (${ordinalWord(place ?? 1)})',
    };
    final labelColor = failed ? scheme.error : scheme.onSurfaceVariant;
    final now = ref.watch(clockProvider).nowUtc().toLocal();
    final from = queuedSenderWords(
      message,
      titleOf: (id) => ref.watch(sessionsDataProvider).getById(id)?.title,
    );
    final sendNow =
        message.state == QueuedMessageState.queued &&
        ref.watch(capabilitiesProvider.select((c) => c.sessionQueueManage));
    final compact = TextButton.styleFrom(
      visualDensity: UiDensity.of(context).controlDensity,
      padding: const EdgeInsets.symmetric(horizontal: Insets.sm),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: Insets.xs),
      child: LayoutBuilder(
        builder: (context, box) => Align(
          alignment: Alignment.centerRight,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: box.maxWidth * Chrome.chatBubbleShare,
            ),
            child: DecoratedBox(
              // Outlined, not filled: it has not reached the agent yet.
              decoration: BoxDecoration(
                borderRadius: _corners,
                border: Border.all(
                  color: failed ? scheme.error : scheme.outlineVariant,
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(
                  Radii.lg,
                  Insets.sm,
                  Insets.sm,
                  Insets.xs,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // Its actions ride on its first line, so a long text or a
                    // short strip never takes them out of reach.
                    Row(
                      children: [
                        Icon(
                          failed
                              ? AppIcons.warningCircle
                              : delivered
                              ? AppIcons.checkCircle
                              : AppIcons.clock,
                          size: Touch.iconSmall,
                          color: labelColor,
                        ),
                        const SizedBox(width: Insets.xs),
                        Expanded(
                          child: Text(
                            label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: labelColor,
                            ),
                          ),
                        ),
                        if (message.editable &&
                            botNoticeLine(message.text) == null)
                          TextButton(
                            key: ValueKey('queued-edit-${message.id}'),
                            style: compact,
                            onPressed: () =>
                                editQueuedMessage(context, ref, message),
                            child: const Text('Edit'),
                          ),
                        if (message.editable || failed)
                          TextButton(
                            key: ValueKey('queued-cancel-${message.id}'),
                            style: compact,
                            onPressed: () =>
                                cancelQueuedMessage(context, ref, message),
                            child: Text(failed ? 'Dismiss' : 'Cancel'),
                          ),
                      ],
                    ),
                    if (from != null)
                      Text(
                        from,
                        key: ValueKey('queued-from-${message.id}'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    if (message.state == QueuedMessageState.queued)
                      Text(
                        queuedWhenWords(message.hold, now),
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    const SizedBox(height: Insets.xs),
                    if (splitReply(message.text).reply case final reply?)
                      Padding(
                        padding: const EdgeInsets.only(bottom: Insets.xs),
                        child: ReplyQuote(reply: reply),
                      ),
                    _ClampedText(
                      key: ValueKey('queued-text-${message.id}'),
                      id: message.id,
                      text: queuedMessageWords(message),
                      style: theme.textTheme.bodyMedium,
                    ),
                    if (failed && message.error != null)
                      Padding(
                        padding: const EdgeInsets.only(top: Insets.xs),
                        child: Text(
                          message.error!,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.error,
                          ),
                        ),
                      ),
                    if (failed && onBackToComposer != null)
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton(
                          key: ValueKey('queued-back-${message.id}'),
                          style: compact,
                          onPressed: () => _backToComposer(context, ref),
                          child: const Text('Back to composer'),
                        ),
                      ),
                    // The way past a queue whose turn may never be seen to
                    // end, said for what it is.
                    if (sendNow)
                      Align(
                        alignment: Alignment.centerRight,
                        child: Wrap(
                          alignment: WrapAlignment.end,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: Insets.xs,
                          children: [
                            Text(
                              'Goes at once, even mid-turn.',
                              key: ValueKey(
                                'queued-send-now-note-${message.id}',
                              ),
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                            TextButton(
                              key: ValueKey('queued-send-now-${message.id}'),
                              style: compact,
                              onPressed: () =>
                                  sendQueuedMessageNow(context, ref, message),
                              child: const Text('Send now'),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// The text goes back to the box, then the failed row is dismissed.
  Future<void> _backToComposer(BuildContext context, WidgetRef ref) async {
    onBackToComposer?.call(message.text);
    await cancelQueuedMessage(context, ref, message);
  }
}

/// Who queued [message], when it was not the person: another session, its
/// delegated work, or a schedule. Null for the person's own.
String? queuedSenderWords(
  QueuedMessage message, {
  required String? Function(String sessionId) titleOf,
}) {
  final id = message.originId;
  final title = id == null ? null : titleOf(id);
  final named = title == null ? 'another session' : '"$title"';
  return switch (message.origin) {
    QueuedMessageOrigin.mcp => 'From $named',
    QueuedMessageOrigin.delegation => 'Results from $named',
    QueuedMessageOrigin.automation when botNoticeLine(message.text) != null =>
      'From Karmashala',
    QueuedMessageOrigin.automation => 'From a scheduled resume',
    _ => null,
  };
}

/// What a person reads of [message]: for the server's word about an approval
/// its line, as the transcript draws it, without what it tells the agent.
String queuedMessageWords(QueuedMessage message) =>
    botNoticeLine(message.text) ?? splitReply(message.text).rest;

/// Delivers queued [message] now, ahead of the rest; a refusal is said.
Future<void> sendQueuedMessageNow(
  BuildContext context,
  WidgetRef ref,
  QueuedMessage message,
) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  try {
    await ref
        .read(sessionQueueActionsProvider)
        .sendNow(message.sessionId, message.id);
  } on DataRefused catch (refusal) {
    messenger?.showSnackBar(
      SnackBar(content: Text('Could not send it now: ${refusal.message}')),
    );
  }
}

/// Cancels queued [message], or dismisses a failed one; a refusal is said.
Future<void> cancelQueuedMessage(
  BuildContext context,
  WidgetRef ref,
  QueuedMessage message,
) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  try {
    await ref
        .read(sessionQueueActionsProvider)
        .cancel(message.sessionId, message.id);
  } on DataRefused catch (refusal) {
    messenger?.showSnackBar(
      SnackBar(content: Text('Could not cancel it: ${refusal.message}')),
    );
  }
}

/// Asks for [message]'s new text and replaces it at the server.
Future<void> editQueuedMessage(
  BuildContext context,
  WidgetRef ref,
  QueuedMessage message,
) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final actions = ref.read(sessionQueueActionsProvider);
  final (:reply, :rest) = splitReply(message.text);
  final words = await showAdaptiveModal<String>(
    context: context,
    title: 'Edit queued message',
    builder: (context) => _EditQueuedBody(initial: rest),
  );
  if (words == null || words == rest) return;
  final text = reply?.render(words) ?? words;
  try {
    await actions.edit(message.sessionId, message.id, text);
  } on DataRefused catch (refusal) {
    messenger?.showSnackBar(
      SnackBar(content: Text('Could not edit it: ${refusal.message}')),
    );
  }
}

/// A queued message's text, three lines at most until expanded: a long one
/// must not crowd the composer.
class _ClampedText extends StatefulWidget {
  const _ClampedText({
    super.key,
    required this.id,
    required this.text,
    required this.style,
  });

  static const maxLines = 3;

  final String id;
  final String text;
  final TextStyle? style;

  @override
  State<_ClampedText> createState() => _ClampedTextState();
}

class _ClampedTextState extends State<_ClampedText> {
  var _expanded = false;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final painter = TextPainter(
        text: TextSpan(text: widget.text, style: widget.style),
        maxLines: _ClampedText.maxLines,
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
      )..layout(maxWidth: box.maxWidth);
      final overflows = painter.didExceedMaxLines;
      painter.dispose();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            widget.text,
            style: widget.style,
            maxLines: _expanded ? null : _ClampedText.maxLines,
            overflow: _expanded ? null : TextOverflow.ellipsis,
          ),
          if (overflows)
            TextButton(
              key: ValueKey('queued-expand-${widget.id}'),
              onPressed: () => setState(() => _expanded = !_expanded),
              child: Text(_expanded ? 'Show less' : 'Show more'),
            ),
        ],
      );
    },
  );
}

class _EditQueuedBody extends StatefulWidget {
  const _EditQueuedBody({required this.initial});

  final String initial;

  @override
  State<_EditQueuedBody> createState() => _EditQueuedBodyState();
}

class _EditQueuedBodyState extends State<_EditQueuedBody> {
  late final _text = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: Insets.lg),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          key: const ValueKey('queued-edit-field'),
          controller: _text,
          autofocus: true,
          minLines: 2,
          maxLines: 8,
          decoration: const InputDecoration(border: OutlineInputBorder()),
        ),
        const SizedBox(height: Insets.md),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            TextButton(
              key: const ValueKey('queued-edit-cancel'),
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Cancel'),
            ),
            const SizedBox(width: Insets.sm),
            // An empty message cannot be queued: Cancel the message instead.
            ValueListenableBuilder(
              valueListenable: _text,
              builder: (context, value, _) => FilledButton(
                key: const ValueKey('queued-edit-save'),
                onPressed: value.text.trim().isEmpty
                    ? null
                    : () => Navigator.of(context).pop(_text.text),
                child: const Text('Save'),
              ),
            ),
          ],
        ),
      ],
    ),
  );
}

/// What holds [messages]' queue, as the server marks its queued ones; null
/// when nothing does, or the server is too old to say.
QueueHold? queueHoldOf(List<QueuedMessage> messages) {
  for (final message in messages) {
    if (message.state == QueuedMessageState.queued) return message.hold;
  }
  return null;
}

/// [hold] in words, its time on this machine's clock.
String queueHoldWords(QueueHold hold, DateTime now) {
  final until = hold.until;
  final at = until == null ? null : formatResetClock(until, now);
  return switch (hold.kind) {
    QueueHoldKind.limit when at != null => 'Held until the limit resets · $at',
    QueueHoldKind.limit => 'Held — the agent stopped on its usage limit',
    QueueHoldKind.scheduled when at != null =>
      'Held until the scheduled resume · $at',
    QueueHoldKind.scheduled => 'Held until the scheduled resume',
    QueueHoldKind.paused => 'Paused — nothing more goes until you say',
    QueueHoldKind.stopped => "Waiting — this session isn't running",
    QueueHoldKind.typedInput =>
      "Waiting — text typed in the agent's terminal is not sent yet. Send or "
          'clear it there, or use Send now',
  };
}

/// When a queued message held by [hold] will go, in words.
String queuedWhenWords(QueueHold? hold, DateTime now) {
  final until = hold?.until;
  final at = until == null ? null : formatResetClock(until, now);
  return switch (hold?.kind) {
    null => 'Sends when the agent finishes its turn',
    QueueHoldKind.paused => 'Paused: nothing goes until you resume',
    QueueHoldKind.stopped =>
      'Waiting: the session is stopped (resumes on send)',
    QueueHoldKind.typedInput =>
      "Waiting: send or clear what is typed in the agent's terminal",
    QueueHoldKind.limit when at != null => 'Held: usage limit until $at',
    QueueHoldKind.limit => 'Held: usage limit',
    QueueHoldKind.scheduled when at != null => 'Held: scheduled resume at $at',
    QueueHoldKind.scheduled => 'Held: until the scheduled resume',
  };
}

/// [text] as the transcript and the queue can both be matched by: its words
/// without the images block, whitespace collapsed.
String sentMessageKey(String text) =>
    splitAttachedImages(text).text.replaceAll(RegExp(r'\s+'), ' ').trim();

/// The heading the composer puts over the paths of a message's images.
const kAttachedImagesHeading = 'Attached image(s):';

/// [text] without its [kAttachedImagesHeading] block, and that block's
/// image paths in order; no block leaves the text whole.
({String text, List<String> images}) splitAttachedImages(String text) {
  final lines = text.split('\n');
  final at = lines.indexWhere((l) => l.trim() == kAttachedImagesHeading);
  if (at < 0) return (text: text, images: const []);
  var end = at + 1;
  final images = <String>[];
  while (end < lines.length && lines[end].trim().isNotEmpty) {
    images.add(lines[end].trim());
    end++;
  }
  return (
    text: [...lines.sublist(0, at), ...lines.sublist(end)].join('\n').trim(),
    images: images,
  );
}

/// The session bar's word on what waits — `2 queued`, `Paused · 2` — seen
/// from the terminal view too, where the strip is not; tapped, it opens the
/// queue. Nothing, and no width, while nothing waits.
class QueuedCountChip extends ConsumerWidget {
  const QueuedCountChip({required this.sessionId, super.key});

  final String sessionId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final messages = ref.watch(sessionQueueProvider(sessionId));
    final waiting = messages
        .where((m) => m.state != QueuedMessageState.failed)
        .length;
    final failed = messages.length - waiting;
    if (messages.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final hold = queueHoldOf(messages);
    final now = ref.watch(clockProvider).nowUtc().toLocal();
    final label = switch (hold?.kind) {
      _ when waiting == 0 => '$failed not sent',
      QueueHoldKind.paused => 'Paused · $waiting',
      QueueHoldKind.stopped || QueueHoldKind.typedInput => 'Waiting · $waiting',
      QueueHoldKind.limit || QueueHoldKind.scheduled => 'Held · $waiting',
      null => '$waiting queued',
    };
    final tooltip = [
      waiting == 1 ? '1 message waits' : '$waiting messages wait',
      if (waiting > 0) queuedWhenWords(hold, now),
      if (failed > 0 && waiting > 0) '$failed not sent',
    ].join(' · ');
    final color = waiting == 0 ? scheme.error : scheme.onSurfaceVariant;
    final corners = BorderRadius.circular(Radii.sm);
    return Padding(
      padding: const EdgeInsets.only(right: Insets.xs),
      child: Tooltip(
        message: tooltip,
        child: Semantics(
          label: tooltip,
          button: true,
          excludeSemantics: true,
          child: InkWell(
            key: const ValueKey('queued-count'),
            borderRadius: corners,
            onTap: () => showSessionQueue(context, sessionId),
            child: Container(
              padding: const EdgeInsets.symmetric(
                horizontal: Insets.sm,
                vertical: Insets.tight,
              ),
              decoration: BoxDecoration(
                borderRadius: corners,
                border: Border.all(color: scheme.outlineVariant),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    hold?.kind == QueueHoldKind.paused
                        ? AppIcons.pause
                        : AppIcons.stack,
                    size: Chrome.iconSmall,
                    color: color,
                  ),
                  const SizedBox(width: Insets.xs),
                  Text(
                    label,
                    maxLines: 1,
                    softWrap: false,
                    style: theme.textTheme.labelSmall?.copyWith(color: color),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// [n] as an ordinal: 1st, 2nd, 3rd, 11th, 22nd.
String ordinalWord(int n) {
  final teen = n % 100 >= 11 && n % 100 <= 13;
  final suffix = teen
      ? 'th'
      : switch (n % 10) {
          1 => 'st',
          2 => 'nd',
          3 => 'rd',
          _ => 'th',
        };
  return '$n$suffix';
}
