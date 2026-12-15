import '../../sessions/launch/capacity/slot_waits.dart';
import 'dart:async';
import 'dart:convert';

import 'package:karmashala_agent_status/karmashala_agent_status.dart';
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_session/events.dart';
import 'package:karmashala_session/session.dart';
import 'package:karmashala_session_engine/karmashala_session_engine.dart'
    show hostSessionIdOf;
import 'package:karmashala_session_engine/store.dart'
    show SessionDao, SessionMessage, SessionMessageDao, SessionMessageRole;

import '../../domain/session_registry.dart';
import '../../sessions/session_subagents.dart' show boundedText;
import '../../status/child_turn_wait.dart';
import '../../status/daemon_prompt_answers.dart';
import '../../status/hosted_session_wait.dart';
import '../../sessions/session_queue.dart';
import 'launch_tool_set.dart' show revealFor;
import 'server_tool_context.dart';
import 'server_tool_set.dart';
import 'session_settings_tools.dart';
import 'session_tool_schemas.dart';
import 'package:agent_cli/stream.dart';

/// **Operating a session that already exists**, by the server — `session_send`,
/// `session_answer`, `session_wait`, `session_transcript`, `session_rename`,
/// `session_end`, `session_settings`, `session_configure` — for every session
/// (slice 5b: every agent runs in the server, so nothing is handed to an
/// app). Its status, its screen and its PTY
/// are the server's; a session not running here is answered from what the
/// server knows — a transcript from the record, a wait that reads `ended` —
/// and a message to one is its resume, the message its opening prompt.
class SessionToolSet extends ServerToolSet {
  SessionToolSet(
    this._context, {
    required this.prompts,
    required this.registry,
    this.resumeWith,
    this.queue,
    HostedSessionWait? waits,
    SessionMessageTypist? typist,
    this.answerOf,
    this.sentBy,
    this.endedBy,
    this.slotWaits,
    AcpAnnounced? Function(String sessionId)? acpAnnounced,
  }) : _sessions = SessionDao(_context.database),
       waits = waits ?? HostedSessionWait(status: prompts.status) {
    this.typist = typist ?? typistOver(prompts);
    settings = SessionSettingsTools(
      _context,
      rowOf: _sessions.getById,
      agentOf: prompts.status.installedAgentOf,
      acpOf: acpAnnounced ?? _announcedBy(prompts),
      runsHere: _runsHere,
    );
  }

  /// What the ACP runtime running a session here last announced.
  static AcpAnnounced? Function(String) _announcedBy(
    DaemonPromptAnswers prompts,
  ) => (sessionId) {
    final runtime = prompts.status.acpRuntimeOf(sessionId);
    return runtime == null
        ? null
        : (modes: runtime.modes, options: runtime.configOptions);
  };

  /// `session_settings` and `session_configure`.
  late final SessionSettingsTools settings;

  final ServerToolContext _context;
  final DaemonPromptAnswers prompts;
  final SessionRegistry registry;

  /// Where a `session_send` waits while the target's turn runs; null sends
  /// at once, as before the queue.
  final SessionQueue? queue;

  /// Resumes a session that is not running with [prompt] as its opening
  /// message, and shows it in the person's window; null refuses instead.
  /// Answers the start (`SessionStarted`): one adopted took no prompt.
  final Future<Object?> Function(
    String sessionId,
    String prompt,
    TabReveal reveal,
  )?
  resumeWith;
  final HostedSessionWait waits;

  /// The sessions waiting for a concurrency slot: a wait on one answers at
  /// once, saying so, rather than reading it as ended.
  final SlotWaits? slotWaits;

  /// What a session said last, which a wait that settles ready answers with;
  /// null where this server reads no transcripts.
  final AnswerOf? answerOf;

  /// Told after a `session_send` from [String] (null: no session) to
  /// [String], sent at [DateTime], went in or queued — a parent's follow-up
  /// to its delegation.
  final void Function(String? callerSessionId, String sessionId, DateTime at)?
  sentBy;

  /// Told as a `session_end` from [String] ends [String].
  final void Function(String? callerSessionId, String sessionId)? endedBy;
  late final SessionMessageTypist typist;
  final SessionDao _sessions;

  static const _names = {
    'session_send',
    'session_answer',
    'session_wait',
    'session_transcript',
    'session_rename',
    'session_end',
    'session_settings',
    'session_configure',
  };

  @override
  List<Map<String, Object?>> get schemas => sessionControlToolSchemas;

