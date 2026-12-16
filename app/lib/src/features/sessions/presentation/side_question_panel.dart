import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:karmashala_ui/dialogs.dart';
import 'package:karmashala_ui/icons.dart';
import 'package:karmashala_ui/panes.dart' show PanePlaceholder;
import 'package:karmashala_ui/tokens.dart';

import '../../../app/shell/phone_shell.dart' show phoneWorkbenchOpener;
import '../../../app/shell/side_panel_state.dart';
import '../../../app/widgets/adaptive_modal.dart';
import '../../explorer/application/explorer_actions.dart';
import '../../explorer/application/session_context.dart';
import '../application/session_handoff_service.dart';
import '../application/side_questions.dart';
import 'end_session_action.dart';
import 'message_composer.dart';
import 'session_transcript_view.dart';
import 'shown_chat.dart';

/// Opens the question beside [sessionId]: the docked side panel where there is
/// room for it, a sheet on a phone, and a drawer where the panel could not
/// show this session.
Future<void> showSideQuestion(BuildContext context, String sessionId) {
  final compact = WidthClass.of(MediaQuery.sizeOf(context).width).isCompact;
  final container = ProviderScope.containerOf(context, listen: false);
  if (!compact &&
      container.read(sidePanelRoomProvider) &&
      container.read(panelSessionIdProvider) == sessionId) {
    container
        .read(sidePanelProvider.notifier)
        .show(SidePanelSurface.sideQuestion);
    return Future.value();
  }
  return showAdaptiveSidePanel<void>(
    context: context,
    title: 'Side question',
    builder: (context) => SideQuestionPanel(
      sessionId: sessionId,
      onClose: () => Navigator.of(context).maybePop(),
    ),
  );
}

/// The side panel's Side question surface, for the session on screen.
class SideQuestionSurface extends ConsumerWidget {
  const SideQuestionSurface({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sessionId = ref.watch(panelSessionIdProvider);
    if (sessionId == null) {
      return const PanePlaceholder(
        message: 'Open a session to ask a question beside it.',
        icon: AppIcons.chatsCircle,
      );
    }
    return SideQuestionPanel(
      key: ValueKey(sessionId),
      sessionId: sessionId,
      onClose: () => ref.read(sidePanelProvider.notifier).collapse(),
    );
  }
}

/// **A question beside [sessionId]'s conversation**: a box to ask it in, then
/// the fork that answers it, as a chat of its own.
class SideQuestionPanel extends ConsumerStatefulWidget {
  const SideQuestionPanel({
    required this.sessionId,
    required this.onClose,
    super.key,
  });

  /// The session asked beside, not the fork.
  final String sessionId;
  final VoidCallback onClose;

  @override
  ConsumerState<SideQuestionPanel> createState() => _SideQuestionPanelState();
}

class _SideQuestionPanelState extends ConsumerState<SideQuestionPanel> {
  bool _archiving = false;

  SideQuestions get _questions => ref.read(sideQuestionsProvider.notifier);

  Future<void> _openTab(String forkId) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    final showWorkbench = phoneWorkbenchOpener(context, ref);
    final actions = ref.read(explorerActionsProvider);
    _questions.forget(widget.sessionId);
    widget.onClose();
    final opened = await actions.openNative(forkId);
    if (!opened.isFailure) showWorkbench?.call();
    if (opened.message case final message?) {
      messenger?.showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<void> _archive(String forkId) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    final running = sessionRunsNow(ref, forkId);
    if (running) {
      if (endSessionWarning(ref, forkId) case final warning?) {
        final go = await showConfirmDialog(
          context,
          title: 'End this side question?',
          message: warning,
          confirmLabel: 'End session',
        );
        if (!go || !mounted) return;
      }
    }
    setState(() => _archiving = true);
    String? say;
    try {
      if (running) await endSessionProcess(ref, forkId);
      if (!await _questions.archive(widget.sessionId)) {
        say = 'It is still stopping. Archive it again in a moment.';
      }
    } on Object catch (error) {
      say =
          'Could not archive it: '
          '${error is StateError ? error.message : error}';
    }
    if (say != null) messenger?.showSnackBar(SnackBar(content: Text(say)));
    if (!mounted) return;
    setState(() => _archiving = false);
    if (say == null) widget.onClose();
  }

  @override
  Widget build(BuildContext context) {
    final parentId = widget.sessionId;
    final question = ref.watch(
      sideQuestionsProvider.select((open) => open[parentId]),
    );
    final forkId = question?.sessionId;
    if (forkId != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _AskedBar(
            onAnother: () => _questions.another(parentId),
            onOpenTab: () => _openTab(forkId),
            onArchive: _archiving ? null : () => _archive(forkId),
          ),
          const Divider(height: 1),
          Expanded(
            child: ChatShownOutsideGroups(
              child: SessionTranscriptView(
                key: ValueKey('side-question-chat:$forkId'),
                sessionId: forkId,
                seenUntil: question?.askedAt,
                resumesInBackground: true,
              ),
            ),
          ),
        ],
      );
    }
    final plan = ref.read(sessionHandoffServiceProvider).forkPlanFor(parentId);
    if (plan.isRefused) {
      return PanePlaceholder(
        message: plan.explanation,
        icon: AppIcons.chatsCircle,
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: Insets.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: PanePlaceholder(
              message: plan.isNative
                  ? 'Ask without disturbing the main conversation. A copy of '
                        'it as it stands answers here.'
                  : 'Ask without disturbing the main conversation. A new '
                        'session answers here, from a written recap of it.',
              icon: AppIcons.chatsCircle,
            ),
          ),
          Flexible(
            flex: 0,
            child: MessageComposer(
              controller: _questions.boxOf(parentId),
              hintText: 'Ask a side question…',
              attaches: false,
              takesKeysOnOpen: () => true,
              reply: question?.about,
              onCancelReply: () => _questions.another(parentId),
              onSend: (words) => _questions.ask(parentId, words),
            ),
          ),
        ],
      ),
    );
  }
}

/// What can be done with a question once it is asked.
class _AskedBar extends StatelessWidget {
  const _AskedBar({
    required this.onAnother,
    required this.onOpenTab,
    required this.onArchive,
  });

  final VoidCallback onAnother;
  final VoidCallback onOpenTab;
  final VoidCallback? onArchive;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final density = UiDensity.of(context);
    Widget action(
      String id,
      String tooltip,
      IconData icon,
      VoidCallback? onPressed,
    ) => IconButton(
      key: ValueKey('side-question-$id'),
      tooltip: tooltip,
      visualDensity: density.controlDensity,
      constraints: density.iconConstraints(Chrome.control),
      padding: EdgeInsets.zero,
      iconSize: density.iconSize(Chrome.iconAction),
      color: theme.colorScheme.onSurfaceVariant,
      icon: Icon(icon),
      onPressed: onPressed,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Insets.md,
        vertical: Insets.xs,
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              'Beside the main conversation',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          action('another', 'Ask another', AppIcons.plus, onAnother),
          action('tab', 'Open in a tab', AppIcons.arrowSquareOut, onOpenTab),
          action('archive', 'End and archive', AppIcons.tray, onArchive),
        ],
      ),
    );
  }
}
