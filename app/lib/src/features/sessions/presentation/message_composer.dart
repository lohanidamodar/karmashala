import 'package:karmashala_core/logging.dart';
import 'package:karmashala_core/util.dart';
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:agent_cli/process.dart' show formatBytes;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:pasteboard/pasteboard.dart';

import 'package:karmashala_ui/icons.dart';
import 'package:karmashala_ui/tokens.dart';
import 'package:karmashala_ui/picking.dart';
import 'package:karmashala_ui/primitives.dart';
import 'package:karmashala_ui/menus.dart';
import 'package:karmashala_session/mentions.dart';

import '../../../app/widgets/adaptive_modal.dart';
import '../../../core/lifecycle/keyboard_focus_keeper.dart';
import '../domain/composer_draft_file.dart';
import '../domain/composer_mentions.dart';
import '../domain/image_annotation.dart';
import '../domain/message_reply.dart';
import 'image_annotator.dart';
import 'mention_text_controller.dart';
import 'reply_quote.dart';

export '../domain/composer_draft_file.dart';
export '../domain/composer_mentions.dart';
export 'mention_text_controller.dart' show MentionTextController;

part 'message_composer/attachment.dart';
part 'message_composer/attachment_chips.dart';
part 'message_composer/attaching.dart';
part 'message_composer/command_palette.dart';
part 'message_composer/mention_palette.dart';
part 'message_composer/toolbar.dart';

/// How many lines of [style] fit [height], between 1 and 12. Unbounded means
/// the composer's full twelve.
@visibleForTesting
int composerLinesThatFit(
  double height, {
  required TextStyle? style,
  required TextScaler textScaler,
}) {
  const most = 12;
  if (!height.isFinite) return most;
  final painter = TextPainter(
    text: TextSpan(text: ' ', style: style),
    textDirection: TextDirection.ltr,
    textScaler: textScaler,
  )..layout();
  final line = painter.preferredLineHeight;
  painter.dispose();
  return (height / line).floor().clamp(1, most);
}

/// One entry of the composer's snippets menu: what it is called, and the text
/// it puts in the box. Plain values, so the composer knows nothing of where
/// the library lives.
class ComposerSnippet {
  const ComposerSnippet({required this.label, required this.text});

  final String label;
  final String text;
}

/// A slash command the agent accepts, offered when the box starts with "/".
class ComposerCommand {
  const ComposerCommand({
    required this.name,
    required this.description,
    this.hint,
  });

  /// Without the slash.
  final String name;
  final String description;

  /// What the agent says to type after it, when it takes input.
  final String? hint;
}

/// The session message box: text plus image attachments. On send the images are
/// saved and their paths appended, so the agent can read them.
///
/// Board N2 draws it as **one object**: the attachment chips, the text, and a
/// toolbar of attach, snippets and a round send, inside one rounded card. It
/// holds nothing else — mode, model and the view switch are the pane's status
/// line's (owner, 2026-09-28: one place per control).
class MessageComposer extends StatefulWidget {
  const MessageComposer({
    required this.onSend,
    required this.hintText,
    this.enabled = true,
    this.chips = const [],
    this.controller,
    this.snippets,
    this.commands,
    this.mentions,
    this.imagesGoAsImages,
    this.server,
    this.attaches = true,
    this.camera,
    this.droppedFiles,
    this.takeServerFiles,
    this.serverFilesWaiting,
    this.focusRequests,
    this.takesKeysOnOpen,
    this.files,
    this.working = false,
    this.uncertain = false,
    this.onStop,
    this.reply,
    this.onCancelReply,
    this.onAskAside,
    this.readImage,
    this.draftOf,
    this.onSending,
    super.key,
  });

  /// Whose message the box holds. A send under way when it changes finishes
  /// as it began, and leaves the box, by then another's, alone.
  final Object? draftOf;

  /// Told the words and file paths of a message as it sets off, and by the
  /// answer how it ended: whoever keeps the box as a draft leaves them out
  /// meanwhile.
  final void Function({required bool sent}) Function(
    String typed,
    Set<String> files,
  )?
  onSending;

  /// Reads an attached picture that is on the server by its path, to be
  /// marked up here; null leaves Annotate off one.
  final Future<Uint8List> Function(String path)? readImage;

  /// Asks the box's words beside the conversation instead of in it; null
  /// offers no such thing.
  final VoidCallback? onAskAside;

  /// The message being answered, drawn over the text with a way to drop it.
  /// The host quotes it in what is sent.
  final MessageReply? reply;
  final VoidCallback? onCancelReply;