  @override
  Future<Object?>? call(
    String tool,
    Map<String, dynamic> arguments,
    String? callerSessionId,
  ) {
    if (!_names.contains(tool)) return null;
    final String sessionId;
    try {
      sessionId = targetSessionOf(arguments, callerSessionId);
    } on Object catch (error, stack) {
      return Future.error(error, stack);
    }
    // Held: one of the server's own PTYs, or its copy of an SSH box session.
    // A held session is never resumed — its agent is still live.
    final held = prompts.status.holds(sessionId);
    final runsHere = _runsHere(sessionId);
    switch (tool) {
      case 'session_answer':
        // A prompt is answered off the screen of the server that runs it.
        return runTool(() {
          final decision = arguments['decision'];
          final optionId = arguments['optionId'];
          final option = arguments['option'];
          final ticks = arguments['ticks'];
          final dismiss = arguments['dismiss'];
          if (optionId != null && (optionId is! String || optionId.isEmpty)) {
            throw ArgumentError('optionId must be an option id.');
          }
          if (ticks != null || dismiss != null) {
            if (ticks != null &&
                (ticks is! List || ticks.any((t) => t is! bool))) {
              throw ArgumentError(
                'ticks must be a list of true or false, one per box.',
              );
            }
            if (dismiss != null && dismiss != true) {
              throw ArgumentError('dismiss, when given, must be true.');
            }
            if ((ticks != null && dismiss != null) ||
                decision != null ||
                optionId != null ||
                option != null) {
              throw ArgumentError(
                'Give ticks or dismiss alone: each answers a checklist by '
                'itself.',
              );
            }
          } else if (option != null) {
            if (option is! int || option < 0) {
              throw ArgumentError(
                'option must be the index of a menu option, from 0.',
              );
            }
            if (decision != null || optionId != null) {
              throw ArgumentError(
                'Give option alone: it picks a menu row by itself.',
              );
            }
          } else if (optionId == null &&
              decision != 'approve' &&
              decision != 'deny') {
            throw ArgumentError(
              "decision must be 'approve' or 'deny', optionId one of the "
              'options the agent offered, or option a menu row.',
            );
          }
          // Its own prompt is the person's to answer, as session_rewind.
          if (sessionId == callerSessionId) {
            throw StateError(
              'A session cannot answer its own prompt: that decision is the '
              "person's. Nothing was pressed. They answer it in the pane.",
            );
          }
          if (held && !runsHere) {
            _session(sessionId);
            throw StateError(_onBoxRefusal('answer its prompt'));
          }
          if (!held) {
            _session(sessionId);
            throw StateError(
              'Nothing is running that session, so there is no prompt to '
              'answer. open_session resumes it.',
            );
          }
          if (option is int) {
            return _chooseRow(sessionId, option, callerSessionId);
          }
          if (ticks != null || dismiss != null) {
            return _answerChecklist(
              sessionId,
              ticks: (ticks as List?)?.cast<bool>(),
              callerSessionId: callerSessionId,
            );
          }
          return _answer(
            sessionId,
            decision,
            callerSessionId,
            optionId: optionId as String?,
          );
        });
      case 'session_send':
        return runTool(() async {
          final at = _context.now();
          final wait = arguments['wait'] == true;
          final answer = await _send(
            sessionId,
            argumentOf<String>(arguments, 'text') ?? '',
            callerSessionId: callerSessionId,
            wait: wait,
            timeoutSeconds: argumentOf<num>(arguments, 'timeoutSeconds'),
            held: held,
          );
          // A send that waited answered the turn itself: nothing to push.
          if (!wait) sentBy?.call(callerSessionId, sessionId, at);
          return answer;
        });
      case 'session_wait':
        return runTool(
          () => _wait(
            sessionId,
            timeoutSeconds: argumentOf<num>(arguments, 'timeoutSeconds'),
          ),
        );
      case 'session_transcript':
        return runTool(
          () => _transcript(
            sessionId,
            argumentOf<num>(arguments, 'limit')?.round() ?? 20,
            held: held,
          ),
        );
      case 'session_rename':
        return runTool(
          () =>
              _rename(sessionId, argumentOf<String>(arguments, 'title') ?? ''),
        );
      case 'session_settings':
        return runTool(() => settings.settings(sessionId));
      case 'session_configure':
        return runTool(() => settings.configure(sessionId, arguments));
      case 'session_end':
        return runTool(() async {
          if (held && !runsHere) {
            _session(sessionId);
            throw StateError(_onBoxRefusal('end it'));
          }
          // Told only once it ended: a failed end leaves the delegation open.
          final answer = await _end(
            sessionId,
            held: runsHere,
            by: callerSessionId,
          );
          endedBy?.call(callerSessionId, sessionId);
          return answer;
        });
    }
    return null;
  }

