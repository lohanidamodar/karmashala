import 'agent_usage_endpoint.dart';
import 'usage_limit_evidence.dart';

/// **What the app can learn about an agent's usage and limits.**
class AgentUsageSupport {
  const AgentUsageSupport({
    required this.endpoint,
    this.reportsResetTime = false,
    this.limitEvidence = const NoUsageLimitEvidence(),
    this.onlyWhenAsked = false,
  });

  /// Where a reading comes from.
  final AgentUsageEndpoint endpoint;

  /// Whether [endpoint] is read only when a person asks — a Refresh, a
  /// switch of account, a resume they are scheduling — and never on a
  /// schedule, on a session moving, or for any other unattended reader.
  /// Between asks the last reading is shown with its age, or none.
  final bool onlyWhenAsked;

  /// Whether a reading names when a spent window resets — what lets a resume
  /// be scheduled for the reset rather than for a time the user picks.
  final bool reportsResetTime;

  /// What the agent itself leaves behind when a turn ends on a usage limit.
  final UsageLimitEvidence limitEvidence;
}