  /// Whether the agent's turn runs. While it does, the round button is Stop
  /// (■) with the box empty, and Stop stands beside Send once something is
  /// typed — Send still queues. Without [onStop] Stop is never offered.
  final bool working;

  /// Whether [working] is only a guess: Send then stands beside Stop even
  /// with the box empty, so a turn that may be over never hides it.
  final bool uncertain;

  /// Stops the running turn.
  final VoidCallback? onStop;

  /// Whether files may be attached at all: false hides Attach and ignores a
  /// pasted or keyboard-inserted image (a phone not granted `send_attachment`).
  final bool attaches;

  /// Sends the composed message (text + appended image paths). Awaited so the
  /// composer can show a busy state.
  final Future<void> Function(String text) onSend;
  final String hintText;
  final bool enabled;

  /// Controls shown in a row beneath the text box. A slot rather than a widget
  /// this class builds, so the composer keeps knowing nothing about sessions.
  final List<Widget> chips;

  /// The text box's controller, when the caller needs to put something in it.
  /// Supplied means owned: the caller disposes it, else the composer does.
  final TextEditingController? controller;

  /// The snippets the toolbar's menu offers, read each time it opens. Null
  /// hides the button: a host with no library has nothing to offer.
  final List<ComposerSnippet> Function()? snippets;

  /// The agent's slash commands, read as the box's text changes: typing "/"
  /// lists them and picking one puts it in the box. Null offers none.
  final List<ComposerCommand> Function()? commands;

  /// What "@" offers, and what a mention is sent as. Null offers nothing.
  /// A [MentionTextController] as [controller] draws mentions as chips.
  final ComposerMentions? mentions;

  /// Whether an attached image reaches the agent as an image rather than as
  /// its path, read when the chips are drawn. Null is "as its path".
  final bool Function()? imagesGoAsImages;

  /// The server the agent runs on, read when an image is pasted or attached.
  /// Null, or one on this machine, keeps today's client temp files. One
  /// elsewhere (spec decision 11) has pasted images uploaded to it, offers
  /// "This device" or its own files to attach, and is sent its own paths.
  final PickServer Function()? server;

  /// Read when attach opens at touch density; [DevicePhotos] add "Photos"
  /// (the gallery) and "Take a photo", uploaded like any device file. Null,
  /// or answering null, offers neither.
  final DevicePhotos? Function()? camera;

  /// Paths on this machine dropped onto whatever hosts the composer, each
  /// batch attached as if picked from this device.
  final Stream<List<String>>? droppedFiles;

  /// Takes the files already on the server that wait for this composer — what
  /// *Attach to chat* on an open file queued — removing them from wherever
  /// they wait. Each is attached by path with nothing uploaded, and each path
  /// is **spelled for the agent** already, so it is sent exactly as it comes.
  ///
  /// **Pulled, never pushed**: the composer calls it only when it can attach
  /// at once — attaching allowed, enabled, not busy — so a file is never taken
  /// and then refused. Until then the files stay where they wait, and they are
  /// taken when the box mounts, when [serverFilesWaiting] says more arrived,
  /// and when the box becomes able again (enabled, attaching granted, or a
  /// send finished).
  final List<String> Function()? takeServerFiles;

  /// Notifies when files arrive for [takeServerFiles] to hand over.
  final Listenable? serverFilesWaiting;

  /// Notifies when the box should take the keyboard, its cursor at the end:
  /// a message put back in it to edit.
  final Listenable? focusRequests;

  /// Read once, after the box first draws: whether it was opened to be typed
  /// in. Never at touch density, where the keyboard would cover the chat.
  final bool Function()? takesKeysOnOpen;

  /// The box's files, for a host that keeps them with its draft. Supplied
  /// means owned, like [controller].
  final ComposerFilesController? files;

  @override
  State<MessageComposer> createState() => _MessageComposerState();
}

/// **The files in a composer's box**, for its host to keep with the draft's
/// text while no view of the session is open, and to put back: what a
/// [TextEditingController] is to the words. Files put before a box mounts, or
/// left by one that unmounted, wait here for the next.
class ComposerFilesController {
  _ComposerAttaching? _box;
  var _waiting = <ComposerDraftFile>[];

  bool get isEmpty => _waiting.isEmpty && !(_box?._holdsFiles ?? false);

  /// Every file in the box, taken out of it.
  List<ComposerDraftFile> take() {
    final box = _box;
    final taken = [..._waiting, if (box != null) ...box._handOverFiles()];
    _waiting = [];
    return taken;
  }