  /// Whether this server runs the session [sessionId] itself: a PTY, or an
  /// agent over ACP.
  bool _runsHere(String sessionId) => prompts.status.runsHere(sessionId);

  static String _onBoxRefusal(String act) =>
      'That session is still running on an SSH box, and this tool cannot '
      '$act there. Nothing was done. Do it from its pane.';

  Session _session(String id) {
    final session = _sessions.getById(id);
    if (session == null) throw StateError('No session with id $id.');
    return session;
  }

  Future<Object?> _answer(
    String sessionId,
    Object? decision,
    String? callerSessionId, {
    String? optionId,
  }) async {
    _session(sessionId);
    // With an option, its own kind decides; this only fills the field.
    final approve = optionId == null
        ? decision == 'approve'
        : prompts.status
                  .statusOf(sessionId)
                  ?.report
                  .toolAsk
                  ?.options
                  .where((o) => o.id == optionId)
                  .firstOrNull
                  ?.allows ??
              false;
    // On a checklist approve enables every box and deny rejects them all:
    // both say exactly what they choose.
    if (optionId == null) {
      if (prompts.answers.drawnMenu(sessionId) case final menu?
          when menu.isChecklist) {
        return _answerChecklist(
          sessionId,
          ticks: approve ? [for (final _ in menu.boxes) true] : null,
          callerSessionId: callerSessionId,
        );
      }
    }
    final SessionApprovalAnswer answer;
    try {
      answer = await prompts.answer(
        ApprovalAnswerRequest(
          sessionId: sessionId,
          approve: approve,
          optionId: optionId,
          // The caller read the screen; the menu reader and the question
          // guard still stand between it and a blind Enter, and with no
          // menu drawn and no prompt reported nothing is pressed.
          requireOpenPrompt: false,
          // Named rather than left to default to "the user": the decision
          // record this lands in is read by somebody who was not there.
          decidedBy: callerSessionId == null
              ? 'an agent through the MCP bridge'
              : 'an agent in session $callerSessionId',
          decidedBySessionId: callerSessionId,
        ),
      );
    } on SessionPromptRefusal catch (refusal) {
      final message = refusal.message;
      throw StateError(
        '${message[0].toUpperCase()}${message.substring(1)}'
        '${message.endsWith('.') ? '' : '.'} Answer it in the pane.',
      );
    }
    return <String, Object?>{
      'sessionId': sessionId,
      'answered': answer.answered,
      'effect': answer.effect,
    };
  }

  /// Submits the checklist open in [sessionId] with [ticks] ticked, box by
  /// box, or rejects it all with the agent's cancel when [ticks] is null.
  Future<Object?> _answerChecklist(
    String sessionId, {
    required List<bool>? ticks,
    required String? callerSessionId,
  }) async {
    _session(sessionId);
    final menu = prompts.answers.drawnMenu(sessionId);
    final submit = menu?.submit;
    if (menu == null || !menu.isChecklist || submit == null) {
      throw StateError(
        'No checklist Karmashala can read is open in that session, so '
        'nothing was pressed. Read it with session_transcript.',
      );
    }
    final boxes = menu.boxes;
    if (ticks != null && ticks.length != boxes.length) {
      throw ArgumentError(
        'ticks must give one true or false per box, in order: '
        '${[for (final b in boxes) '"${menu.options[b]}"'].join(', ')}.',
      );
    }
    final decidedBy = callerSessionId == null
        ? 'an agent through the MCP bridge'
        : 'an agent in session $callerSessionId';
    final SessionApprovalAnswer answer;
    try {
      answer = await prompts.answer(
        ticks == null
            ? MenuAnswerRequest.dismiss(
                sessionId: sessionId,
                menuId: menu.id,
                decidedBy: decidedBy,
                decidedBySessionId: callerSessionId,
              )
            : MenuAnswerRequest.checklist(
                sessionId: sessionId,
                menuId: menu.id,
                submit: submit,
                ticks: ticks,
                decidedBy: decidedBy,
                decidedBySessionId: callerSessionId,
              ),
      );
    } on SessionPromptRefusal catch (refusal) {
      final message = refusal.message;
      throw StateError(
        '${message[0].toUpperCase()}${message.substring(1)}'
        '${message.endsWith('.') ? '' : '.'} Answer it in the pane.',
      );
    }
    return <String, Object?>{
      'sessionId': sessionId,
      'answered': answer.answered,
      'effect': answer.effect,
    };
  }

