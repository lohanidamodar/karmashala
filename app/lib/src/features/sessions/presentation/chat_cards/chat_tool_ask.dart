import 'dart:async';

import 'package:agent_cli/descriptors.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:karmashala_ui/tokens.dart';

import '../../../agents/application/agent_providers.dart';
import '../../../remote/application/remote_approval_bindings.dart'
    show chatOpenQuestionProvider;
import '../../application/session_status_providers.dart';
import '../approval_request_card.dart';
import '../chat_transcript.dart' show ToolRowStandIn;
import 'plan_approval_card.dart';

/// Only a card in this transcript can take the place of its dock.
class ChatAskScope extends InheritedNotifier<ChatAsks> {
  const ChatAskScope({
    required super.notifier,
    required super.child,
    super.key,
  });

  static ChatAsks? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ChatAskScope>()?.notifier;

  static bool inline(BuildContext context, String sessionId) =>
      of(context)?._cards.containsValue(sessionId) ?? false;
}

class ChatAsks extends ChangeNotifier {
  final _cards = <Object, String>{};
  String? _reveal;
  bool _disposed = false;

  // Rows mount and unmount during build. Keep each until its own removal.
  void _track(Object row, String? sessionId) => scheduleMicrotask(() {
    if (_disposed || _cards[row] == sessionId) return;
    if (sessionId == null) {
      _cards.remove(row);
    } else {
      _cards[row] = sessionId;
    }
    notifyListeners();
  });

  void reveal(String sessionId) {
    _reveal = sessionId;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// Whether [report] is asking about the call [toolUseId]: an approval whose
/// hook or protocol request named that call.
bool asksAboutCall(AgentStatusReport? report, String toolUseId) =>
    report != null &&
    report.status == AgentActivityStatus.awaitingApproval &&
    report.waiting == AgentWaitKind.approval &&
    report.toolAsk?.toolUseId == toolUseId;

/// **The pending approval or question, under the call it is about.** The
/// dock's own card and answers, so either place answers the one prompt and
/// both clear when the agent moves on. Nothing at all for any other call.
class ChatToolAsk extends ConsumerStatefulWidget {
  const ChatToolAsk({
    required this.sessionId,
    required this.toolUseId,
    this.toolName,
    super.key,
  });

  final String sessionId;
  final String toolUseId;

  /// The pending call's own tool, which names a plan prompt the screen
  /// shows when no hook said which call it is about.
  final String? toolName;

  @override
  ConsumerState<ChatToolAsk> createState() => _ChatToolAskState();
}

class _ChatToolAskState extends ConsumerState<ChatToolAsk> {
  ChatAsks? _asks;
  String? _shown;

  @override
  void dispose() {
    _asks?._track(this, null);
    super.dispose();
  }

  /// Scrolls this card wholly into view once laid out, and takes the request.
  void _reveal() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!mounted) return;
    if (_asks?._reveal != widget.sessionId) return;
    _asks?._reveal = null;
    // The far edge first, then the near one: the answers, then its top.
    for (final policy in const [
      ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      ScrollPositionAlignmentPolicy.keepVisibleAtStart,
    ]) {
      Scrollable.ensureVisible(context, alignmentPolicy: policy);
    }
  });

  /// Told after the frame: the row is an ancestor, mid-build.
  void _standIn(bool standsIn) {
    final row = ToolRowStandIn.of(context);
    if (row == null || row.value == standsIn) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) row.value = standsIn;
    });
  }

  /// A plan prompt read off the screen: an approval no hook named a call
  /// for, while this pending call is the agent's plan tool.
  bool _screenPlanPrompt(AgentStatusReport? report, AgentRegistry registry) =>
      report != null &&
      report.toolAsk == null &&
      report.status == AgentActivityStatus.awaitingApproval &&
      report.waiting == AgentWaitKind.approval &&
      widget.toolName != null &&
      registry.byId(report.agentId)?.planApproval?.toolName == widget.toolName;

  @override
  Widget build(BuildContext context) {
    final status = agentSessionStatusProvider(widget.sessionId);
    final registry = ref.read(agentRegistryProvider);
    final approval = ref.watch(
      status.select((s) {
        final report = s.asData?.value;
        return asksAboutCall(report, widget.toolUseId) ||
            _screenPlanPrompt(report, registry);
      }),
    );
    // A question names its call in the question itself, read off the hook or
    // the agent's record.
    final questionOpen = ref.watch(
      status.select((s) => s.asData?.value.hasOpenQuestion ?? false),
    );
    final asking =
        approval ||
        questionOpen &&
            ref.watch(
                  chatOpenQuestionProvider(
                    widget.sessionId,
                  ).select((q) => q.value?.toolUseId),
                ) ==
                widget.toolUseId;
    final asks = asking ? ChatAskScope.of(context) : null;
    final shown = asking ? widget.sessionId : null;
    if (_asks != asks || _shown != shown) {
      _asks?._track(this, null);
      _asks = asks;
      _shown = shown;
      asks?._track(this, shown);
    }
    // An open question says all its row would, so it stands in for the row.
    _standIn(asking && !approval);
    if (!asking) return const SizedBox.shrink();
    if (asks?._reveal == widget.sessionId) {
      _reveal();
    }
    // A plan prompt, when the agent's descriptor says this ask is one.
    final report = ref
        .read(agentSessionStatusProvider(widget.sessionId))
        .asData
        ?.value;
    final descriptor = report == null
        ? null
        : ref.read(agentRegistryProvider).byId(report.agentId);
    final support = descriptor?.planApproval;
    final plan =
        support?.planIn(report?.toolAsk) ??
        (_screenPlanPrompt(report, registry) ? '' : null);
    if (report != null && support != null && plan != null) {
      return Padding(
        key: ValueKey('plan-approval:${widget.toolUseId}'),
        padding: const EdgeInsets.only(top: Insets.sm),
        child: PlanApprovalCard(
          sessionId: widget.sessionId,
          report: report,
          plan: plan,
          support: support,
          agentName: descriptor!.displayName,
        ),
      );
    }
    return Padding(
      key: ValueKey('chat-ask:${widget.toolUseId}'),
      padding: const EdgeInsets.only(top: Insets.sm),
      child: ApprovalRequestCard(
        sessionId: widget.sessionId,
        docked: true,
        inline: true,
        touch: UiDensity.of(context).isTouch,
      ),
    );
  }
}
