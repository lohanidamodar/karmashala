// The footer: the strips, the composer, sending and Stop.

part of '../session_transcript_view.dart';

/// The composer's hint for a session whose idle agent the server put to
/// sleep (`Session.asleepAt`).
const String kAsleepComposerHint = 'Asleep to free memory. Send to wake it…';

mixin _TranscriptFooter on ConsumerState<SessionTranscriptView> {
  TextEditingController get _composer;
  ValueNotifier<MessageReply?> get _reply;
  ValueNotifier<Set<String>> get _sentInTranscript;
  ComposerFilesController get _composerFiles;
  StreamController<List<String>> get _dropped;
  ValueNotifier<int> get _filesQueued;
  ValueNotifier<int> get _composerFocus;
  bool _takesKeysOnOpen();
  void _say(String message);
  bool _asksAside(WidgetRef ref);
  void _askBoxAside();
  void _showAsk();
  void _followLatest();
  void _backToComposer(String text);
  List<String> _takeQueuedFiles();

  /// The server the agent runs on, for the composer's attachments: browsed in
  /// the environment the session's agent runs in, a WSL or SSH one included.
  PickServer _pickServer() {
    final session = ref.read(sessionsDataProvider).getById(widget.sessionId);
    final environmentId = session == null
        ? null
        : ref
              .read(agentInstallationsDataProvider)
              .getById(session.agentInstallationId)
              ?.environmentId;
    return ref.read(
      pickServerProvider(environmentId ?? localHostEnvironmentId),
    );
  }

  /// The most of the footer the composer may take; the strips get the rest.
  static const _composerShare = 0.7;

  /// The same while the chat's dock is over it: what it waits on gets the
  /// room, and a long draft scrolls in the box.
  static const _composerShareAsked = 0.35;

  /// The key of the message last sent and not yet taken, kept so a retry of
  /// the same words is the same request to the server; a new message mints
  /// its own.
  String? _sendKey;
  String? _keyedText;

  Widget? _footer;
  bool? _footerActive;

  /// The strips and the composer, built once per [active]: the same instance
  /// every poll, so a new transcript never rebuilds the box being typed in.
  Widget _footerFor(bool active) {
    if (_footer != null && _footerActive == active) return _footer!;
    _footerActive = active;
    return _footer = _footerBody(active);
  }

  /// Whether Esc stops something now: the turn runs, by the server's status
  /// — with or without a call in flight — or a Stop already pressed waits on
  /// the second that ends the session.
  bool get _stoppable {
    final id = widget.sessionId;
    return ref.read(sessionTurnWorkingProvider(id)) ||
        (ref.read(turnStopsProvider)[id]?.stillWorking ?? false);
  }

  /// **The chat's Stop** — the composer's, the working line's, and Esc. Once
  /// the turn has outlived [kStopEscalationAfter] after a press, the next
  /// ends the session instead, asked first.
  void _stop() {
    final id = widget.sessionId;
    if (ref.read(turnStopsProvider)[id]?.stillWorking ?? false) {
      unawaited(_endSession());
      return;
    }
    ref.read(turnStopsProvider.notifier).pressed(id);
    _interruptTurn();
  }

  Future<void> _endSession() => endSessionFromRow(
    context,
    ref,
    widget.sessionId,
    title:
        ref.read(sessionsDataProvider).getById(widget.sessionId)?.title ??
        'this session',
  );

  /// Sends [text] to [view]'s session, whatever this view shows by then, or
  /// if it has closed: hence [container], which outlives it. The box's [reply]
  /// goes with it, and stays if it was not sent.
  Future<void> _send(
    ProviderContainer container,
    SessionTranscriptView view,
    String text, {
    MessageReply? reply,
  }) async {
    final sessionId = view.sessionId;
    bool here() => mounted && widget.sessionId == sessionId;
    // `/operator` first: typing it is the person letting this session operate
    // Karmashala. It is taken off the message; alone, it is the whole act.
    final afterOperator = view.bot ? null : textAfterOperatorCommand(text);
    if (afterOperator != null) {
      if (!mounted) throw StateError('The chat closed before it was sent.');
      await setOperatorGrant(
        context,
        ref,
        sessionId,
        granted: true,
        confirm: false,
      );
      if (afterOperator.isEmpty) {
        if (here()) _say('This session may now operate Karmashala.');
        return;
      }
      text = '$kOperatorGrantedNote\n\n$afterOperator';
    }
    // An @ask: the person picked is their word that this agent may message
    // that session: granted at the server first, and the agent told how.
    // Read off their own words, before a quoted reply joins them.
    final asked = view.bot
        ? const <String>[]
        : container.read(sessionMentionsProvider(sessionId)).asked(text);
    if (reply != null) text = reply.render(text);
    text = await container
        .read(mentionGrantActionsProvider)
        .prepare(sessionId, text, asked: asked);
    var key = newSessionInputId();
    if (here()) {
      // Sending takes a reader who had scrolled back to the newest message.
      _followLatest();
      if (text == _keyedText) key = _sendKey ?? key;
      _keyedText = text;
      _sendKey = key;
    }
    final actions = container.read(sessionActionsProvider);
    await (view.resumesInBackground
        ? actions.continueInBackground(sessionId, text, requestId: key)
        : actions.continueSession(sessionId, text, requestId: key));
    if (!here()) return;
    _keyedText = null;
    _sendKey = null;
    if (reply != null && identical(_reply.value, reply)) {
      _reply.value = null;
    }
  }

  /// Stops the running turn the way its CLI's own terminal would: an Esc,
  /// pressed by the server when it offers it, else typed into the agent's
  /// pane. Said, not silent, when nothing runs the session.
  void _interruptTurn() {
    offerToStopChildren(context, ref, widget.sessionId);
    unawaited(
      ref.read(sessionTurnInterruptProvider)(widget.sessionId).then((why) {
        if (why != null) _say(why);
      }),
    );
  }

  /// An attached picture the server holds, by the path the agent is given.
  Future<Uint8List> _readAttachedImage(String path) async {
    final environmentId = ref
        .read(sessionMediaSourceProvider(widget.sessionId))
        ?.environmentId;
    if (environmentId == null) throw StateError(kUnplacedImageNote);
    final read = await readImageThroughServer(
      ref.read(filePreviewLoaderProvider),
      EnvironmentPath(environmentId: environmentId, path: path),
    );
    return read.bytes ?? (throw StateError(read.note ?? kUnreadImageNote));
  }

  /// The snippet library, as the composer's menu lists it.
  List<ComposerSnippet> _snippets() => [
    for (final snippet in ref.read(commandSnippetsProvider))
      ComposerSnippet(label: snippet.label, text: snippet.command),
  ];

  /// The agent's slash commands, as the composer's palette lists them. Only
  /// an ACP agent announces any.
  List<ComposerCommand> _commands() => [
    for (final command in ref.read(sessionCommandsProvider(widget.sessionId)))
      ComposerCommand(
        name: command.name,
        description: command.description,
        hint: command.hint,
      ),
  ];

  /// The strips over the composer. The delivery strip sits on the composer's
  /// channel: its prompt actions send through `continueSession`.
  Widget _footerBody(bool active) {
    // A phone's grants are watched here: the footer is built once.
    Widget composer({required bool prompted}) => Consumer(
      builder: (context, ref, _) {
        final caps = ref.watch(capabilitiesProvider);
        // This row alone: put to sleep, or woken, the hint says so.
        ref.watchSession(widget.sessionId);
        final asleep =
            ref
                .read(sessionsDataProvider)
                .getById(widget.sessionId)
                ?.isAsleep ??
            false;
        // A session that is not running is resumed to take the message.
        final refusal = !caps.maySend
            ? kPromptNotGranted
            : !active && !caps.mayStart
            ? kStartNotGranted
            : null;
        // Both are this session's own, for a message still on its way when
        // the view moves to another session or closes.
        final view = widget;
        final container = ProviderScope.containerOf(context, listen: false);
        Widget box(MessageReply? reply) => MessageComposer(
          draftOf: view.sessionId,
          onSentAfterLeaving: (typed, paths) => container
              .read(parkedDraftsProvider)
              .sent(view.sessionId, typed, paths: paths, reply: reply),
          controller: _composer,
          reply: reply,
          onCancelReply: () => _reply.value = null,
          onAskAside: _asksAside(ref) ? _askBoxAside : null,
          readImage: _readAttachedImage,
          files: _composerFiles,
          // Watched here, not by the view: a turn starting or ending
          // rebuilds the box's buttons and nothing else.
          working: ref.watch(sessionTurnWorkingProvider(widget.sessionId)),
          uncertain: ref.watch(sessionTurnUncertainProvider(widget.sessionId)),
          onStop: _stop,
          // Mode and stats are on the pane's status bar (owner, 2026-09-28);
          // switching agent is the composer's (2026-10-03), and so are the
          // model and the thinking level, beside Send (2026-11-22).
          chips: [
            if (caps.switchAgent && !widget.bot)
              SwitchAgentControl(sessionId: widget.sessionId),
            // Not while the agent asks: the box is shut then, and the
            // question needs the room on a phone.
            // Not on a phone: there they squeezed the words to a sliver
            // (owner, 2026-11-22), and the session bar under the box
            // already has the model, its Session sheet the thinking level.
            if (!prompted && !UiDensity.of(context).isTouch)
              SessionModelChip(
                key: const ValueKey('composer-model'),
                sessionId: widget.sessionId,
                chatSettings: true,
              ),
          ],
          // Read when the menu opens, never watched: the footer is
          // built once, and the library changing must not rebuild it.
          snippets: _snippets,
          commands: _commands,
          mentions: ref.read(sessionMentionsProvider(widget.sessionId)),
          // Read when the chips draw, like the commands: never watched.
          imagesGoAsImages: () =>
              ref.read(sessionTakesImagesProvider(widget.sessionId)),
          // Read per paste or attach, like the snippets: never watched.
          server: _pickServer,
          droppedFiles: _dropped.stream,
          takeServerFiles: _takeQueuedFiles,
          serverFilesWaiting: _filesQueued,
          focusRequests: _composerFocus,
          takesKeysOnOpen: _takesKeysOnOpen,
          attaches: caps.mayAttach,
          camera: () => devicePhotosFor(context, ref),
          enabled: !prompted && refusal == null,
          hintText:
              refusal ??
              (prompted
                  ? 'Answer the prompt above first'
                  : active
                  // No emoji: the old hint named a 🖼 that is nowhere
                  // in the composer; the attach tooltip does.
                  ? 'Message the agent…'
                  : asleep
                  ? kAsleepComposerHint
                  : 'Type to continue this session…'),
          onSend: (text) => _send(container, view, text, reply: reply),
        );
        return ValueListenableBuilder(
          valueListenable: _reply,
          builder: (_, reply, _) => box(reply),
        );
      },
    );
    return LayoutBuilder(
      // Watched here, where the column is built: the line takes a share of
      // the room only while it shows, so it cannot thin the strips' at rest.
      builder: (context, box) => Consumer(
        builder: (context, ref, _) => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Not started yet: it waits for a concurrency slot.
            SlotWaitNotice(sessionId: widget.sessionId),
            // What was sent while the turn ran, waiting at the server below
            // the transcript it will join: bounded, it scrolls within what the
            // composer leaves, and may not push the box away.
            Flexible(
              child: Consumer(
                builder: (context, ref, _) => ValueListenableBuilder(
                  valueListenable: _sentInTranscript,
                  builder: (context, shown, _) => QueuedMessagesStrip(
                    sessionId: widget.sessionId,
                    onBackToComposer: _backToComposer,
                    // One line while the agent asks: its card needs the room.
                    folded: ref.watch(_promptOpenProvider(widget.sessionId)),
                    inTranscript: shown,
                  ),
                ),
              ),
            ),
            // Directly above the box and outside the scroll, so a long queue
            // never hides the running turn or its Stop.
            PinnedPlanStrip(sessionId: widget.sessionId),
            // Flexible like the queue: with the keyboard up it gives way, and
            // the box stays in sight.
            Flexible(child: BackgroundRunsStrip(sessionId: widget.sessionId)),
            // What it waits on, just over where a reply is typed (owner,
            // 2026-11-03); the bot answers its own approvals in its strip.
            widget.footerLead ??
                (widget.bot
                    ? const SizedBox.shrink()
                    : ChatAskLead(sessionId: widget.sessionId)),
            // Gives way like the strips: at a large text size it scrolls
            // rather than push the box away.
            if (ref.watch(stopEscalatedProvider(widget.sessionId)))
              Flexible(
                child: SingleChildScrollView(
                  primary: false,
                  child: StopEscalationLine(
                    onEndSession: () => unawaited(_endSession()),
                  ),
                ),
              ),
            ConstrainedBox(
              // A long draft may not crowd an approval out of sight.
              constraints: BoxConstraints(
                maxHeight:
                    box.maxHeight *
                    (widget.footerLead == null &&
                            !widget.bot &&
                            chatAskShown(context, ref, widget.sessionId)
                        ? _composerShareAsked
                        : _composerShare),
              ),
              child: !widget.holdForPrompt
                  ? composer(prompted: false)
                  : Consumer(
                      builder: (context, ref, _) {
                        // Watched here: the footer is built once.
                        final prompted = ref.watch(
                          _promptOpenProvider(widget.sessionId),
                        );
                        final box = composer(prompted: prompted);
                        if (!prompted) return box;
                        // The held box is the way to what holds it.
                        return Semantics(
                          button: true,
                          label: 'Show the prompt to answer',
                          child: GestureDetector(
                            key: const ValueKey('answer-prompt-above'),
                            behavior: HitTestBehavior.opaque,
                            onTap: _showAsk,
                            child: box,
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Esc in the chat's footer: stop the running turn.
class _StopTurnIntent extends Intent {
  const _StopTurnIntent();
}

/// Enabled only while the turn runs, so an idle Esc is not consumed — and
/// never reaches the agent, where a stray one clears or rewinds its input.
class _StopTurnAction extends Action<_StopTurnIntent> {
  _StopTurnAction(this._view);

  final _SessionTranscriptViewState _view;

  @override
  bool isEnabled(_StopTurnIntent intent) =>
      _view.mounted && _view._stoppable && _view._wordsWhenOpened == null;

  @override
  Object? invoke(_StopTurnIntent intent) {
    _view._stop();
    return null;
  }
}