  /// Picks row [option] of the menu open in [sessionId] — moves the highlight
  /// there and presses Enter, reading the screen after each key. Only in a
  /// session the caller started, or one of its descendants: it presses keys
  /// no agent rule names.
  Future<Object?> _chooseRow(
    String sessionId,
    int option,
    String? callerSessionId,
  ) async {
    final target = _session(sessionId);
    if (callerSessionId == null || !_descendsFrom(target, callerSessionId)) {
      throw StateError(
        '"${target.title}" ($sessionId) is not a session you started, so '
        'option cannot press keys in it. Nothing was pressed. Answer it with '
        'decision, or in its pane.',
      );
    }
    final menu = prompts.answers.drawnMenu(sessionId);
    if (menu == null) {
      throw StateError(
        'No menu Karmashala can read is open in that session, so nothing was '
        'pressed. Read it with session_transcript.',
      );
    }
    if (menu.isChecklist || option >= menu.options.length) {
      throw ArgumentError(
        menu.isChecklist
            ? 'That menu is a checklist; answer it with ticks or dismiss.'
            : 'option must be below ${menu.options.length}: '
                  '${[for (var i = 0; i < menu.options.length; i++) '$i "${menu.options[i]}"'].join(', ')}.',
      );
    }
    final SessionApprovalAnswer answer;
    try {
      answer = await prompts.answer(
        MenuAnswerRequest(
          sessionId: sessionId,
          menuId: menu.id,
          option: option,
          decidedBy: 'an agent in session $callerSessionId',
          decidedBySessionId: callerSessionId,
        ),
      );
    } on SessionPromptRefusal catch (refusal) {
      final message = refusal.message;
      throw StateError(
        '${message[0].toUpperCase()}${message.substring(1)}'
        '${message.endsWith('.') ? '' : '.'} Nothing was chosen.',
      );
    }
    return <String, Object?>{
      'sessionId': sessionId,
      'answered': answer.answered,
      'effect': answer.effect,
    };
  }

  /// Whether [row] is a child of [ancestor], or a child of one of its
  /// descendants.
  bool _descendsFrom(Session row, String ancestor) {
    final seen = <String>{row.id};
    var parent = row.parentSessionId;
    while (parent != null && seen.add(parent)) {
      if (parent == ancestor) return true;
      parent = _sessions.getById(parent)?.parentSessionId;
    }
    return false;
  }

