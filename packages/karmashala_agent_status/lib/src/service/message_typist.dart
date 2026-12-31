import 'dart:async';

import '../domain/prompt_refusal.dart';

/// Types a message into a session's composer and presses Return **once the
/// screen shows the words are in the field**, then reads the screen again to
/// see the field let them go. A Return that reaches the agent in the same read
/// as the text is folded into a newline by a composer reading the run as a
/// paste: the message then sits in the field, typed but unsent, which is what
/// the phone's messages did while an agent was working. A
/// Return the composer ignored is pressed again — on an empty composer a
/// Return does nothing, so pressing one too many costs nothing.
class SessionMessageTypist {
  SessionMessageTypist({
    required this.readScreen,
    required this.markersFor,
    required this.type,
    required this.press,
    this.pastePlaceholderFor = _noPlaceholder,
    this.poll = const Duration(milliseconds: 50),
    this.typedPatience = const Duration(milliseconds: 1500),
    this.sendPatience = const Duration(seconds: 2),
    this.presses = 3,
    this.leadInGap = const Duration(milliseconds: 200),
    this.settle = const Duration(milliseconds: 300),
  });

  /// How long the screen must stay unchanged, once the words show, before
  /// Return: a long message reaches the agent in several reads, and a Return
  /// among them sends its start alone and leaves the rest as a second
  /// message — the tail is all the recipient sees as the latest.
  final Duration settle;

  /// How long after a lead-in the message is typed, so the two reach the
  /// agent in separate reads.
  final Duration leadInGap;

  /// The bottom rows of the session's pane, or null without one.
  final List<String>? Function(String sessionId) readScreen;

  /// The glyphs the session's agent starts its composer row with, or null when
  /// its screen was never measured — then the send cannot be verified.
  final List<String>? Function(String sessionId) markersFor;

  /// How the session's agent begins the placeholder it shows for a long
  /// paste (`AgentTerminalRules.pastePlaceholder`), or null when none is known.
  final String? Function(String sessionId) pastePlaceholderFor;

  static String? _noPlaceholder(String sessionId) => null;

  /// Types the message into the pane, without its Return; false without one.
  final bool Function(String sessionId, String text) type;

  /// Presses keys in the session's pane; false without one.
  final bool Function(String sessionId, String keys) press;

  final Duration poll;

  /// How long the words may take to show in the composer before Return is
  /// pressed anyway.
  final Duration typedPatience;

  /// How long the composer may take to let one Return's message go.
  final Duration sendPatience;

  /// How many Returns a message may cost, the first included.
  final int presses;

  static const _enter = '\r';

  /// Types [text] into [sessionId] and presses Return until the composer lets
  /// it go. False when the session has no live pane — the caller relaunches
  /// then. Throws [SessionPromptRefusal] when the words were typed but the
  /// composer kept them: the message is on screen, and saying it was sent
  /// would be a lie.
  Future<bool> send(String sessionId, String text) async =>
      await deliver(sessionId, text) != MessageDelivery.none;

  /// [send], saying whether the Return was read back off the screen.
  /// [leadIn] is typed first, as its own write, so it reads as typed rather
  /// than as part of a paste. One message at a time per session: a second
  /// waits for the first's Return, so their keys never interleave.
  Future<MessageDelivery> deliver(
    String sessionId,
    String text, {
    String? leadIn,
  }) {
    final before = _typing[sessionId];
    final run = before == null
        ? _deliver(sessionId, text, leadIn: leadIn)
        : before.then((_) => _deliver(sessionId, text, leadIn: leadIn));
    final done = run.then<void>((_) {}, onError: (Object _) {});
    _typing[sessionId] = done;
    unawaited(
      done.whenComplete(() {
        if (identical(_typing[sessionId], done)) _typing.remove(sessionId);
      }),
    );
    return run;
  }

  final _typing = <String, Future<void>>{};

