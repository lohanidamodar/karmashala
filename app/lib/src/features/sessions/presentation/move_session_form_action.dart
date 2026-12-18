import 'package:agent_cli/descriptors.dart' show AgentRunForm;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:karmashala_session/session.dart';
import 'package:karmashala_ui/dialogs.dart';
import 'package:karmashala_ui/icons.dart';
import 'package:karmashala_ui/tokens.dart';

import '../../../core/capabilities/capabilities.dart';
import '../application/session_handoff_service.dart';
import '../application/session_providers.dart';
import '../application/session_status_providers.dart';
import '../application/session_ui_providers.dart';
import 'end_session_action.dart';

/// The glyph a move to [form] wears: the view toggle's own two.
IconData iconOfForm(AgentRunForm form) => switch (form) {
  AgentRunForm.terminal => AppIcons.terminal,
  AgentRunForm.chat => AppIcons.chatCircle,
};

/// **"Move to Chat" / "Move to Terminal"** from a session's menu: its agent
/// stops and goes on in its other form, the same session on the same
/// conversation. A running one asks first. Read again here, as the session
/// may have moved on while the menu was open.
Future<void> moveSessionFormFromUi(
  BuildContext context,
  WidgetRef ref,
  Session session,
) async {
  final id = session.id;
  final service = ref.read(sessionHandoffServiceProvider);
  final messenger = ScaffoldMessenger.maybeOf(context);
  void say(String words) =>
      messenger?.showSnackBar(SnackBar(content: Text(words)));

  SessionFormMove? offered() => service.formMoveFor(
    ref.read(sessionsDataProvider).getById(id) ?? session,
  );
  var move = offered();
  if (move == null) return;
  if (move.blocked != null) return say(move.label);
  if (sessionRunsNow(ref, id)) {
    final confirmed = await showConfirmDialog(
      context,
      title: 'Move "${session.title}" to the ${move.form.name}?',
      message:
          'The agent stops and starts again as a ${move.form.name}, in the '
          'same conversation. Anything typed and not sent in it is lost.',
      confirmLabel: move.verb,
    );
    if (!confirmed || !context.mounted) return;
    final now = offered();
    if (now == null || now.form != move.form) return;
    if (now.blocked != null) return say(now.label);
    move = now;
  }
  final starting = ref.read(sessionsStartingProvider.notifier)..add(id);
  String words;
  try {
    final started = await service.switchForm(sessionId: id, form: move.form);
    words = [
      if (started.wait case final wait?)
        '"${session.title}" goes on in the ${move.form.name} once a slot is '
            'free: ${wait.reason}'
      else
        '"${session.title}" goes on in the ${move.form.name}.',
      ?started.workingDirectoryNotice,
    ].join(' ');
  } on Object catch (error) {
    words =
        'Could not move "${session.title}": '
        '${error is StateError ? error.message : error}';
  } finally {
    starting.remove(id);
    ref.publishSessionChange(SessionChange.statusChanged(id));
  }
  say(words);
}

/// The session ⋯'s move, in words, with its reason when it cannot be picked;
/// nothing for a session that has no other form.
class MoveSessionFormButton extends ConsumerWidget {
  const MoveSessionFormButton({
    required this.sessionId,
    required this.onMove,
    super.key,
  });

  final String sessionId;
  final void Function(Session session) onMove;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watchSession(sessionId);
    ref.watch(capabilitiesProvider);
    ref.watch(sessionsStartingProvider.select((s) => s.contains(sessionId)));
    ref.watch(agentSessionStatusProvider(sessionId));
    final session = ref.read(sessionsDataProvider).getById(sessionId);
    if (session == null) return const SizedBox.shrink();
    final move = ref.read(sessionHandoffServiceProvider).formMoveFor(session);
    if (move == null) return const SizedBox.shrink();
    return TextButton.icon(
      key: const ValueKey('session-move-form'),
      onPressed: move.blocked == null ? () => onMove(session) : null,
      icon: Icon(iconOfForm(move.form), size: Chrome.iconSmall),
      label: Text(move.label),
    );
  }
}