  /// Relays [text] into [sessionId]'s composer under the sender's own name;
  /// the delivery is a keystroke, so an open prompt or question refuses it.
  /// While the target's turn runs, the message waits in [queue] instead.
  Future<Object?> _send(
    String sessionId,
    String text, {
    required String? callerSessionId,
    bool wait = false,
    num? timeoutSeconds,
    bool held = true,
  }) async {
    if (text.trim().isEmpty) {
      throw ArgumentError('text is required and cannot be blank.');
    }
    final session = _session(sessionId);
    if (wait) {
      if (waits.blockedOn(sessionId) case final block?) {
        throw StateError(
          'That session is already blocked on a person (${block.kind}), so '
          'NOTHING WAS SENT and no wait was started. A message into a session '
          'that has stopped for an approval or a question sits behind it, and '
          'this call would have blocked until its bound to learn nothing. Read '
          'what is being asked with session_transcript and answer it with '
          'session_answer, then send.'
          '${block.text == null ? '' : ' It is asking: ${block.text}'}',
        );
      }
    }
    final caller = callerSessionId;
    final relayed = caller != null && caller != sessionId;
    final now = _context.now();
    if (relayed) {
      final sent = _context.write(
        RelayCount(
          fromSessionId: caller,
          toSessionId: sessionId,
          since: now.subtract(relayBudgetWindow),
        ),
      );
      if (sent >= relayBudget) {
        throw StateError(
          'NOTHING WAS SENT: this session has already sent $sent messages to '
          'that one in the last ${relayBudgetWindow.inMinutes} minutes, which '
          'is the most one session may send another. Retrying will not help '
          'until the window moves on. Two sessions trading turns this fast is '
          'usually a loop; raise a review thread or ask the user instead.',
        );
      }
    }
    final sender = relayed ? _sessions.getById(caller) : null;
    final attribution = sender == null
        ? null
        : SessionAttribution(sessionId: sender.id, title: sender.title);
    final message = attribution == null ? text : attribution.render(text);
    void recordRelay() {
      if (!relayed) return;
      _context.write(
        RelayRecord(
          SessionRelay(
            fromSessionId: caller,
            toSessionId: sessionId,
            text: text,
            at: now,
          ),
        ),
      );
    }

    final admission =
        queue?.admit(
          sessionId,
          message,
          origin: QueuedMessageOrigin.mcp,
          originId: caller,
        ) ??
        const AdmitNow();
    if (admission is AdmitQueued) {
      recordRelay();
      return _queuedAnswer(
        session,
        admission,
        attribution: attribution,
        wait: wait,
        timeoutSeconds: timeoutSeconds,
      );
    }
    var delivered = false;
    Object went = false;
    try {
      went = await _deliverNow(
        sessionId,
        message,
        held: held,
        reveal: revealFor(
          callerSessionId: callerSessionId,
          parentSessionId: session.parentSessionId,
        ),
      );
      delivered = true;
    } finally {
      queue?.afterImmediate(
        sessionId,
        delivered: delivered,
        inLine: went is SessionWait,
      );
    }
    recordRelay();
    // Nothing runs it yet, so there is no turn to wait on.
    if (went is SessionWait) {
      return <String, Object?>{
        'sessionId': sessionId,
        'title': session.title,
        'delivered': false,
        'queued': true,
        'waitingForSlot': '${went.reason} (place ${went.place} in line)',
        'attribution': attribution?.line,
        'live': false,
        'note':
            'That session was not running, and its resume waits for a '
            'concurrency slot: this message is its opening prompt when it '
            'starts, by itself, once a slot frees. Do not send it again; '
            'follow it with session_wait.',
      };
    }
    final verified = went == true;
    final answer = <String, Object?>{
      'sessionId': sessionId,
      'title': session.title,
      'delivered': verified ? true : 'unverified',
      if (!verified)
        'note':
            'The message was typed and Return pressed, but the screen could '
            'not show the composer let it go. Read session_transcript before '
            'sending it again.',
      // The exact line the recipient sees above the message. Null is the
      // honest answer, never a claim that it went in as the user.
      'attribution': attribution?.line,
      'live': true,
      if (!held) 'resumed': true,
    };
    if (!wait) return answer;
    // `inputSent: true` is the fact a timeout has to carry: a caller that
    // retries because its bound ran out submits the same work twice.
    final outcome = await waits.wait(
      sessionId,
      bound: sessionWaitBoundFor(timeoutSeconds),
      inputSent: true,
    );
    return <String, Object?>{...answer, ...renderWaitOutcome(outcome)};
  }

  /// Types or sends [message] into [sessionId] now, resuming it when nothing
  /// runs it. True once it is seen in, false when typed but unverified, the
  /// wait when the resume only joined the slot line; throws when refused.
  Future<Object> _deliverNow(
    String sessionId,
    String message, {
    required bool held,
    required TabReveal reveal,
  }) async {
    if (!held && resumeWith == null) {
      throw StateError(
        'That session is not running, so there is nothing to type into. '
        'open_session resumes it.',
      );
    }
    final report = prompts.status.refreshTerminalStatus(sessionId)?.report;
    if (report?.hasOpenQuestion ?? false) {
      throw StateError(
        'That session is asking a multiple-choice question, so this would '
        'type into the question rather than send a message. Read it with '
        'session_transcript and answer it in the terminal or from the '
        'companion app, or wait for it to be answered and send then.',
      );
    }
    if (report?.hasOpenPrompt ?? false) throw StateError(_promptOpen);
    // Not running: the message is its resume's opening prompt, as the app's
    // composer resumed a stopped session with what was typed. An agent over
    // ACP takes it as `session/prompt`, one turn at a time.
    final runtime = prompts.status.acpRuntimeOf(sessionId);
    if (runtime != null) {
      try {
        await runtime.send(message);
      } on StateError catch (error) {
        throw StateError('NOTHING WAS SENT: ${error.message}.');
      }
      return true;
    }
    if (!held) {
      final started = await resumeWith!(sessionId, message, reveal);
      // Another start of it was in flight and answered this one: its own
      // opening went, not this message, which is sent to it now.
      if (started is SessionStarted && started.adopted) {
        return _deliverNow(sessionId, message, held: true, reveal: reveal);
      }
      if (started case SessionStarted(:final wait?)) return wait;
      return true;
    }
    // A dialog the status has not caught up with eats typed keys.
    if (prompts.status.menuDrawnOn(sessionId) != null) {
      throw StateError(_promptOpen);
    }
    final delivery = await typist.deliver(sessionId, message);
    if (delivery == MessageDelivery.none) {
      throw StateError(
        'That session\'s process ended before the message could be typed '
        'into it. open_session resumes it.',
      );
    }
    return delivery == MessageDelivery.readBack;
  }

