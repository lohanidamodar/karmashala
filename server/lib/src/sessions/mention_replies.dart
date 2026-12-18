import 'dart:async';

import '../status/child_turn_wait.dart';
import 'delegation_results.dart' show kDelegationAnswerMaxChars;
import 'session_subagents.dart' show boundedText;

/// **An `@ask:` answer, brought back to the asker** (PROJECT.md §24): after
/// a `session_send` the person's mention allowed, the target's next turn is
/// followed, and when it settles what the target said goes into the asker's
/// queue as a message — delivered at once to an idle asker, after its turn
/// to a busy one. One follow per pair at a time: a second send before the
/// answer is answered by the same turn end.
///
/// Not kept across a restart: a follow the server was holding is dropped,
/// and the asker can still read the target with `session_transcript`.
class MentionReplies {
  MentionReplies({
    required this.allows,
    required this.nextTurnOf,
    required this.answerOf,
    required this.reachable,
    required this.post,
    this.delegatedTo,
    this.titleOf,
    this.log,
  });

  /// Whether the person's `@ask:` lets [String] (the caller) message
  /// [String] (the target) now: read when the send goes and again when the
  /// answer would.
  final bool Function(String callerId, String targetId) allows;

  /// Settles when the next turn [String] works does —
  /// `ChildTurnWait.nextTurn`.
  final Future<ChildTurnOutcome> Function(String targetId, DateTime since)
  nextTurnOf;
  final AnswerOf answerOf;

  /// Whether a message may be queued for the asker: it exists, is neither
  /// ended nor archived, and something runs it.
  final bool Function(String callerId) reachable;

  /// Puts [text] into [String]'s queue, from [from].
  final void Function(String callerId, String text, {required String from})
  post;

  /// Whether the target is the caller's own delegation, whose turn ends
  /// already reach it: a follow here would tell it twice.
  final bool Function(String callerId, String targetId)? delegatedTo;
  final String? Function(String sessionId)? titleOf;
  final void Function(String message)? log;

  final _following = <(String, String)>{};

  /// [callerId] sent [targetId] a message at [at] (`session_send`, not
  /// waited on): follow the turn it starts when a mention allowed it.
  void sent(String? callerId, String targetId, [DateTime? at]) {
    if (callerId == null || callerId == targetId) return;
    if (!allows(callerId, targetId)) return;
    if (delegatedTo?.call(callerId, targetId) ?? false) return;
    if (!_following.add((callerId, targetId))) return;
    unawaited(_follow(callerId, targetId, at ?? DateTime.now().toUtc()));
  }

  Future<void> _follow(String callerId, String targetId, DateTime since) async {
    try {
      final outcome = await nextTurnOf(targetId, since);
      final answer = await answerOf(targetId, since: since);
      if (!allows(callerId, targetId) || !reachable(callerId)) {
        log?.call('@ask: $targetId answered; $callerId is not told');
        return;
      }
      post(
        callerId,
        mentionReplyMessage(
          targetId: targetId,
          title: titleOf?.call(targetId),
          outcome: outcome,
          answer: answer?.text,
        ),
        from: targetId,
      );
      log?.call('@ask: $targetId answered $callerId');
    } on Object catch (error) {
      log?.call('@ask: following $targetId for $callerId failed: $error');
    } finally {
      _following.remove((callerId, targetId));
    }
  }
}

/// What the asker reads when [targetId]'s turn after its message settles.
String mentionReplyMessage({
  required String targetId,
  required String? title,
  required ChildTurnOutcome outcome,
  required String? answer,
}) {
  final who = '"${title ?? 'A session'}" (sessionId: $targetId)';
  final said = answer?.trim();
  final (body, cut) = said == null || said.isEmpty
      ? ('', false)
      : boundedText(said, kDelegationAnswerMaxChars);
  final how = switch (outcome.state) {
    ChildTurnState.done || ChildTurnState.running => 'answered your message',
    ChildTurnState.blocked =>
      'stopped on a prompt and is waiting for the person',
    ChildTurnState.failed => 'failed on the turn your message started',
    ChildTurnState.ended =>
      outcome.idle
          ? 'ended without taking your message'
          : 'ended after your message',
  };
  return [
    '(Karmashala: $who, which you messaged with @ask:, $how.)',
    if (body.isNotEmpty) body,
    if (cut) '(Cut short: read the rest with session_transcript.)',
    '(Reply with session_send (sessionId: $targetId); its next answer comes '
        'back here too.)',
  ].join('\n\n');
}
