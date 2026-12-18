import 'package:karmashala_ui/panes.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:karmashala_session/transcript.dart'
    show ChatViewEvidence, SessionChatView;

import '../../../core/capabilities/capabilities.dart';
import '../../sessions/data/server_transcripts.dart';
import '../../settings/application/settings_controller.dart';

import 'package:karmashala_ui/primitives.dart';
import 'package:karmashala_ui/icons.dart';
import '../../editor/application/code_editor_providers.dart';
import '../../files/data/pick_server.dart';
import '../../files/presentation/take_photo.dart';
import 'package:agent_cli/process.dart';
import '../../sessions/application/session_actions.dart';
import '../../sessions/application/session_ui_providers.dart';
import '../../sessions/presentation/chat_transcript.dart';
import '../../sessions/presentation/message_composer.dart';
import '../../sessions/presentation/session_transcript_view.dart'
    show systemTerminalMenuItems;
import '../../sessions/presentation/transcript_links.dart';
import '../../sessions/presentation/transcript_image_preview.dart'
    show TranscriptImageSource;
import '../../media/application/session_media_providers.dart'
    show sessionImageFetchProvider;
import '../../terminal/application/system_terminal_providers.dart';
import 'package:karmashala_terminal_runtime/system_terminals.dart';
import 'package:agent_cli/read.dart';
import 'package:karmashala/src/features/sessions/application/session_providers.dart';
import 'package:karmashala_ui/tokens.dart';

/// History for an imported CLI session, rendered like the chat transcript.
/// Typing a message resumes it in place, replacing the imported entry.
class ImportedSessionView extends ConsumerStatefulWidget {
  const ImportedSessionView({required this.sessionId, super.key});

  final String sessionId;

  @override
  ConsumerState<ImportedSessionView> createState() =>
      _ImportedSessionViewState();
}

class _ImportedSessionViewState extends ConsumerState<ImportedSessionView> {
  Future<void> _openIn(ImportedSession session, SystemTerminal terminal) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      await ref
          .read(sessionActionsProvider)
          .openInSystemTerminal(session, terminal);
      messenger.showSnackBar(
        SnackBar(content: Text('Opening in ${terminal.label}…')),
      );
    } catch (e) {
      messenger.showSnackBar(
        SnackBar(content: Text(e is StateError ? e.message : '$e')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // One imported record, drawn by id. Another session moving says nothing
    // about it.
    ref.watchSession(widget.sessionId);
    final session = ref
        .read(importedSessionsProvider)
        .getById(widget.sessionId);

    if (session == null) {
      return const PanePlaceholder(
        message: 'Imported session not found.',
        icon: AppIcons.warningCircle,
      );
    }

    final transcript = ref.watch(importedTranscriptProvider(widget.sessionId));
    final terminals = ref.watch(availableSystemTerminalsProvider);
    // Read by the server (Stage 0 step 6): what it holds beyond these rows,
    // and why it has none.
    final caps = ref.watch(capabilitiesProvider);
    final transcripts = ref.read(serverTranscriptsProvider);
    final window = caps.chatViaServer
        ? transcripts.windowFor(widget.sessionId, transcript.asData?.value)
        : null;
    final earlier = window != null && window.hasOlder ? window.from : 0;
    final absence = window?.absence;
    final emptyHint = !caps.chatViaServer && !caps.readsServerDisk
        ? 'This server is older than the app. Update it to see the '
              'conversation here.'
        : absence != null && absence != ChatViewEvidence.notLocated
        ? 'No readable history — '
              '${SessionChatView.read(absence, prior: false).reason} '
              'Send a message to continue it.'
        : 'No readable history — send a message to continue it.';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            Insets.xs,
            Insets.xs,
            Insets.sm,
            Insets.xs,
          ),
          child: Row(
            children: [
              IconButton(
                tooltip: 'Back',
                icon: const Icon(AppIcons.arrowLeft),
                onPressed: () => ref
                    .read(selectedImportedSessionIdProvider.notifier)
                    .select(null),
              ),
              Expanded(
                child: Text(
                  session.displayTitle,
                  style: theme.textTheme.titleSmall,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              terminals.maybeWhen(
                data: (list) => list.isEmpty
                    ? const SizedBox.shrink()
                    : PopupMenuButton<SystemTerminal>(
                        tooltip: 'Open in system terminal',
                        icon: const Icon(AppIcons.arrowSquareOut),
                        onSelected: (t) => _openIn(session, t),
                        itemBuilder: (_) => systemTerminalMenuItems(list),
                      ),
                orElse: () => const SizedBox.shrink(),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          // Pictures in its rows come through the server when it is
          // elsewhere.
          child: TranscriptImageSource(
            fetch: ref.watch(sessionImageFetchProvider(widget.sessionId)),
            child: transcript.when(
              loading: () => const Center(
                child: InlineSpinner(size: InlineSpinnerSize.large),
              ),
              error: (e, _) => PanePlaceholder(
                message: 'Could not read history: $e',
                icon: AppIcons.warningCircle,
              ),
              data: (messages) => ChatTranscriptView(
                // Per session, or a switch keeps the last one's scroll offset.
                key: ValueKey(widget.sessionId),
                sentencePerLine: ref.watch(
                  settingsControllerProvider.select(
                    (s) => s.chatSentencePerLine,
                  ),
                ),
                messages: [
                  for (final m in messages)
                    ChatMessage(
                      role: m.role,
                      text: m.text,
                      tool: m.tool,
                      images: m.images,
                    ),
                ],
                earlier: earlier,
                onLoadEarlier: earlier > 0
                    ? () => unawaited(transcripts.loadOlder(widget.sessionId))
                    : null,
                firstOrdinal: window?.from ?? 0,
                // An imported session records paths in the environment it ran in;
                // an image read in WSL needs its host form before `dart:io` can.
                resolveHostPath: (path) => ref
                    .read(editorActionsProvider)
                    .windowsPathFor(
                      EnvironmentPath(
                        environmentId: session.environmentId,
                        path: path,
                      ),
                    ),
                // Links open as they do in every other transcript; a path
                // has no session record to be placed against.
                onLinkTap: (href) => unawaited(
                  openTranscriptLink(
                    context,
                    ref,
                    href,
                    openPath: null,
                    say: (said) => ScaffoldMessenger.maybeOf(
                      context,
                    )?.showSnackBar(SnackBar(content: Text(said))),
                  ),
                ),
                emptyHint: emptyHint,
                agentId: session.cli,
                footer: MessageComposer(
                  // Continuing starts the session, then sends to it.
                  enabled: caps.mayStart && caps.maySend,
                  attaches: caps.mayAttach,
                  hintText: !caps.mayStart
                      ? kStartNotGranted
                      : !caps.maySend
                      ? kPromptNotGranted
                      : 'Continue this session — type a message',
                  // Attachments go where the session's agent runs.
                  server: () =>
                      ref.read(pickServerProvider(session.environmentId)),
                  camera: () => devicePhotosFor(context, ref),
                  onSend: (text) => ref
                      .read(sessionActionsProvider)
                      .resumeAndSend(session, text),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