  static const _promptOpen =
      'That session has an approval prompt open, so this would press keys in '
      'that prompt rather than send a message — measured against all three '
      'CLIs, none delivered the text and two of them decided the pending '
      'request. Read what is being asked with session_transcript and answer '
      'it with session_answer, which presses the key that agent itself names '
      'and records who decided. Or wait for the prompt to clear and send '
      'then.';

  /// A message queued behind the target's running turn. With [wait], blocks
  /// until it is delivered and the session settles, within one bound.
  Future<Object?> _queuedAnswer(
    Session session,
    AdmitQueued queued, {
    required SessionAttribution? attribution,
    required bool wait,
    num? timeoutSeconds,
  }) async {
    final answer = <String, Object?>{
      'sessionId': session.id,
      'title': session.title,
      'delivered': false,
      'queued': true,
      'queuedId': queued.message.id,
      'position': queued.position,
      'attribution': attribution?.line,
      'note': queued.paused
          ? 'The person paused that session\'s queue, so the message waits '
                'at the server until they resume it; only they can. Do not '
                'send it again.'
          : 'That session is working, so the message waits at the server and '
                'is delivered when its turn ends, one message per turn. Do not '
                'send it again.',
    };
    final queue = this.queue;
    if (!wait || queue == null) return answer;
    final bound = sessionWaitBoundFor(timeoutSeconds);
    final started = DateTime.now();
    final settled = await queue
        .settled(queued.message.id)
        .timeout(bound, onTimeout: () => queued.message);
    if (settled.state != QueuedMessageState.delivered) {
      return <String, Object?>{
        ...answer,
        'queueState': settled.state.name,
        'error': ?settled.error,
      };
    }
    final left = bound - DateTime.now().difference(started);
    final outcome = await waits.wait(
      session.id,
      bound: left.isNegative ? Duration.zero : left,
      inputSent: true,
    );
    return <String, Object?>{
      ...answer,
      'delivered': true,
      'queueState': settled.state.name,
      ...renderWaitOutcome(outcome),
    };
  }

  /// Blocks until [sessionId] settles, and says what it settled on.
  Future<Object?> _wait(String sessionId, {num? timeoutSeconds}) async {
    final session = _session(sessionId);
    if (slotWaits?.of(sessionId) case final why?) {
      return <String, Object?>{
        'sessionId': sessionId,
        'title': session.title,
        'state': 'waitingForSlot',
        'waitingForSlot': why,
        'note':
            'It has not started yet. It starts by itself when a slot frees; '
            'wait again later, or read the capacity tool.',
      };
    }
    final outcome = await waits.wait(
      sessionId,
      bound: sessionWaitBoundFor(timeoutSeconds),
    );
    final ready =
        outcome.state == SessionWaitState.idle ||
        outcome.state == SessionWaitState.done;
    final answer = ready ? await answerOf?.call(sessionId) : null;
    final (text, cut) = answer == null
        ? (null, false)
        : boundedText(answer.text, kFinalAnswerMaxChars);
    return <String, Object?>{
      'sessionId': sessionId,
      'title': session.title,
      ...renderWaitOutcome(outcome),
      if (ready && answerOf != null) ...{
        'finalAnswer': text ?? 'not recorded',
        if (cut) 'finalAnswerTruncated': true,
      },
    };
  }