  /// Puts [files] in the box, after any it holds.
  void put(List<ComposerDraftFile> files) {
    if (files.isEmpty) return;
    final box = _box;
    if (box == null) {
      _waiting = [..._waiting, ...files];
    } else {
      box._receiveFiles(files);
    }
  }
}

final _log = AppLogger.named('composer');

class _MessageComposerState extends State<MessageComposer>
    with _ComposerCommands, _ComposerMentioning, _ComposerAttaching {
  @override
  late TextEditingController _input;
  @override
  bool _busy = false;

  /// Why the last send failed, kept over the box until the next one: a
  /// snackbar alone is gone in seconds.
  String? _sendError;
  @override
  late final FocusNode _focusNode = FocusNode(onKeyEvent: _handleKey);
  late final AppLifecycleListener _lifecycle;

  /// Counts the [MessageComposer.draftOf]s this box has held.
  int _holding = 0;

  int get _uploading => _uploads.where((upload) => upload.running).length;

  /// A thumb's composer: 48dp controls, any file, uploads drawn in the chips.
  @override
  bool get _touch => UiDensity.of(context).isTouch;

  @override
  void initState() {
    super.initState();
    // No listener on [_input] or [_focusNode] here: [_SendButton] and the
    // card's border listen for themselves, so neither rebuilds the text field.
    _input = widget.controller ?? MentionTextController();
    // Rebuilds only when the palette's matches change, not per keystroke.
    _input
      ..addListener(_matchCommands)
      ..addListener(_matchMentions);
    _lifecycle = AppLifecycleListener(onStateChange: _onLifecycle);
    _drops = widget.droppedFiles?.listen(_attachDropped);
    widget.serverFilesWaiting?.addListener(_scheduleDrain);
    widget.focusRequests?.addListener(_takeFocus);
    _bindFiles(widget.files);
    // Files queued before this box existed — while the transcript loaded.
    _scheduleDrain();
    // After the frame: the board asks for the keys as a peek opens.
    if (widget.takesKeysOnOpen case final wanted?) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && wanted() && !_touch) _takeFocus();
      });
    }
  }

  void _takeFocus() {
    if (!mounted) return;
    _focusNode.requestFocus();
    _input.selection = TextSelection.collapsed(offset: _input.text.length);
  }

  StreamSubscription<List<String>>? _drops;

  /// Whether a server file taken now would be attached rather than refused.
  bool get _acceptsServerFiles => widget.attaches && widget.enabled && !_busy;

  /// [_drainServerFiles] after the current task, coalesced. From `initState`
  /// and `didUpdateWidget`, which run inside a build: taking writes the
  /// queue's provider, which a build may not, and a microtask never runs
  /// inside one.
  bool _drainScheduled = false;
  void _scheduleDrain() {
    if (_drainScheduled) return;
    _drainScheduled = true;
    scheduleMicrotask(() {
      _drainScheduled = false;
      _drainServerFiles();
    });
  }

  /// Takes and attaches whatever server files wait, when — and only when —
  /// they would be attached; otherwise leaves them waiting for the next
  /// chance ([MessageComposer.takeServerFiles]).
  void _drainServerFiles() {
    if (!mounted || !_acceptsServerFiles) return;
    final paths = widget.takeServerFiles?.call();
    if (paths == null || paths.isEmpty) return;
    _attachServerFiles(paths);
  }

  void _onLifecycle(AppLifecycleState state) {
    if (state != AppLifecycleState.hidden &&
        state != AppLifecycleState.paused) {
      return;
    }
    for (final upload in _uploads) {
      if (upload.running) upload.backgrounded = true;
    }
  }

  @override
  void didUpdateWidget(MessageComposer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.draftOf != widget.draftOf) {
      _holding++;
      _busy = false;
      _sendError = null;
    }
    if (oldWidget.controller != widget.controller) {
      _input
        ..removeListener(_matchCommands)
        ..removeListener(_matchMentions);
      if (oldWidget.controller == null) {
        _input.dispose();
      }
      _input = widget.controller ?? MentionTextController();
      _input
        ..addListener(_matchCommands)
        ..addListener(_matchMentions);
    }
    if (oldWidget.droppedFiles != widget.droppedFiles) {
      unawaited(_drops?.cancel());
      _drops = widget.droppedFiles?.listen(_attachDropped);
    }
    if (oldWidget.serverFilesWaiting != widget.serverFilesWaiting) {
      oldWidget.serverFilesWaiting?.removeListener(_scheduleDrain);
      widget.serverFilesWaiting?.addListener(_scheduleDrain);
    }
    if (oldWidget.files != widget.files) {
      _unbindFiles(oldWidget.files);
      _bindFiles(widget.files);
    }
    if (oldWidget.focusRequests != widget.focusRequests) {
      oldWidget.focusRequests?.removeListener(_takeFocus);
      widget.focusRequests?.addListener(_takeFocus);
    }
    // Able again, or asked of a new source: what waited is taken now.
    if ((!oldWidget.enabled && widget.enabled) ||
        (!oldWidget.attaches && widget.attaches) ||
        oldWidget.takeServerFiles != widget.takeServerFiles) {
      _scheduleDrain();
    }
  }

  @override
  void dispose() {
    unawaited(_drops?.cancel());
    widget.serverFilesWaiting?.removeListener(_scheduleDrain);
    widget.focusRequests?.removeListener(_takeFocus);
    // Before the uploads stop: the draft keeps them, to go at the next Send.
    _unbindFiles(widget.files);
    for (final upload in _uploads) {
      upload.cancelled = true;
    }
    _lifecycle.dispose();
    _focusNode.dispose();
    _input
      ..removeListener(_matchCommands)
      ..removeListener(_matchMentions);
    if (widget.controller == null) _input.dispose();
    super.dispose();
  }

  /// Enter sends, Shift+Enter inserts a newline, and Ctrl/Cmd+V also attaches a
  /// clipboard image when one is present (text paste still proceeds).
  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (_mentionOpen && _handleMentionKey(event) == KeyEventResult.handled) {
      return KeyEventResult.handled;
    }
    if (_paletteOpen && _handlePaletteKey(event) == KeyEventResult.handled) {
      return KeyEventResult.handled;
    }
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final keys = HardwareKeyboard.instance;
    if (event.logicalKey == LogicalKeyboardKey.keyV &&
        (keys.isControlPressed || keys.isMetaPressed)) {
      // A shut box still holds the keys (it is read-only, not disabled).
      if (widget.attaches && widget.enabled) _awaitImage(_pasteImageIfAny());
      return KeyEventResult.ignored;
    }
    final isEnter =
        event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter;
    if (isEnter && !keys.isShiftPressed) {
      _send();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Future<void> _send() async {
    // A file still on its way, or one that stopped, would go missing from
    // the message.
    if (_busy || !widget.enabled || !_readyToSend) return;
    final typed = _input.text;
    final text = typed.trim();
    bool nothing() => text.isEmpty && _attachments.isEmpty && _uploads.isEmpty;
    if (nothing() && _arriving.isEmpty) return;
    // Read now: the box may be another session's, or gone, after an await.
    final onSend = widget.onSend;
    final mentions = widget.mentions;
    final holding = _holding;
    bool here() => mounted && holding == _holding;
    if (_arriving.isNotEmpty) {
      setState(() => _busy = true);
      final landed = await Future.wait([..._arriving]);
      if (!mounted || !here()) return;
      setState(() => _busy = false);
      if (landed.contains(false) || !_readyToSend || nothing()) {
        _scheduleDrain();
        return;
      }
    }
    if (_uploads.isNotEmpty) {
      setState(() => _busy = true);
      final landed = await _uploadQueued();
      if (!mounted || !here()) return;
      setState(() => _busy = false);
      if (!landed) {
        // Not busy any more: a server file offered meanwhile is taken now.
        _scheduleDrain();
        return;
      }
    }

    // An image pasted from here on is the next message's.
    final attached = [..._attachments];
    final buffer = StringBuffer(text);
    void list(String heading, Iterable<_Attachment> attached) {
      if (attached.isEmpty) return;
      if (buffer.isNotEmpty) buffer.write('\n\n');
      buffer.write(heading);
      for (final a in attached) {
        buffer.write('\n');
        buffer.write(a.path);
      }
    }

    list('Attached image(s):', attached.where((a) => a.image));
    list('Attached file(s):', attached.where((a) => !a.image));

    final messenger = ScaffoldMessenger.of(context);
    final touch = _touch;
    // The box keeps the keys while it sends (see the field's `readOnly`). If
    // something still dropped them to a scope meanwhile — not a click
    // elsewhere, which moved them on purpose — they come back after.
    final hadKeys = touch || _focusNode.hasFocus;
    setState(() {
      _busy = true;
      _sendError = null;
    });
    final over = widget.onSending?.call(typed, {
      for (final a in attached) a.path,
    });
    var sent = false;
    try {
      final message = buffer.toString();
      await onSend(await mentions?.expand(message) ?? message);
      sent = true;
      if (here()) {
        // Only what went: text a note or a draft added meanwhile stays.
        final left = textLeftAfterSend(_input.text, typed);
        _input.value = TextEditingValue(
          text: left,
          selection: TextSelection.collapsed(offset: left.length),
        );
        setState(() => _attachments.removeWhere(attached.contains));
      }
    } on Object catch (e, stack) {
      // Keep the text/attachments so the user can retry.
      final words = e is StateError ? e.message : '$e';
      _log.warning('Send failed: $words', e, stack);
      if (here()) setState(() => _sendError = words);
      messenger.showSnackBar(SnackBar(content: Text(words)));
    } finally {
      over?.call(sent: sent);
      if (here()) {
        setState(() => _busy = false);
        if (hadKeys) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            final now = FocusManager.instance.primaryFocus;
            final dropped = now == null || now is FocusScopeNode;
            // Quietly: by now the person may have switched to another app,
            // and taking the keys would bring this window over it.
            if (mounted && !_focusNode.hasFocus && dropped) {
              KeyboardFocusKeeper.requestFocusQuietly(_focusNode);
            }
          });
        }
        // A server file offered while the message was sending waited in its
        // queue; it lands in the now-empty box for the next message.
        _scheduleDrain();
      }
    }
  }

  /// Adds a marked picture's [notes] after the box's words, the caret after
  /// them. Notes already made on the picture [was] now speak of [name].
  @override
  void _addPinNotes(String notes, {required String was, required String name}) {
    final kept = _input.text
        .replaceAll(pinHeading(was), pinHeading(name))
        .trimRight();
    final text = [
      kept,
      pinNotes(name, notes),
    ].where((part) => part.isNotEmpty).join('\n\n');
    _input.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _focusNode.requestFocus();
  }

  /// Puts a snippet's text where the caret is, replacing any selection, and
  /// leaves it unsent: a snippet is a start on a message, not a message.
  void _insertSnippet(String text) {
    final value = _input.value;
    final selection = value.selection;
    final start = selection.isValid ? selection.start : value.text.length;
    final end = selection.isValid ? selection.end : value.text.length;
    _input.value = TextEditingValue(
      text: value.text.replaceRange(start, end, text),
      selection: TextSelection.collapsed(offset: start + text.length),
    );
    _focusNode.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final canType = widget.enabled && !_busy;
    final textScaler = MediaQuery.textScalerOf(context);
    final snippets = widget.snippets;
    final hintStyle = theme.textTheme.bodyMedium?.copyWith(
      color: scheme.onSurfaceVariant,
    );
    final touch = _touch;

    return LayoutBuilder(
      builder: (context, box) {
        // As many lines as the pane leaves room for. The scroll view is the
        // last resort for a pane shorter than the chrome itself.
        final maxLines = composerLinesThatFit(
          box.maxHeight - _chromeHeight(box.maxWidth, textScaler, touch),
          style: theme.textTheme.bodyMedium,
          textScaler: textScaler,
        );
        final textField = TextField(
          controller: _input,
          focusNode: _focusNode,
          // **Never disabled: shut is read-only.** A disabled field gives the
          // keys up, and the next letters typed went to whatever was above it
          // — on the Agent dashboard, its single-letter keys: S stopped a
          // turn, A and D answered an approval (owner, 2026-12-12). While a
          // message sends the box stays open: what is typed meanwhile is the
          // next message, kept by `textLeftAfterSend`.
          readOnly: !widget.enabled,
          style: widget.enabled
              ? theme.textTheme.bodyMedium
              : theme.textTheme.bodyMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
          // **Three lines at rest, not one.** The glyphs got 19 of the
          // composer's 113 logical pixels. Fewer only when the pane has
          // no room for three. A phone starts at one: its keyboard
          // already takes half the screen from the conversation.
          minLines: touch ? 1 : math.min(3, maxLines),
          maxLines: maxLines,
          textInputAction: TextInputAction.newline,
          // Android keyboards insert images through the field, not a
          // clipboard the app can read.
          contentInsertionConfiguration: touch && widget.attaches
              ? ContentInsertionConfiguration(
                  allowedMimeTypes: _insertableImages.keys.toList(),
                  onContentInserted: _onKeyboardContent,
                )
              : null,
          decoration: InputDecoration(
            isDense: true,
            // `filled` is on in the app's theme, and with no border it
            // painted a rectangle inside this card.
            filled: false,
            // Every state, not only the resting one: the theme's own
            // focused border drew a second ring inside the card's
            // (owner, 2026-10-01). The card's ring is the focus signal.
            border: InputBorder.none,
            enabledBorder: InputBorder.none,
            focusedBorder: InputBorder.none,
            disabledBorder: InputBorder.none,
            // The wrapper above already spends `Insets.sm` vertically;
            // a second helping here paid twice.
            contentPadding: EdgeInsets.zero,
            // Board N2: the prompt, then the keys in a dimmer voice.
            // Two texts in a wrap rather than one span, so a narrow pane
            // puts the keys on the next line instead of clipping them.
            hint: Wrap(
              children: [
                Text(widget.hintText, style: hintStyle),
                // A soft keyboard's Enter is a new line: Send sends.
                if (!touch)
                  Text(
                    ' (Enter sends · Shift Enter new line)',
                    style: hintStyle?.copyWith(
                      color: scheme.onSurfaceVariant.withValues(
                        alpha: _dimAlpha,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
        // Shut, it keeps the keys but not the taps: a tap on a held box is
        // the way to what holds it (the footer's "Answer the prompt above
        // first"), as it was while the field was disabled.
        final field = IgnorePointer(
          ignoring: !widget.enabled,
          child: textField,
        );
        final body = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (widget.reply case final reply?)
              Padding(
                padding: EdgeInsets.fromLTRB(
                  Insets.md,
                  Insets.sm,
                  touch ? Insets.xs : Insets.sm,
                  0,
                ),
                child: ReplyQuote(
                  reply: reply,
                  onDismiss: widget.onCancelReply ?? () {},
                ),
              ),
            if (touch && (_attachments.isNotEmpty || _uploads.isNotEmpty))
              _TouchAttachmentList(
                attachments: _attachments,
                uploads: _uploads,
                onRemove: canType ? _removeAttachment : null,
                canAnnotate: _canAnnotate,
                onAnnotate: canType ? _annotate : null,
                onAnnotateUpload: canType ? _annotateUpload : null,
                onCancel: _cancelUpload,
                // Queued again, not uploaded: Send uploads it.
                onRetry: (upload) => setState(
                  () => upload
                    ..failure = null
                    ..queued = true,
                ),
              )
            else if (_attachments.isNotEmpty || _uploading > 0)
              _AttachmentStrip(
                attachments: _attachments,
                uploading: _uploading,
                asImages: widget.imagesGoAsImages?.call() ?? false,
                onRemove: _removeAttachment,
                canAnnotate: _canAnnotate,
                onAnnotate: canType ? _annotate : null,
              ),
            if (_sendError case final error?)
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  Insets.md,
                  Insets.sm,
                  Insets.md,
                  0,
                ),
                child: Semantics(
                  liveRegion: true,
                  child: Text(
                    error,
                    key: const ValueKey('composer-send-error'),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.error,
                    ),
                  ),
                ),
              ),
            if (_mentionOpen && canType)
              _MentionPalette(
                options: _mentionMatches,
                highlighted: _mentionHighlight,
                touch: touch,
                onPicked: _pickMention,
              ),
            if (_paletteOpen && canType)
              _CommandPalette(
                commands: _commandMatches,
                highlighted: _commandHighlight,
                touch: touch,
                onPicked: _pickCommand,
              ),
            if (touch)
              _touchRow(field, canType: canType, width: box.maxWidth)
            else ...[
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: Insets.md,
                  vertical: Insets.sm,
                ),
                child: field,
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  Insets.sm,
                  0,
                  Insets.sm,
                  Insets.sm,
                ),
                child: _ComposerToolbar(
                  chips: widget.chips,
                  touch: touch,
                  attaches: widget.attaches,
                  onAttach: canType ? _attachAnyFile : null,
                  snippets: snippets == null
                      ? null
                      : _SnippetsButton(
                          snippets: snippets,
                          touch: touch,
                          onPicked: canType ? _insertSnippet : null,
                        ),
                  aside: _asideButton(touch: touch),
                  send: _sendOrStop(canType: canType, touch: touch),
                ),
              ),
            ],
          ],
        );
        return SingleChildScrollView(
          primary: false,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: Chrome.chatWidth),
            child: Padding(
              // No side padding: the chat's gutter already places it, so its
              // edges line up with the messages above (board N2).
              padding: const EdgeInsets.only(bottom: Insets.md),
              // Only the ring listens to focus: a click into the box must not
              // rebuild the field it landed in.
              child: ListenableBuilder(
                listenable: _focusNode,
                builder: (context, child) => AnimatedContainer(
                  duration: Motion.of(context).fast,
                  decoration: BoxDecoration(
                    color: SurfaceTones.of(context).raised,
                    borderRadius: BorderRadius.circular(_radius),
                    // Board N2's 1px ring; the accent is the whole focus
                    // signal. The 1.0→1.5 width it also grew relaid the
                    // composer out on every focus.
                    border: Border.all(
                      color: _focusNode.hasFocus
                          ? scheme.primary
                          : scheme.outlineVariant,
                    ),
                  ),
                  child: child,
                ),
                child: body,
              ),
            ),
          ),
        );
      },
    );
  }

  /// **The phone's composer is one row**: attach and snippets, the field,
  /// send — the shape every messaging app has. Stacked, the 48dp buttons
  /// under a one-line field left a band of nothing twice its height (owner,
  /// 2026-10-01). The buttons stay at the bottom as the text grows, where the
  /// thumb already is; any chips go on a line of their own under it.
  /// Send, or Stop while the agent works: Stop alone with nothing typed, the
  /// two side by side once something is. Stop ignores [canType]: a held box
  /// must not hold the way to stop the turn.
  Widget _sendOrStop({required bool canType, required bool touch}) {
    final send = _SendButton(
      input: _input,
      attachments: _attachments,
      busy: _busy,
      touch: touch,
      queued: _uploads.isNotEmpty,
      onSend: canType && _readyToSend ? _send : null,
    );
    final onStop = widget.onStop;
    if (!widget.working || onStop == null) return send;
    return ListenableBuilder(
      listenable: _input,
      builder: (context, _) {
        final stop = _StopButton(touch: touch, onStop: onStop);
        final typed =
            _input.text.trim().isNotEmpty ||
            _attachments.isNotEmpty ||
            _uploads.isNotEmpty;
        if (!typed && !widget.uncertain) return stop;
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            stop,
            const SizedBox(width: Insets.xs),
            send,
          ],
        );
      },
    );
  }

  /// Not held back with the box: a side question waits for nothing here.
  Widget? _asideButton({required bool touch}) => widget.onAskAside == null
      ? null
      : _ToolbarIconButton(
          key: const ValueKey('composer-aside'),
          tooltip: 'Ask on the side',
          icon: AppIcons.chatsCircle,
          touch: touch,
          onPressed: widget.onAskAside,
        );

  /// The row's tools. On a phone's width, more than one fold into one "+"
  /// that lists them: three 48dp buttons took a third of the row (owner,
  /// 2026-10-09). Each keeps a thumb's tap target.
  List<Widget> _touchTools({required bool canType, required double width}) {
    final snippets = widget.snippets;
    // Only while the box takes input: a held box's hint needs the row's
    // width more than a button that could do nothing.
    final mentions = widget.mentions != null && canType;
    final count =
        (widget.attaches ? 1 : 0) +
        (snippets != null ? 1 : 0) +
        (mentions ? 1 : 0) +
        (widget.onAskAside != null ? 1 : 0);
    if (count > 1 && width < UiDensity.compactWidth) {
      return [
        _ToolbarIconButton(
          key: const ValueKey('composer-tools'),
          tooltip: 'Attach, insert a snippet or mention',
          icon: AppIcons.plus,
          touch: true,
          onPressed: canType ? () => unawaited(_openTools()) : null,
        ),
      ];
    }
    return [
      if (widget.attaches)
        _ToolbarIconButton(
          tooltip: 'Attach a file',
          icon: AppIcons.plus,
          touch: true,
          onPressed: canType ? _attachAnyFile : null,
        ),
      if (snippets != null)
        _SnippetsButton(
          snippets: snippets,
          touch: true,
          onPicked: canType ? _insertSnippet : null,
        ),
      if (mentions)
        _ToolbarIconButton(
          key: const ValueKey('composer-mention-button'),
          tooltip: 'Mention a file, diff, terminal or session',
          icon: AppIcons.at,
          touch: true,
          onPressed: () => unawaited(_openMentionSheet()),
        ),
      ?_asideButton(touch: true),
    ];
  }

  /// The folded tools as a sheet; the pick runs once it has closed.
  Future<void> _openTools() async {
    final snippets = widget.snippets;
    final picked = await showAdaptiveModal<_Tool>(
      context: context,
      title: 'Add to the message',
      builder: (context) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.attaches)
            ListTile(
              key: const ValueKey('composer-tool-attach'),
              minTileHeight: Touch.target,
              leading: const Icon(AppIcons.paperclip, size: Touch.icon),
              title: const Text('Attach a file'),
              onTap: () => Navigator.of(context).pop(_Tool.attach),
            ),
          if (snippets != null)
            ListTile(
              key: const ValueKey('composer-tool-snippet'),
              minTileHeight: Touch.target,
              leading: const Icon(AppIcons.code, size: Touch.icon),
              title: const Text('Insert a snippet'),
              onTap: () => Navigator.of(context).pop(_Tool.snippet),
            ),
          if (widget.mentions != null)
            ListTile(
              key: const ValueKey('composer-tool-mention'),
              minTileHeight: Touch.target,
              leading: const Icon(AppIcons.at, size: Touch.icon),
              title: const Text('Mention a file, diff, terminal or session'),
              onTap: () => Navigator.of(context).pop(_Tool.mention),
            ),
          if (widget.onAskAside != null)
            ListTile(
              key: const ValueKey('composer-tool-aside'),
              minTileHeight: Touch.target,
              leading: const Icon(AppIcons.chatsCircle, size: Touch.icon),
              title: const Text('Ask on the side'),
              onTap: () => Navigator.of(context).pop(_Tool.aside),
            ),
        ],
      ),
    );
    if (!mounted || picked == null) return;
    switch (picked) {
      case _Tool.attach:
        await _attachAnyFile();
      case _Tool.snippet:
        if (snippets == null) return;
        final text = await _SnippetsButton.pick(context, snippets);
        if (text != null && mounted) _insertSnippet(text);
      case _Tool.mention:
        await _openMentionSheet();
      case _Tool.aside:
        widget.onAskAside?.call();
    }
  }

  Widget _touchRow(
    Widget field, {
    required bool canType,
    required double width,
  }) {
    final tools = _touchTools(canType: canType, width: width);
    return Padding(
      padding: const EdgeInsets.all(Insets.xs),
      // **One row on a phone**: the tools, the field, any chips (the agent
      // switch) and Send. The chips used to take a line of their own.
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          ...tools,
          Expanded(
            // A thumb's height even for one line, the text centred in it,
            // so the row's controls line up with the words.
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: Touch.target),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    tools.isNotEmpty ? Insets.xs : Insets.md,
                    Insets.sm,
                    Insets.xs,
                    Insets.sm,
                  ),
                  child: field,
                ),
              ),
            ),
          ),
          for (final chip in widget.chips)
            ConstrainedBox(
              constraints: const BoxConstraints(minHeight: Touch.target),
              child: Center(widthFactor: 1, child: chip),
            ),
          _sendOrStop(canType: canType, touch: true),
        ],
      ),
    );
  }

  /// Board N2's card corner: 12px, between the row radius and the dialog's.
  static const _radius = Radii.md + Insets.hair * 2;

  /// The key hint's share of the muted colour: board N2's `--dim` under
  /// `--mut`, as a fraction rather than a second grey.
  static const _dimAlpha = 0.7;

  /// Everything but the text lines, near enough to size the box by: guessing
  /// low costs a few pixels of scroll, never an overflow.
  double _chromeHeight(double width, TextScaler textScaler, bool touch) {
    final palette =
        (widget.reply == null
            ? 0.0
            : Insets.sm + ReplyQuote.heightFor(touch: touch)) +
        (_paletteOpen
            ? _CommandPalette.heightFor(_commandMatches.length, touch: touch)
            : 0.0) +
        (_mentionOpen
            ? _MentionPalette.heightFor(_mentionMatches.length, touch: touch)
            : 0.0);
    // Bottom padding, the ring, the text's own padding, the toolbar.
    // The phone's one row: its padding, the ring and the row's lines of
    // text beside the buttons — which the lines are counted into, so only
    // the chips' own line is chrome.
    if (touch) {
      var height = palette + Insets.md + 2 + 2 * Insets.xs + 2 * Insets.sm;
      final rows = _attachments.length + _uploads.length;
      if (rows > 0) height += Insets.sm + rows * _TouchAttachmentRow.height;
      return height;
    }
    var height =
        palette +
        Insets.md +
        2 +
        2 * Insets.sm +
        _SendButton.diameterFor(touch: touch) +
        Insets.sm;
    final toolbarWidth = width - 2 * Insets.sm - 2;
    if (widget.chips.isNotEmpty &&
        toolbarWidth <= _ComposerToolbar.rowMinWidth) {
      height += Insets.xs + Chrome.control;
    }
    if (touch) {
      final rows = _attachments.length + _uploads.length;
      if (rows > 0) height += Insets.sm + rows * _TouchAttachmentRow.height;
    } else if (_attachments.isNotEmpty || _uploading > 0) {
      height += Insets.sm + _AttachmentChip.height;
    }
    return height;
  }
}

/// A tool the phone's folded "+" lists.
enum _Tool { attach, snippet, mention, aside }
