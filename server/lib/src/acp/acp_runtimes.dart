import 'dart:async';
import 'dart:io' show Platform;

import 'package:agent_cli/descriptors.dart';
import 'package:agent_cli/process.dart';
import 'package:karmashala_acp/karmashala_acp.dart' show McpServerStdio;
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart'
    show
        ActiveModelSource,
        SessionCommandsChanged,
        SessionNoticed,
        SessionConfigOptionsChanged,
        SessionModesChanged,
        SessionPromptKindsChanged,
        SessionUsageChanged;
import 'package:karmashala_launch/karmashala_launch.dart'
    show kSessionIdEnvironmentVariable;
import 'package:karmashala_projects/store.dart' show RepositoryDao;
import 'package:karmashala_session_engine/store.dart'
    show SessionMessageDao, SessionRepositoryDao, SessionUsageDao;
import 'package:karmashala_store/database.dart' show AppDatabase;

import '../checkpoints/daemon_checkpoints.dart';
import '../data/data_service.dart';
import '../sessions/session_active_models.dart';
import '../status/daemon_agent_status.dart';
import 'acp_login_link.dart';
import 'acp_path_scope.dart';
import 'acp_runtime_host.dart';
import 'acp_process_guard.dart';
import 'acp_session_runtime.dart';
import 'acp_temp_folders.dart';
import 'acp_native_bridge.dart';
import 'acp_terminals.dart';
import 'acp_titles.dart';
import 'acp_transport.dart';

/// What the launcher asks an ACP runtime to run: decided by the one launch
/// path, exactly as a PTY's spawn request is.
class AcpSessionStart {
  const AcpSessionStart({
    required this.sessionId,
    required this.hostSessionId,
    required this.agentId,
    required this.agentName,
    required this.spec,
    required this.executable,
    required this.arguments,
    required this.directory,
    this.environment,
    this.variables = const {},
    this.removed = const {},
    this.mcpUrl,
    this.mcpBridge,
    this.resumeSessionId,
    this.mustResume = false,
    this.resumeAt,
    this.onCutTaken,
    this.risk,
    this.startModeId,
    this.startModelId,
  });

  final String sessionId;
  final String hostSessionId;
  final String agentId;
  final String agentName;
  final AcpLaunchSpec spec;
  final String executable;

  /// After [executable]: the installation's leading arguments, then the
  /// spec's.
  final List<String> arguments;
  final EnvironmentPath directory;
  final ExecutionEnvironment? environment;
  final Map<String, String> variables;
  final Set<String> removed;
  final String? mcpUrl;

  /// Handed over instead of [mcpUrl]; see [AcpSessionRuntime.mcpBridge].
  final McpServerStdio? mcpBridge;
  final String? resumeSessionId;

  /// See [AcpSessionRuntime.mustResume].
  final bool mustResume;

  /// A rewind's cut, for [resumeSessionId]'s load; see
  /// [AcpSessionRuntime.resumeAt].
  final String? resumeAt;
  final void Function()? onCutTaken;
  final PermissionRisk? risk;

  /// See [AcpSessionRuntime.startModeId].
  final String? startModeId;

  /// See [AcpSessionRuntime.startModelId].
  final String? startModelId;
}

/// The checkouts each session spans in [database], primary first: what
/// [AcpRuntimes.checkoutsOf] reads, as the repositories bar writes it.
List<EnvironmentPath> Function(String sessionId) sessionCheckoutsIn(
  AppDatabase database,
) =>
    (sessionId) => [
      for (final link in SessionRepositoryDao(database).linksFor(sessionId))
        ?RepositoryDao(database).getById(link.repositoryId)?.path,
    ];

/// Builds the runtime for one start; the launcher calls `start()` on it.
typedef AcpRuntimeFactory = AcpSessionRuntime Function(AcpSessionStart start);

/// The server's runtimes: each spawned through the environment's command
/// runner, writing to the one `session_messages` table, reporting to [host].
class AcpRuntimes {
  AcpRuntimes({
    required this.messages,
    required this.host,
    required this.runnerFor,
    this.usage,
    this.openLink,
    this.checkoutsOf,
    this.tempFolders,
    this.processGuard,
    DateTime Function()? now,
  }) : _now = now;

  /// Where an agent on this Windows machine gets its own TEMP; null: none.
  final AcpTempFolders? tempFolders;

  /// What ties each agent's process to this server's life; null: nothing.
  final AcpProcessGuard? processGuard;

  final SessionMessageDao messages;

  /// Where each agent's `usage_update`s are kept; null keeps none.
  final SessionUsageDao? usage;
  final AcpRuntimeHost host;
  final CommandRunner Function(ExecutionEnvironment? environment) runnerFor;

  /// Opens a login link on this machine for an agent that cannot
  /// ([serverOpensLoginLinks]); null opens none.
  final void Function(Uri link)? openLink;

  /// The checkouts a session spans now, which its agent's paths may reach
  /// besides its working directory; null: the working directory only.
  final List<EnvironmentPath> Function(String sessionId)? checkoutsOf;
  final DateTime Function()? _now;

  AcpSessionRuntime start(AcpSessionStart start) {
    final checkouts = checkoutsOf;
    final files = AcpPathScope.forEnvironment(
      start.environment,
      start.directory.path,
      environmentId: start.directory.environmentId,
      checkouts: checkouts == null ? null : () => checkouts(start.sessionId),
    );
    return _runtime(
      start,
      files,
      // On the session's machine, through the runner its agent runs through.
      AcpTerminals(
        start: (request) => runnerFor(start.environment).start(request),
        scope: files,
        environmentId: start.directory.environmentId,
        posix: switch (start.environment?.kind) {
          null => !Platform.isWindows,
          EnvironmentKind.windowsNative => false,
          _ => true,
        },
        gitShell: () => findGitShell(runnerFor(start.environment)),
      ),
    );
  }