  /// What this session has said, and which source answered. A source with
  /// nothing in it reports "not recorded", never an empty list.
  Future<Object?> _transcript(
    String sessionId,
    int limit, {
    required bool held,
  }) async {
    final session = _session(sessionId);
    final capped = limit <= 0 ? 20 : (limit > 200 ? 200 : limit);
    final events = _context
        .write(SessionEvents(sessionId))
        .where(
          (event) =>
              event.type == SessionEventTypes.userMessage ||
              event.type == SessionEventTypes.agentMessage,
        )
        .toList();
    final recent = events.length > capped
        ? events.sublist(events.length - capped)
        : events;
    // An agent spoken to over ACP keeps no event log: its conversation is
    // the rows its runtime wrote, live or ended.
    final messages = events.isEmpty
        ? [
            for (final row in SessionMessageDao(
              _context.database,
            ).listAfter(sessionId))
              if (row.role != SessionMessageRole.tool &&
                  row.role != SessionMessageRole.notice &&
                  row.role != SessionMessageRole.error &&
                  row.text.trim().isNotEmpty)
                row,
          ]
        : const <SessionMessage>[];
    final recentMessages = messages.length > capped
        ? messages.sublist(messages.length - capped)
        : messages;
    // An ended pane the host still keeps is read too: a launch that died at
    // once said why on it — a refused flag, a missing login.
    final ended = held ? null : registry.find(hostSessionIdOf(sessionId));
    final screen = held
        ? prompts.status.liveScreenOf(sessionId)?.tailText(capped)
        : ended?.tailText(capped);
    final relayed = _context.write(RelaysTo(sessionId, capped));
    return <String, Object?>{
      'sessionId': sessionId,
      'title': session.title,
      'status': session.status.name,
      'model': _context.modelOf(sessionId),
      'live': held,
      // Beside `turns`, not in it: a relay is a message that crossed from
      // another session, recorded by Karmashala, and never a turn of the
      // user's.
      'relays': <Object?>[
        for (final relay in relayed.relays)
          <String, Object?>{
            'fromSessionId': relay.fromSessionId,
            'at': relay.at.toIso8601String(),
            'text': relay.text,
          },
      ],
      'omittedRelays': relayed.total - relayed.relays.length,
      'relaysSource':
          'messages other sessions sent this one with session_send, as '
          'Karmashala recorded them',
      'turns': <Object?>[
        for (final event in recent)
          <String, Object?>{
            'seq': event.seq,
            'role': event.type == SessionEventTypes.userMessage
                ? 'user'
                : 'agent',
            'at': event.createdAt.toIso8601String(),
            'text': _textOf(event.payload),
          },
        for (final row in recentMessages)
          <String, Object?>{
            'seq': row.ordinal,
            'role': row.role == SessionMessageRole.user ? 'user' : 'agent',
            'at': row.createdAt.toIso8601String(),
            'text': row.text,
          },
      ],
      'omittedTurns': events.isNotEmpty
          ? events.length - recent.length
          : messages.length - recentMessages.length,
      // Two honest absences, said differently on purpose: the log holds
      // nothing for a PTY session, and the screen cannot be read with nothing
      // running.
      'turnsSource': events.isNotEmpty
          ? 'session event log'
          : messages.isNotEmpty
          ? "the conversation the server keeps for an agent it speaks to "
                'over ACP'
          : 'not recorded — this session has no event log; read screen instead',
      'screen': screen,
      'screenSource': screen == null
          ? 'not recorded — no live pane to read'
          : ended != null
          ? 'the pane as it stood when its process '
                '${ended.lifecycle.describe()}'
          : 'the pane as it stands now',
      // What session_answer's `option` indexes, read off the screen: the
      // status may not have caught up with a menu drawn there.
      if (held)
        if (prompts.answers.drawnMenu(sessionId) case final menu?)
          'menu': <String, Object?>{
            'prompt': menu.prompt,
            'options': menu.options,
            'highlighted': menu.highlighted,
            // What session_answer's `ticks` follows, box by box.
            if (menu.isChecklist) ...{
              'checked': menu.checked,
              'boxes': menu.boxes,
              'submit': menu.submit,
            },
          },
    };
  }

  /// The `text` of a message payload, or the payload itself when it is not
  /// one Karmashala wrote. Never throws: one odd row must not stop a
  /// transcript.
  static String _textOf(String payload) {
    try {
      final decoded = jsonDecode(payload);
      if (decoded is Map && decoded['text'] is String) {
        return decoded['text'] as String;
      }
    } on FormatException {
      // Not JSON. Fall through to the raw payload.
    }
    return payload;
  }