  Future<MessageDelivery> _deliver(
    String sessionId,
    String text, {
    String? leadIn,
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return MessageDelivery.none;
    if (leadIn != null && leadIn.isNotEmpty) {
      if (!type(sessionId, leadIn)) return MessageDelivery.none;
      await Future<void>.delayed(leadInGap);
    }
    final markers = markersFor(sessionId);
    final before = _rows(sessionId);
    if (!type(sessionId, trimmed)) return MessageDelivery.none;

    final probe = messageProbe(trimmed);
    // A long message a composer folds into "[Pasted text #1]" never shows its
    // words; its placeholder stands for them. An agent that names none is
    // left at one Return, unverified.
    final placeholder = pastePlaceholderFor(sessionId);
    bool holds(List<String> rows) =>
        composerHolds(rows, markers!, probe) ||
        (placeholder != null && composerHolds(rows, markers, placeholder));
    final typed = markers != null && await _until(sessionId, holds);
    if (typed) {
      await _still(sessionId);
    } else if (markers == null &&
        await _until(sessionId, (rows) => rows.join('\n') != before)) {
      // A composer it cannot read: the Return waits for the text to be drawn
      // and the screen to settle, so it is not folded into the paste.
      await _still(sessionId);
    }
    if (!press(sessionId, _enter)) return MessageDelivery.none;
    if (!typed) return MessageDelivery.unverified;

    for (var pressed = 1; ; pressed++) {
      if (await _until(
        sessionId,
        (rows) => !holds(rows),
        within: sendPatience,
      )) {
        return MessageDelivery.readBack;
      }
      if (pressed >= presses) {
        throw const SessionPromptRefusal(
          'the message was typed into this session but its composer did not '
          'send it — it is still in the field, so press Return in its '
          'terminal',
        );
      }
      press(sessionId, _enter);
    }
  }

  String _rows(String sessionId) =>
      (readScreen(sessionId) ?? const []).join('\n');

  /// Waits until the pane's rows have not changed for [settle], or
  /// [typedPatience] has passed.
  Future<void> _still(String sessionId) async {
    final deadline = DateTime.now().add(typedPatience);
    var last = (readScreen(sessionId) ?? const []).join('\n');
    var since = DateTime.now();
    while (DateTime.now().difference(since) < settle) {
      if (DateTime.now().isAfter(deadline)) return;
      await Future<void>.delayed(poll);
      final now = (readScreen(sessionId) ?? const []).join('\n');
      if (now != last) {
        last = now;
        since = DateTime.now();
      }
    }
  }

  /// Whether [test] holds of the pane's rows before [within] runs out.
  Future<bool> _until(
    String sessionId,
    bool Function(List<String> rows) test, {
    Duration? within,
  }) async {
    final deadline = DateTime.now().add(within ?? typedPatience);
    while (!test(readScreen(sessionId) ?? const [])) {
      if (DateTime.now().isAfter(deadline)) return false;
      await Future<void>.delayed(poll);
    }
    return true;
  }
}

/// How a [SessionMessageTypist] send went.
enum MessageDelivery {
  /// Nothing was typed: the session has no live pane.
  none,

  /// Typed with one Return, which could not be read back off the screen.
  unverified,

  /// The composer was seen to let the message go.
  readBack,
}

/// Whether the composer on [rows] still holds [probe]. The composer is the
/// lowest row starting with one of the agent's [markers], and the rows its
/// text wraps on to below it: a message the agent took is drawn *above* that
/// row — queued, or answered — so what is read here is what is still in the
/// field.
bool composerHolds(List<String> rows, List<String> markers, String probe) =>
    composerText(rows, markers)?.contains(probe) ?? false;

/// What the composer on [rows] shows, marker and all, its rows joined by
/// single spaces; null when no row starts with one of [markers].
///
/// It ends at the line an agent draws under it (Claude Code's rule, a box's
/// bottom), so the footer below that — "auto mode on (shift+tab to cycle)" —
/// is never read as typed. An agent that draws none is read to the last row.
String? composerText(List<String> rows, List<String> markers) {
  var at = -1;
  for (var i = rows.length - 1; i >= 0 && at < 0; i--) {
    final trimmed = rows[i].trimLeft();
    if (markers.any(trimmed.startsWith)) at = i;
  }
  if (at < 0) return null;
  final end = rows.indexWhere(_closesComposer.hasMatch, at + 1);
  return _flat(rows.sublist(at, end < 0 ? null : end).join(' '));
}

final _closesComposer = RegExp(r'^\s*(─{8}|╰─)');

/// The words a sent message is looked for by: enough of it to name it, and no
/// more — a composer wraps the rest across rows and columns.
String messageProbe(String text) {
  final flat = _flat(text);
  return flat.length > 40 ? flat.substring(0, 40) : flat;
}

String _flat(String text) => text.trim().replaceAll(RegExp(r'\s+'), ' ');
