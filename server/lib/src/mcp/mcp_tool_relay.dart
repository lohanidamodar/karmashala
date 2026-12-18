import 'package:karmashala_mcp/catalogue.dart';

import 'tools/server_tools.dart';

/// The person's tool access settings and where sessions sit, as the relay
/// asks them on each call that needs the grant.
class McpToolAccessLookup {
  const McpToolAccessLookup({
    required this.policy,
    required this.projectOf,
    required this.parentOf,
    this.sessionsIn,
  });

  final McpToolAccessPolicy Function() policy;

  /// The project of a session's repository; null for none or unknown.
  final String? Function(String sessionId) projectOf;

  final String? Function(String sessionId) parentOf;

  /// The sessions recorded in a checkout: its repository id, or its worktree
  /// path. Null when the checkout is unknown, and the lookup null when there
  /// is nothing to ask.
  final Iterable<String>? Function(String repositoryId)? sessionsIn;
}

/// A tool call that could not be run. Its text is exactly what the agent
/// reads after `Error: `.
class McpToolRelayFailure implements Exception {
  const McpToolRelayFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Tool calls taken by the daemon, every one run here by [tools]. Since slice
/// 5b nothing agent-facing is forwarded to an app: a tool that needs a window
/// asks one through a `ClientIntent` and answers the agent itself, at once,
/// when none is open. A server tool is never timed out here — `session_wait`
/// and `terminal_run` block for as long as their own arguments say.
class McpToolRelay {
  McpToolRelay({
    ServerTools? tools,
    this.operatorGranted,
    this.checkpointOwner,
    this.toolAccess,
    this.mentionGranted,
  }) : tools = tools ?? ServerTools();

  /// Whether the person mentioned session [String] (the second) with `@ask:`
  /// in a message they sent [String] (the caller): a `session_send` to it
  /// then runs past the grant and tool access. Nothing else does.
  final bool Function(String callerSessionId, String targetSessionId)?
  mentionGranted;

  /// Whether the person let session [sessionId] operate Karmashala. Null
  /// grants every session — a relay with no store to ask.
  final bool Function(String sessionId)? operatorGranted;

  /// What decides a call without the grant, read per call. Null leaves the
  /// grant alone to decide.
  final McpToolAccessLookup? toolAccess;

  /// The session a checkpoint belongs to, or null when there is none.
  final String? Function(String checkpointId)? checkpointOwner;

  /// Why a call may not run yet, in the words the caller reads, having
  /// recorded it for a person's approval; null when it may. Asks of every
  /// authenticated caller and holds only the bot's (`BotApprovals.hold`). Set
  /// by `serve`, since it answers through what the relay's own tools built.
  String? Function(
    String tool,
    Map<String, dynamic> arguments,
    String callerSessionId,
  )?
  approvalGate;

  /// The tools the server runs.
  final ServerTools tools;

  /// What `tools/list` serves, annotated.
  List<Map<String, dynamic>> catalogue() => annotatedToolSchemas(tools.schemas);

  /// Runs [tool] for [callerSessionId]. Throws [McpToolRelayFailure] for a
  /// tool the server does not serve.
  Future<Object?> call(
    String tool,
    Map<String, dynamic> arguments,
    String? callerSessionId,
  ) {
    // A call that reaches other sessions or agents, from a session the person
    // has not let operate Karmashala, runs only where tool access lets it. A
    // caller in no session is the person's own tooling, set up by them
    // outside any session. [callerSessionId] is the authenticated caller, so a
    // `sessionId` argument naming it is the caller's own session.
    final granted = operatorGranted;
    if (callerSessionId != null &&
        granted != null &&
        tools.serves(tool) &&
        mcpToolNeedsOperatorGrant(
          tool,
          arguments,
          callerSessionId,
          checkpointOwner: checkpointOwner,
        ) &&
        !granted(callerSessionId) &&
        !_mentioned(tool, arguments, callerSessionId)) {
      final access = toolAccess;
      final refusal = access == null
          ? mcpOperatorRefusal(tool)
          : mcpToolAccessRefusal(
              tool,
              arguments,
              callerSessionId,
              policy: access.policy(),
              projectOf: access.projectOf,
              parentOf: access.parentOf,
              sessionsIn: access.sessionsIn,
            );
      if (refusal != null) return Future.error(McpToolRelayFailure(refusal));
    }
    // Beside the grant: never held open, so nothing here waits for a person.
    if (callerSessionId != null && tools.serves(tool)) {
      final held = approvalGate?.call(tool, arguments, callerSessionId);
      if (held != null) return Future.error(McpToolRelayFailure(held));
    }
    return _run(tool, arguments, callerSessionId);
  }

  bool _mentioned(
    String tool,
    Map<String, dynamic> arguments,
    String callerSessionId,
  ) {
    final target = mcpMentionTarget(tool, arguments, callerSessionId);
    return target != null &&
        (mentionGranted?.call(callerSessionId, target) ?? false);
  }

  /// Runs a call a person approved, as [callerSessionId], past both gates:
  /// only `BotApprovals` calls this, with exactly what it recorded.
  Future<Object?> runApproved(
    String tool,
    Map<String, dynamic> arguments,
    String callerSessionId,
  ) => _run(tool, arguments, callerSessionId);

  Future<Object?> _run(
    String tool,
    Map<String, dynamic> arguments,
    String? callerSessionId,
  ) {
    final Future<Object?>? here;
    try {
      here = tools.call(tool, arguments, callerSessionId);
    } on Object catch (error, stack) {
      return _worded(tool, Future.error(error, stack));
    }
    if (here != null) return _worded(tool, here);
    return Future.error(
      McpToolRelayFailure(
        tools.serves(tool)
            ? 'the server could not run $tool'
            : 'no tool is called $tool',
      ),
    );
  }

  /// A cast a tool did not word itself is refused in words, not as a cast.
  static Future<Object?> _worded(String tool, Future<Object?> call) =>
      call.catchError(
        (Object _) => throw McpToolRelayFailure(
          '$tool was given an argument of the wrong type. Check each one '
          'against the tool\'s inputSchema and call it again.',
        ),
        test: (error) => error is TypeError,
      );
}
