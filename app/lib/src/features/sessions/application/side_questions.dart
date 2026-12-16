import 'package:flutter/widgets.dart' show TextEditingController, immutable;
import 'package:riverpod/riverpod.dart';

import '../../../core/util/clock_provider.dart';
import '../domain/message_reply.dart';
import 'session_actions.dart';
import 'session_handoff_service.dart';

/// Ends the prompt of a side question: the fork works in the main session's
/// own files, so it is told to answer and nothing more.
const kSideQuestionNote =
    '(A side question, asked beside our main conversation. Just answer it: '
    'do not change any files or carry on the main task here.)';

/// The question open beside one session: what it is about, and once asked the
/// fork that answers it.
@immutable
class SideQuestion {
  const SideQuestion({this.about, this.sessionId, this.askedAt});

  /// The message it was asked from.
  final MessageReply? about;

  /// The fork answering it; null until it is asked.
  final String? sessionId;
  final DateTime? askedAt;
}

/// **The questions asked beside each session**, by the session they were asked
/// from. Each is a fork of it where it stands, shown in no tab of its own.
class SideQuestions extends Notifier<Map<String, SideQuestion>> {
  final _boxes = <String, TextEditingController>{};

  /// A fork just ended may still be reported running; how often and how far
  /// apart archiving it is tried.
  static const _archiveTries = 8;
  static const _archiveEvery = Duration(milliseconds: 400);

  @override
  Map<String, SideQuestion> build() {
    ref.onDispose(() {
      for (final box in _boxes.values) {
        box.dispose();
      }
    });
    return const {};
  }

  /// The words not asked yet, kept while the panel is closed.
  TextEditingController boxOf(String parentId) =>
      _boxes.putIfAbsent(parentId, TextEditingController.new);

  /// Opens a question beside [parentId], with [words] and what it is [about]
  /// to start from. With neither, one already open is left as it is.
  void begin(String parentId, {String words = '', MessageReply? about}) {
    final open = state[parentId];
    final typed = words.trim();
    if (open != null && typed.isEmpty && about == null) return;
    if (typed.isNotEmpty) {
      final box = boxOf(parentId);
      final kept = box.text.trimRight();
      box.text = kept.isEmpty ? typed : '$kept\n\n$typed';
    }
    _set(
      parentId,
      SideQuestion(
        about: about ?? (open?.sessionId == null ? open?.about : null),
      ),
    );
  }

  /// Starts afresh; the fork that answered the last one stays a session.
  void another(String parentId) => _set(parentId, const SideQuestion());

  /// Forks [parentId] where it stands, with [question] as its first message.
  /// Throws the reason where it could not.
  Future<void> ask(String parentId, String question) async {
    final about = state[parentId]?.about;
    final words = '$question\n\n$kSideQuestionNote';
    final started = await ref
        .read(sessionHandoffServiceProvider)
        .forkSession(
          sessionId: parentId,
          instruction: about?.render(words) ?? words,
          openTab: false,
        );
    _set(
      parentId,
      SideQuestion(
        about: about,
        sessionId: started.session.id,
        askedAt: ref.read(clockProvider).nowUtc(),
      ),
    );
  }

  /// Archives the ended fork beside [parentId] and forgets it. False while
  /// something still runs it.
  Future<bool> archive(String parentId) async {
    final id = state[parentId]?.sessionId;
    if (id == null) return true;
    final actions = ref.read(sessionActionsProvider);
    for (var i = 0; i < _archiveTries; i++) {
      if (i > 0) await Future<void>.delayed(_archiveEvery);
      final result = await actions.archiveSessions([id]);
      if (result.live.isNotEmpty) continue;
      forget(parentId);
      return true;
    }
    return false;
  }

  void forget(String parentId) => state = {...state}..remove(parentId);

  void _set(String parentId, SideQuestion question) =>
      state = {...state, parentId: question};
}

final sideQuestionsProvider =
    NotifierProvider<SideQuestions, Map<String, SideQuestion>>(
      SideQuestions.new,
    );