  Object? _rename(String sessionId, String title) {
    final trimmed = title.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError('title is required and cannot be blank.');
    }
    _session(sessionId);
    // `byUser` is what stops the title sync taking it back, for the life of
    // the row.
    _context.write(
      SessionEdit(sessionId, SessionPatch.rename(trimmed, byUser: true)),
    );
    return <String, Object?>{'sessionId': sessionId, 'title': trimmed};
  }

  /// Ends the agent process behind a session this server runs; the row and
  /// its transcript survive, and the ending is recorded as the server's.
  /// Nothing running is reported as already stopped, never as a success.
  Future<Object?> _end(
    String sessionId, {
    required bool held,
    String? by,
  }) async {
    final session = _session(sessionId);
    void cancelQueued() => queue?.ended(
      sessionId,
      reason:
          'The session was ended by an agent (session_end) before it could '
          'take this message, so it was not sent.',
      by: by,
    );
    if (!held) {
      // Waiting for a slot: taken out of line, so it never starts.
      if (slotWaits?.cancel(sessionId) ?? false) {
        cancelQueued();
        return <String, Object?>{
          'sessionId': sessionId,
          'title': session.title,
          'ended': true,
          'endedAt':
              'the line for a concurrency slot: it had not started, and now '
              'never will',
        };
      }
      // A row still saying "running" with nothing behind it — an ACP runtime
      // that went with an old server, say — is recorded ended, so it can be
      // archived. Not on an SSH box: a box out of reach may still run it.
      if (session.status.claimsLive && !_onSshBox(session)) {
        cancelQueued();
        _context.write(
          SessionEdit(sessionId, SessionPatch.status(SessionStatus.cancelled)),
        );
        return <String, Object?>{
          'sessionId': sessionId,
          'title': session.title,
          'ended': true,
          'endedAt':
              'its row only: nothing was running it, and its row said '
              '"${session.status.name}"; it now says cancelled',
        };
      }
      throw StateError(
        'Nothing is running that session: no pane shows it and the session '
        'host is not running it, so there is nothing to end.',
      );
    }
    try {
      await registry.close(hostSessionIdOf(sessionId));
    } on UnknownSession {
      throw StateError(
        'Nothing is running that session: no pane shows it and the session '
        'host is not running it, so there is nothing to end.',
      );
    }
    // What waits for it is cancelled, so the queue never resumes it.
    cancelQueued();
    return <String, Object?>{
      'sessionId': sessionId,
      'title': session.title,
      'ended': true,
      'endedAt': 'the session host',
    };
  }

  /// Whether [session]'s checkout is on an SSH box.
  bool _onSshBox(Session session) {
    final rows = _context.database.query(
      'SELECT environment_id FROM repositories WHERE id = ?;',
      [session.repositoryId],
    );
    final environment =
        session.workingDirectory?.environmentId ??
        (rows.isEmpty ? null : rows.single['environment_id'] as String?);
    return environment?.startsWith('ssh:') ?? false;
  }

  /// Types into the session's PTY as the host — its own, or a box session's
  /// over the server's link — not subject to the write token: the desktop
  /// pane that holds it is usually who asked. The Return is read back off the
  /// server's own copy of the screen.
  static SessionMessageTypist typistOver(
    DaemonPromptAnswers prompts, {
    Duration poll = const Duration(milliseconds: 50),
    Duration typedPatience = const Duration(milliseconds: 1500),
    Duration sendPatience = const Duration(seconds: 2),
  }) {
    final status = prompts.status;
    return SessionMessageTypist(
      poll: poll,
      typedPatience: typedPatience,
      sendPatience: sendPatience,
      readScreen: (sessionId) =>
          status.liveScreenOf(sessionId)?.tailText(kMenuScreenRows),
      markersFor: (sessionId) =>
          status.installedAgentOf(sessionId)?.menus?.markers,
      pastePlaceholderFor: (sessionId) =>
          status.installedAgentOf(sessionId)?.terminal.pastePlaceholder,
      type: (sessionId, text) {
        if (!status.typeAsServer(sessionId, utf8.encode(text))) return false;
        // Ends the paste burst an agent like Codex takes fast typing for,
        // which would fold the Return into a newline — as the app's own
        // typist does.
        if (status
                .installedAgentOf(sessionId)
                ?.terminal
                .pasteBurstFoldsReturn ??
            false) {
          status.typeAsServer(sessionId, const [_endOfLineKey]);
        }
        return true;
      },
      press: (sessionId, keys) =>
          status.typeAsServer(sessionId, utf8.encode(keys)),
    );
  }

  /// `Ctrl+E`, `kEndOfLineKey` in `karmashala_terminal_core` (a Flutter
  /// package).
  static const int _endOfLineKey = 0x05;
}