  AcpSessionRuntime _runtime(
    AcpSessionStart start,
    AcpPathScope files,
    AcpTerminals terminals,
  ) => AcpSessionRuntime(
    id: start.hostSessionId,
    sessionId: start.sessionId,
    agentId: start.agentId,
    agentName: start.agentName,
    spec: start.spec,
    workingDirectory: start.directory.path,
    spawn: () async {
      // A custom agent's own variables first, so the session id and anything
      // the launcher withholds still win.
      final variables = {...start.spec.environment, ...start.variables};
      try {
        final transport = bridgedAcpTransport(
          start.spec,
          await startAcpProcess(
            processGuard?.guarding(runnerFor(start.environment).start) ??
                runnerFor(start.environment).start,
            CommandRequest(
              executable: start.executable,
              arguments: start.arguments,
              workingDirectory: start.directory,
              environment: variables,
              removedEnvironment: start.removed,
            ),
            temp: tempFolders?.forEnvironment(start.environment),
          ),
        );
        final open = openLink;
        return open != null &&
                serverOpensLoginLinks(start.environment?.kind, start.spec)
            ? openingLoginLinks(
                transport,
                open: open,
                agentName: start.agentName,
              )
            : transport;
      } on Object catch (error) {
        throw StateError(
          withoutSecrets('$error', [
            for (final MapEntry(:key, :value) in variables.entries)
              if (key != kSessionIdEnvironmentVariable) value,
          ]),
        );
      }
    },
    messages: messages,
    usage: usage,
    files: files,
    terminals: terminals,
    host: host,
    mcpUrl: start.mcpUrl,
    mcpBridge: start.mcpBridge,
    risk: start.risk,
    startModeId: start.startModeId,
    startModelId: start.startModelId,
    resumeSessionId: start.resumeSessionId,
    mustResume: start.mustResume,
    resumeAt: start.resumeAt,
    onCutTaken: start.onCutTaken,
    now: _now,
  );
}

/// How long a write is held for the before-turn checkpoint. Longer than the
/// hook's bound: nothing dies on the agent's side while it waits.
const Duration kAcpCheckpointHold = Duration(seconds: 5);

/// The server around a runtime: the daemon's status, the checkpoint recorder
/// and its hints, the data channel for modes, the transcripts for rows.
class ServerAcpHost extends AcpRuntimeHost {
  ServerAcpHost({
    required this.agentStatus,
    required this.checkpoints,
    required this.data,
    this.titles,
    this.hold = kAcpCheckpointHold,
    void Function(String message)? log,
  }) : _log = log;

  final DaemonAgentStatus agentStatus;
  final DaemonCheckpoints checkpoints;
  final DataService data;

  /// Where the agent's titles go; null keeps the rows' own.
  final AcpTitles? titles;
  final Duration hold;
  final void Function(String message)? _log;

  /// Set once the transcripts exist; they are built after the launcher.
  void Function(String sessionId)? transcriptsChanged;

  /// Where each agent's word on the model it runs is kept; set by `serve`.
  SessionActiveModels? activeModels;

  @override
  void activeModelChanged(String sessionId, String modelId) =>
      activeModels?.report(sessionId, modelId, source: ActiveModelSource.agent);

  /// What reads an agent's answer for the artifacts it names, and what the
  /// answer reads as with them taken out; set by `serve`.
  void Function(String sessionId, String agentId, String text)? agentSaid;
  String? Function(String agentId, String text)? displayOf;

  @override
  String? agentMessage(String sessionId, String agentId, String text) {
    agentSaid?.call(sessionId, agentId, text);
    return displayOf?.call(agentId, text);
  }

  @override
  void status(
    String sessionId,
    AgentStatusReport report, {
    AgentQuestionSet? question,
  }) => agentStatus.report(sessionId, report, question: question);

  @override
  Future<void> checkpointSettled(String sessionId) => checkpoints.recorder
      .settled(sessionId)
      .timeout(
        hold,
        onTimeout: () => checkpoints.recorder.noteHoldExpired(sessionId),
      )
      .catchError((Object error) {
        log('holding a write of $sessionId for its checkpoint failed: $error');
      });

  @override
  void checkpointTouched(String sessionId, Iterable<String> paths) {
    var touched = false;
    for (final path in paths) {
      if (checkpoints.hints.recordPath(sessionId, path)) touched = true;
    }
    if (touched) checkpoints.recorder.noteTouched(sessionId);
  }

  @override
  void checkpointPrompt(String sessionId, String prompt) =>
      checkpoints.hints.recordPrompt(sessionId, prompt);

  @override
  void modesChanged(SessionModesChanged change) => data.announce([change]);

  @override
  void configOptionsChanged(SessionConfigOptionsChanged change) =>
      data.announce([change]);

  @override
  void usageChanged(SessionUsageChanged change) => data.announce([change]);

  @override
  void commandsChanged(SessionCommandsChanged change) =>
      data.announce([change]);

  @override
  void titleChanged(String sessionId, String title) =>
      titles?.follow(sessionId, title);

  @override
  void promptKindsChanged(SessionPromptKindsChanged change) =>
      data.announce([change]);

  @override
  void notice(String sessionId, String message) =>
      data.announce([SessionNoticed(sessionId: sessionId, message: message)]);

  @override
  void messagesChanged(String sessionId) => transcriptsChanged?.call(sessionId);

  @override
  void log(String message) => _log?.call('acp: $message');
}
