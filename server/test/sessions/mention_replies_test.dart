import 'dart:async';

import 'package:karmashala_host/src/sessions/mention_replies.dart';
import 'package:karmashala_host/src/status/child_turn_wait.dart';
import 'package:test/test.dart';

/// **An `@ask:` answer comes back by itself**: after a `session_send` the
/// person's mention allowed, the target's next turn is followed and what it
/// said goes into the asker's queue as a message — no wait, no polling.
void main() {
  final t0 = DateTime.utc(2026, 12, 18, 9);

  late Set<(String, String)> granted;
  late Set<(String, String)> delegated;
  late Set<String> gone;
  late Map<String, Completer<ChildTurnOutcome>> turns;
  late Map<String, String> answers;
  late List<({String to, String text, String from})> posted;
  late MentionReplies replies;

  setUp(() {
    granted = {('me', 'far')};
    delegated = {};
    gone = {};
    turns = {};
    answers = {};
    posted = [];
    replies = MentionReplies(
      allows: (caller, target) => granted.contains((caller, target)),
      delegatedTo: (caller, target) => delegated.contains((caller, target)),
      nextTurnOf: (target, since) =>
          (turns[target] ??= Completer<ChildTurnOutcome>()).future,
      answerOf: (target, {since}) async => switch (answers[target]) {
        final text? => (text: text, at: since),
        null => null,
      },
      reachable: (caller) => !gone.contains(caller),
      titleOf: (id) => id == 'far' ? 'Build fixes' : null,
      post: (to, text, {required from}) =>
          posted.add((to: to, text: text, from: from)),
    );
  });

  Future<void> settle() => Future<void>.delayed(Duration.zero);

  test('the target\'s answer reaches the asker when its turn ends', () async {
    replies.sent('me', 'far', t0);
    await settle();
    expect(posted, isEmpty, reason: 'nothing until the turn ends');

    answers['far'] = 'CI is green on main.';
    turns['far']!.complete(const ChildTurnOutcome(ChildTurnState.done));
    await settle();
    await settle();

    expect(posted, hasLength(1));
    final reply = posted.single;
    expect(reply.to, 'me');
    expect(reply.from, 'far');
    expect(reply.text, contains('"Build fixes"'));
    expect(reply.text, contains('sessionId: far'));
    expect(reply.text, contains('CI is green on main.'));
    expect(reply.text, contains('session_send'));
  });

  test('a send no mention allowed is not followed', () async {
    replies.sent('me', 'other', t0);
    replies.sent('far', 'me', t0);
    replies.sent(null, 'far', t0);
    await settle();
    expect(turns, isEmpty);
  });

  test('a delegation of the asker\'s reports by itself: not twice', () async {
    delegated.add(('me', 'far'));
    replies.sent('me', 'far', t0);
    await settle();
    expect(turns, isEmpty);
  });

  test('two sends before the answer are answered once', () async {
    replies.sent('me', 'far', t0);
    replies.sent('me', 'far', t0);
    answers['far'] = 'done';
    turns['far']!.complete(const ChildTurnOutcome(ChildTurnState.done));
    await settle();
    await settle();
    expect(posted, hasLength(1));
  });

  test('a target that stops on a prompt or ends says so', () async {
    replies.sent('me', 'far', t0);
    turns['far']!.complete(const ChildTurnOutcome(ChildTurnState.blocked));
    await settle();
    await settle();
    expect(posted.single.text, contains('waiting'));

    turns.remove('far');
    posted.clear();
    replies.sent('me', 'far', t0);
    turns['far']!.complete(
      const ChildTurnOutcome(ChildTurnState.ended, idle: true),
    );
    await settle();
    await settle();
    expect(posted.single.text, contains('ended'));
  });

  test('an asker that has gone is told nothing', () async {
    replies.sent('me', 'far', t0);
    gone.add('me');
    answers['far'] = 'late';
    turns['far']!.complete(const ChildTurnOutcome(ChildTurnState.done));
    await settle();
    await settle();
    expect(posted, isEmpty);
  });

  test('a grant taken back before the answer stops it', () async {
    replies.sent('me', 'far', t0);
    granted.clear();
    answers['far'] = 'late';
    turns['far']!.complete(const ChildTurnOutcome(ChildTurnState.done));
    await settle();
    await settle();
    expect(posted, isEmpty);
  });
}
