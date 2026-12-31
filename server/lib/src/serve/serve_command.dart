import 'dart:async';
import 'dart:io';

import 'package:agent_cli/descriptors.dart'
    show
        AcpLaunchSpec,
        AgentActivityStatus,
        PermissionRisk,
        PermissionSelection,
        carryPermission;
import 'package:agent_cli/discovery.dart' show AgentInstallation;
import 'package:agent_cli/process.dart'
    show
        CommandRunnerFactory,
        EnvironmentKind,
        EnvironmentPath,
        ExecutionEnvironment,
        localHostEnvironment,
        localHostEnvironmentId;
import 'package:agent_cli/read.dart' show CliStoreLocator;
import 'package:karmashala_git/github.dart' show GhCommandLogin, GithubClient;
import 'package:karmashala_git/worktrees.dart' show WorktreeService;
import 'package:karmashala_environments/store.dart'
    show AcpAuthChoiceDao, ExecutionEnvironmentDao;

import 'package:karmashala_files/karmashala_files.dart' show SftpFileSpace;
import 'package:karmashala_checkpoints/store.dart'
    show
        CheckpointDao,
        CheckpointScreenshotDao,
        sweepCheckpointScreenshotFolders;
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart'
    show
        AnthropicSignIn,
        AutomationSave,
        DataRefused,
        HostRunsSyncBegin,
        HostRunsSyncChunk,
        HostRunsSyncCommit,
        InboxDismiss,
        kRunOutputStream,
        kTunnelBytesStream,
        DecisionAppend,
        DecisionRecorded,
        OpenSessionTab,
        OpenTerminalTab,
        SessionAgentChanged,
        SessionNoticed,
        SessionQueueChanged,
        CapacityChanged,
        LaunchPriority,
        SessionSend,
        SessionSent,
        TabReveal,
        TerminalOpen,
        UsageLimitNotice,
        UsageLimitNoticed,
        kDeviceScreenStream,
        kFlutterLogsStream;
import 'package:karmashala_flutter_apps/flutter_apps.dart'
    show FlutterAppException;
import 'package:karmashala_launch/karmashala_launch.dart' show AgentPaneLaunch;
import 'package:karmashala_remote/client.dart' show DesktopServerDialer;
import 'package:karmashala_session_engine/karmashala_session_engine.dart'
    show hostSessionIdOf;
import 'package:karmashala_session_engine/store.dart'
    show
        DecisionRecordDao,
        SessionDelegationDao,
        ImportedSessionDao,
        SessionDao,
        SessionHandoffDao,
        SessionAgentSpanDao,
        SessionMessageDao,
        SessionQueueDao,
        SessionRepositoryDao,
        SessionUsageDao;
import 'package:karmashala_core/visuals.dart' show VisualKind;
import 'package:karmashala_core/util.dart' show SystemClock;
import 'package:karmashala_store/database.dart';
import 'package:path/path.dart' as p;

import '../acp/acp_auth.dart';
import '../acp/acp_runtimes.dart';
import '../acp/acp_titles.dart';
import '../acp/acp_transport.dart';
import '../acp/acp_session_modes.dart';
import '../acp/acp_process_guard.dart';
import '../acp/acp_temp_folders.dart';
import '../acp/acp_version_cache.dart';
import '../acp/acp_version_probe.dart';
import '../agents/agent_folder_trust.dart';
import '../agents/agent_registry_holder.dart';
import '../agents/registered_project_trust.dart';
import '../agents/server_agent_work.dart';
import '../bot/bot_approvals.dart';
import '../bot/bot_instructions.dart';
import '../bot/server_bot.dart';
import '../artifacts/artifact_tool_set.dart';
import '../artifacts/visualize_tool_set.dart';
import '../artifacts/server_artifact_markers.dart';
import '../artifacts/server_artifacts.dart';
import '../automations/github/daemon_github.dart'
    show kGithubPollVariable, kGithubSweepEvery;
import '../automations/hosted_agent_launcher.dart';
import '../automations/server_usage_limits.dart' show usageLimitQueueHold;
import '../mcp/tools/checkout_sessions.dart';
import '../mcp/tools/continuation_tool_set.dart';
import '../mcp/tools/session_archive_tool_set.dart';
import '../mcp/tools/recording_tool_set.dart';
import '../mcp/tools/terminal_tool_set.dart';
import '../mcp/tools/window_tool_sets.dart';
import '../mcp/tools/capacity_tool_set.dart';
import '../sessions/launch/capacity/awaited_launches.dart';
import '../sessions/launch/capacity/launch_slots.dart';
import '../sessions/launch/capacity/slot_waits.dart';
import '../sessions/launch/capacity/session_launch_gate.dart';
import '../sessions/launch/conversation_presence.dart';
import '../sessions/mention_replies.dart';
import '../sessions/session_mention_grants.dart';
import '../sessions/rewind/daemon_rewind_files.dart';
import '../sessions/rewind/rewind_cuts.dart';
import '../sessions/rewind/session_rewinds.dart';
import '../sessions/rewind/terminal_rewind.dart';
import '../sessions/launch/handoff_delivery.dart';
import '../sessions/launch/launch_settings.dart';
import '../sessions/launch/session_handoffs.dart';
import '../sessions/launch/server_session_launcher.dart';
import '../sessions/launch/server_session_work.dart';
import '../sessions/launch/session_continuations.dart';
import '../sessions/interrupted_turns.dart';
import '../sessions/session_input.dart';
import '../sessions/delegation_results.dart';
import '../sessions/session_active_models.dart';
import '../sessions/session_activity_recorder.dart';
import '../sessions/session_attach.dart';
import '../sessions/session_detach.dart';
import '../sessions/session_queue.dart';
import '../status/turn_settlement.dart';
import '../sessions/idle_agent_sleep.dart';
import '../sessions/session_ends_with_server.dart';
import '../sessions/session_media.dart';
import '../sessions/session_message_transcripts.dart';
import '../sessions/saved_readings_db.dart';
import '../sessions/session_record_readings.dart';
import '../sessions/session_record_worker.dart';
import '../sessions/session_records.dart';
import '../sessions/session_subagents.dart';
import '../sessions/session_agent_stitching.dart';
import '../sessions/session_transcripts.dart';
import '../status/child_turn_wait.dart';
import '../status/hosted_session_wait.dart';
import '../stores/server_store_desk.dart';
import 'package:store_console/store_console.dart' show StoreKind;
import '../stores/probe_store_fixture.dart';
import '../stores/store_change_inbox.dart';
import '../agents/server_agents.dart';
import '../automations/daemon_agents.dart';
import '../automations/daemon_automations.dart';
import '../pipelines/pipeline_follow_through.dart';
import '../pipelines/pipeline_tool_set.dart';
import '../pipelines/server_pipelines.dart';
import '../automations/webhooks/daemon_webhooks.dart';
import '../automations/webhooks/server_hook_vault.dart';
import '../automations/server_resume_runner.dart';
import 'package:karmashala_session/session.dart'
    show QueuedMessageOrigin, SessionStatus, kAgentToolAccessKey;
import 'package:karmashala_mcp/catalogue.dart' show McpToolAccessPolicy;
import 'package:karmashala_projects/store.dart' show RepositoryDao;
import 'package:karmashala_session/events.dart'
    show DecisionKind, DecisionOrigin, DecisionRecord;
import '../automations/session_mcp_access.dart';
import '../companion/daemon_companion.dart';
import '../companion/local_relay.dart' show LocalRelayState;
import '../domain/session_registry.dart';
import '../devices/device_app_discovery.dart';
import '../devices/device_screens.dart';
import '../devices/host_devices_work.dart';
import '../devices/live_screens.dart';
import '../devices/server_device_claims.dart';
import '../devices/peers/device_peer_store.dart';
import '../devices/peers/device_peers.dart';
import '../devices/peers/peer_link.dart';
import '../devices/peers/peer_sync.dart';
import '../devices/runs/host_mirrors.dart';
import '../devices/runs/host_runs_work.dart';
import '../devices/runs/host_tunnels.dart';
import '../devices/runs/peer_flutter_runs.dart';
import '../devices/runs/peer_tunnels.dart';
import '../devices/runs/run_streams.dart';
import '../devices/server_devices.dart';
import '../env/server_env_vault.dart';
import '../files/server_files.dart';
import '../terminals/server_terminals.dart';
import '../git/server_git.dart';
import '../hooks/hook_endpoint_file.dart';
import '../hooks/hook_server.dart';
import '../hooks/hook_spools.dart';
import '../mcp/tools/store_tool_set.dart';
import '../mcp/tools/usage_tool_set.dart';
import '../mcp/tools/webhook_tool_set.dart';
import '../mcp/tools/secret_tool_set.dart';
import '../github/server_github.dart';
import '../github/server_secret_requests.dart';
import '../mcp/tools/inbox_tool_set.dart';
import '../activity/activity_backfill.dart';
import '../activity/server_activity.dart';
import '../attention/daemon_attention.dart';
import '../attention/delivery_watch.dart';
import '../attention/quiet_threshold.dart';
import 'package:karmashala_notifications/attention.dart' show InboxItem;
import '../mcp/tools/server_tool_schemas.dart';
import '../browser/server_browser.dart';
import '../flutter/flutter_sdk_readings.dart' show kSettingsPreferenceKey;
import '../flutter/server_flutter_work.dart';
import '../mcp/tools/browser_tool_set.dart';
import '../mcp/tools/build_tool_set.dart';
import '../mcp/tools/device_tool_set.dart';
import '../mcp/tools/flutter_tool_set.dart';
import '../mcp/daemon_mcp.dart';
import '../mcp_apps/server_mcp_apps.dart';
import '../mcp/mcp_tool_relay.dart';
import '../mcp/tools/instructions_tool_set.dart';
import '../mcp/tools/server_tool_context.dart';
import '../mcp/tools/server_tools.dart';
import '../companion/daemon_worktrees.dart';
import '../automations/daemon_checkout_facts.dart';
import 'package:karmashala_automations/store.dart'
    show AutomationDao, CheckoutRows, PipelineDao;
import 'package:karmashala_automations/pipelines.dart' show PipelineArtifactRef;
import 'package:karmashala_automations/runner.dart' show StepPipelineStarter;
import 'package:karmashala_automations/check_runner.dart'
    show CodeIdentityReader;
import '../domain/uuid.dart';
import '../mcp/tools/checkout_reach.dart';
import '../mcp/tools/project_folders.dart';
import '../mcp/tools/project_tool_set.dart';
import '../mcp/tools/server_verification_runs.dart';
import '../mcp/tools/session_liveness.dart';
import '../mcp/tools/verification_tool_set.dart';
import '../mcp/tools/dev_server_tool_set.dart';
import '../mcp/tools/github_run_tool_set.dart';
import '../mcp/tools/workspace_tool_set.dart';
import '../mcp/tools/session_checkout_tool_set.dart';
import '../mcp/tools/worktree_tool_set.dart';
import '../mcp/tools/decision_tool_set.dart';
import '../mcp/tools/fanout_tool_set.dart';
import '../mcp/tools/inventory_tool_set.dart';
import '../mcp/tools/launch_tool_set.dart';
import '../mcp/tools/notes_todos_tool_set.dart';
import '../mcp/tools/review_thread_tool_set.dart';
import '../mcp/tools/snippet_tool_set.dart';
import '../mcp/tools/session_tool_set.dart';
import '../automations/checks_tool_set.dart';
import 'package:karmashala_host_protocol/protocol.dart'
    show
        AgentHookEvent,
        LifecycleEventKind,
        SessionEndedWithoutCode,
        kProtocolVersion,
        kHostVersion;
import 'package:logging/logging.dart' show Logger;
import '../pty/pty.dart';
import '../pty/pty_platform.dart';
import '../backup/backup_restore.dart' show applyPendingRestore;
import '../backup/server_backups.dart';
import '../server/server_administration.dart';
import '../server/server_storage.dart';
import '../data/conversations_handler.dart';
import '../data/data_service.dart';
import '../data/hosted_run_intents.dart';
import '../server/server_config.dart';
import '../server/server_config_service.dart';
import '../server/server_data_directory.dart';
import '../checkpoints/checkpoint_screenshot_tool_set.dart';
import '../checkpoints/checkpoint_tool_set.dart';
import '../checkpoints/daemon_checkpoints.dart';
import '../sessions/daemon_session_sync.dart';
import '../sessions/session_open_files.dart';
import '../ssh/ssh_domain.dart';
import '../status/daemon_agent_status.dart';
import '../status/daemon_prompt_answers.dart';
import '../transport/sealed_transport.dart';
import '../transport/socket_transport.dart';
import 'package:karmashala_local_ipc/karmashala_local_ipc.dart'
    show settleUnixSockets;
import 'package:karmashala_local_ipc/socket_location.dart';
import 'package:karmashala_host_protocol/host_paths.dart';
import 'host_server.dart';
import 'lifecycle_feed.dart';
import 'session_status_recording.dart';
import 'server_log_file.dart';
import 'tool_image_upkeep.dart';
import 'package:agent_cli/stream.dart'
    show kToolImageFolderName, useToolImageDirectory;
import 'session_store.dart';
import 'surviving_sink.dart';
import '../wsl/wsl_running.dart';

part 'serve_command/serve_startup.dart';

/// The daemon. Started detached — `setsid nohup … &` over SSH, or by the app on
/// Windows — and ignores SIGHUP, so an SSH channel closing is not the end of
/// every session on the machine.
///
/// One server, one way: its data directory is `--data-dir=<dir>`, or
/// [defaultServerDataDirectory] (`~/.karmashala`) — the one folder per user
/// per machine the desktop app opens too. The server owns what is in it: it
/// creates and migrates the store (`<dir>/karmashala.sqlite`, refusing one a
/// newer build migrated), reads `<dir>/server.json` (`ServerConfig`, each
/// field overridden by its flag, changed live with `server.config.set`),
/// finds the agent CLIs on its machine at start, and serves phones by that
/// config — off until something turns it on, and then on loopback unless
/// `companion.bind` says otherwise. [paths], [until] and [agentsFor] are for
/// tests.
///
/// [environment] is where the home (for the default data directory) and the
/// host directory are resolved from. It is never defaulted: without
/// `--data-dir` and [environment] — or without [paths] and [environment] —
/// the call is a programming error ([ArgumentError]), so a test cannot
/// reach the real `~/.karmashala` by leaving something out. Only the
/// executable passes `Platform.environment`.
Future<int> runServe(
  List<String> args, {
  Map<String, String>? environment,
  Duration agentScanDelay = const Duration(seconds: 5),
  IOSink? out,
  IOSink? err,
  HostPaths? paths,
  Future<void>? until,
  ServerAgents Function(DataService data)? agentsFor,
}) async {
  // Everything it says is kept in `<data>/logs/server.log` too.
  final log = ServerLogFile();
  // Nobody may be reading either once the app that started this has quit; a
  // write that fails must cost the line, never the daemon.
  final errSink = FiledSink(SurvivingSink(err ?? stderr), log, channel: 'err');
  // The libraries serve runs log through package:logging, which reaches no
  // sink unless something listens.
  final records = Logger.root.onRecord.listen((record) {
    final error = record.error == null ? '' : ' (${record.error})';
    errSink.writeln(
      'karmashala_host: ${record.level.name.toLowerCase()} '
      '${record.loggerName}: ${record.message}$error',
    );
  });
  try {
    return await _serve(
      args,
      log: log,
      environment: environment,
      agentScanDelay: agentScanDelay,
      sink: FiledSink(SurvivingSink(out ?? stdout), log, channel: 'out'),
      errSink: errSink,
      paths: paths,
      until: until,
      agentsFor: agentsFor,
    );
  } finally {
    await records.cancel();
    await log.close();
  }
}

Future<int> _serve(
  List<String> args, {
  required ServerLogFile log,
  required Map<String, String>? environment,
  required Duration agentScanDelay,
  required IOSink sink,
  required IOSink errSink,
  required HostPaths? paths,
  required Future<void>? until,
  required ServerAgents Function(DataService data)? agentsFor,
}) async {
  final named = dataDirectoryOf(args);
  if (named == null && environment == null) {
    throw ArgumentError(
      'serve: pass --data-dir=<dir> or the environment to find the home in '
      '— the library never falls back to the real home',
    );
  }
  if (paths == null && environment == null) {
    throw ArgumentError(
      'serve: pass the host directory (paths) or the environment to resolve '
      'it from — the library never falls back to the real home',
    );
  }
  final String dataDirectory;
  try {
    dataDirectory =
        named ?? defaultServerDataDirectory(environment: environment!);
  } on StateError catch (error) {
    errSink.writeln('karmashala_host: refusing to serve — ${error.message}');
    return 2;
  }
  log.open(dataDirectory);
  // First, and on disk at once: the file exists whatever happens next.
  sink.writeln('serve $kHostVersion started; data $dataDirectory');
  await log.flush();
  // The config is read, and refused, before anything binds: a server told
  // to bind somewhere it cannot parse must not bind somewhere else.
  final ServerConfigService config;
  try {
    await _ensurePrivateDirectory(dataDirectory);
    config = ServerConfigService(
      dataDirectory: dataDirectory,
      file: await ServerConfig.read(
        dataDirectory,
        log: (message) => errSink.writeln('karmashala_host: $message'),
      ),
      flags: ServerConfig.fromFlags(args),
      hostName: Platform.localHostname,
    );
  } on ServerConfigError catch (error) {
    errSink.writeln('karmashala_host: refusing to serve — $error');
    return 2;
  } on FileSystemException catch (error) {
    errSink.writeln(
      'karmashala_host: refusing to serve — $dataDirectory could not be made '
      'owner-only (${error.message})',
    );
    return 6;
  }
  paths ??= HostPaths.resolve(environment: environment!);
  paths.ensureDirectory();

  // Before the lock: a socket anybody can traverse to is a socket anybody can
  // drive, and there is nothing to authenticate with afterwards.
  final unrestricted = await paths.restrictToCurrentUser();
  if (unrestricted != null) {
    errSink.writeln(
      'karmashala_host: refusing to serve — the socket directory could not be '
      'made owner-only ($unrestricted)',
    );
    return 6;
  }

  // The socket goes where it fits: too long to bind in the host's directory — a
  // long or non-Latin home — and it moves somewhere short and private, proven
  // private before anything binds in it. Nowhere to go is refused in words,
  // not left to the OS's "the length of path exceeds the limit".
  switch (paths.socketLocation) {
    case PreferredSocketLocation():
      break;
    case final FallbackSocketLocation location:
      final refused =
          await prepareFallbackSocketDirectory(location) ??
          await HostPaths(
            Directory(location.directory),
          ).restrictToCurrentUser();
      if (refused != null) {
        errSink.writeln(
          'karmashala_host: refusing to serve — the socket directory could not '
          'be made owner-only ($refused)',
        );
        return 6;
      }
      sink.writeln('karmashala_host socket moved: ${location.reason}');
    case UnplaceableSocket(:final reason):
      errSink.writeln('karmashala_host: refusing to serve — $reason');
      return 6;
  }

  // One host per user per machine: the socket, lock, hook endpoint and
  // MCP credentials are the user's, whatever data directory a server has.
  // The refusal names the other server's data directory, so a second one
  // started beside it says whose socket it met.
  final lock = HostLock.tryAcquire(
    paths.lockPath,
    notePath: paths.holderDataDirectoryPath,
    dataDirectory: dataDirectory,
  );
  if (lock == null) {
    errSink.writeln(
      'karmashala_host: another host is already running for this user '
      '(${HostLock.describeHolder(paths.lockPath, notePath: paths.holderDataDirectoryPath)}); '
      'socket ${paths.socketPath}. One host serves each user on a machine: '
      'stop it (`karmashala_host stop`), or run this one as another user',
    );
    return 3;
  }

  // A socket left by a killed host refuses the bind; we hold the lock, so
  // nothing is listening on it.
  final stale = File(paths.socketPath);
  if (stale.existsSync()) stale.deleteSync();

  final PtyPlatform pty;
  try {
    pty = resolvePtyPlatform();
  } on PtyException catch (e) {
    errSink.writeln('karmashala_host: ${e.message}');
    lock.release();
    return 4;
  }

  // Read before anything binds, so the first client already sees what the last
  // host left — this server's records only: the directory is the user's, and
  // the desktop app's host or another server may have left theirs in it.
  final dataDir = Directory(dataDirectory);
  if (!dataDir.existsSync()) dataDir.createSync(recursive: true);
  // Before any transcript is read: their images are spilled there.
  useToolImageDirectory(p.join(dataDirectory, kToolImageFolderName));
  final store = SessionStore(
    Directory(paths.sessionsDirectory),
    owner: storeOwnerOf(dataDirectory),
  )..ensureDirectory();
  final registry = SessionRegistry(launcher: pty.launcher, store: store);

  // The server's store, which the desktop app opens beside it: the pairings,
  // the host id and the rows whose lifecycle status this daemon alone
  // writes. A server with no store has nothing to pair into and no rows to
  // launch from: it is refused rather than half there.
  final database = _openStore(dataDirectory, errSink);
  if (database == null) {
    errSink.writeln(
      'karmashala_host: refusing to serve without a store — the line above '
      'says why',
    );
    lock.release();
    return 7;
  }
  final settings = config.settings;
  // What each hosted agent is doing, from the hooks and screens this host
  // holds, and the answers to what they ask.
  late final HostServer server;
  // Filled in below: a row whose agent runs on an SSH box is run here too
  // (slice 5d), through the server's link to the box.
  RemoteSessions? boxSessions;
  final status = DaemonAgentStatus(
    registry: registry,
    database: database,
    publish: (sessionId, body) =>
        server.lifecycle.publishAgentStatus(sessionId, body),
    // An agent on an SSH box is read off the server's copy of its screen.
    remoteScreens: () => boxSessions?.sessions ?? const [],
  );
  // Every client's notes, todos, preferences, workspace and sessions: the
  // desktop app reads and writes them here, a phone's new project is written
  // here, and every row this server writes itself is told through it. The
  // lifecycle status of a session it runs is its own to record. Whether it
  // runs is the answer `session_end` reads too: the registry keeps an ended
  // process a while, and that is no agent running.
  final data = DataService(database, runsSession: status.holds)
    ..ensureEnvironment(localHostEnvironment(DateTime.now().toUtc()));
  // The model each session's agent last said it runs: what every client
  // and every agent tool shows, never a setting.
  final activeModels = SessionActiveModels(
    announce: (change) => data.announce([change]),
  );
  data.greeters.add(activeModels.greeting);
  // The agents' registry: the shipped agents plus the ACP agents a person
  // added, recomposed as those rows change (ACP design, C2).
  final agentRegistry = AgentRegistryHolder.composed(data.acpAgents)
    ..follow(data);
  // The launch path asks this, so a session can start with an agent added
  // a moment ago; the automations and the companion still hold the shipped
  // registry.
  final liveAgents = DaemonAgents.live(() => agentRegistry.current);
  final prompts = DaemonPromptAnswers(
    status: status,
    database: database,
    onDecision: (decision) => data.announce([DecisionRecorded(decision)]),
  );
  // SSH, reached by the server itself (slice 3a): its pool over the saved
  // hosts, keys read on this machine, and prompts put to the desktop
  // clients — and the Karmashala host on each SSH box (slice 5d): deployed,
  // linked, its sessions started and relayed from here.
  final ssh = ServerSshDomain(
    data: data,
    database: database,
    dataDirectory: dataDirectory,
    log: (message) => errSink.writeln('karmashala_host: $message'),
    // A probe's server (the app started with KARMASHALA_PROBE=1) keeps off
    // every box's host: the owner's sessions are there (PROJECT.md §23).
    probe: (environment ?? Platform.environment)['KARMASHALA_PROBE'] == '1',
  )..attach();
  boxSessions = ssh.remote;
  // A machine's files for every client (slice 3c): the file pane, the
  // editor's reads and saves, Quick Open's index and the watches, over the
  // same SSH pool.
  // Asked before anything here reads WSL on its own: none of it starts a
  // distribution somebody stopped.
  final wsl = WslRunning();
  final files = ServerFiles(
    data: data,
    wsl: wsl,
    remoteSpace: ssh.fileSpaceFor,
    defaultDirectoryOf: ssh.defaultDirectoryOf,
    uploadsDirectory: p.join(dataDirectory, 'uploads'),
  )..attach();
  // What agents show in their threads: each revision kept here, each source
  // watched on its own host, every change told to every client.
  final artifacts = ServerArtifacts.over(
    database: database,
    directory: p.join(dataDirectory, 'artifacts'),
    spaceFor: files.spaceFor,
    tell: data.announce,
    isRemote: (id) => files.spaceFor(id) is SftpFileSpace,
    mayLook: files.mayLook,
  )..start();
  data.artifactsWork = artifacts;
  // The variables every terminal this server starts is given (slice 5a):
  // in its own data folder, write-only to every client.
  final envVault = ServerEnvVault(
    dataDirectory: dataDirectory,
    tell: data.announce,
  );
  data
    ..envVault = envVault
    ..greeters.add(envVault.greeting);
  // The app stores, read with credentials only this server holds.
  // A probe may read its stores from a fixture file, never the network.
  final storeFixture = probeStoreFixture(environment ?? Platform.environment);
  final storeDesk = ServerStoreDesk(
    dataDirectory: dataDirectory,
    tell: data.announce,
    log: (message) => errSink.writeln('karmashala_host: $message'),
    appleClient: storeFixture == null
        ? null
        : (_) => FixtureStoreClient(StoreKind.appStore, storeFixture),
    playClient: storeFixture == null
        ? null
        : (_) => FixtureStoreClient(StoreKind.googlePlay, storeFixture),
  );
  if (storeFixture != null) {
    errSink.writeln(
      'karmashala_host: probe: the stores are read from a fixture file',
    );
  }
  data
    ..storeWork = storeDesk
    ..greeters.add(storeDesk.greeting);
  // Usage, accounts, detection and the CLI import: the work done for the
  // agents on this machine, whichever client asks, and on its own.
  final hostEnvironment = environment ?? Platform.environment;
  // GitHub straight to its API: a token saved in Settings, then this
  // environment's, then gh's login — gh on this machine first, then in WSL,
  // where a Windows machine's gh often lives.
  final github = ServerGithub(
    dataDirectory: dataDirectory,
    environment: hostEnvironment,
    gh:
        hostEnvironment[kAgentWorkVariable] == 'off' ||
            hostEnvironment[kGithubGhVariable] == 'off'
        ? null
        : GhCommandLogin(() {
            final environments = ExecutionEnvironmentDao(database).getAll();
            return [
              for (final kind in [
                Platform.isWindows
                    ? EnvironmentKind.windowsNative
                    : EnvironmentKind.localPosix,
                if (Platform.isWindows) EnvironmentKind.wsl,
              ])
                for (final place in environments)
                  if (place.kind == kind) ssh.runners.forEnvironment(place),
            ];
          }),
  );
  final secretRequests = ServerSecretRequests(
    dataDirectory: dataDirectory,
    tell: data.announce,
  );
  data
    ..githubWork = github
    ..secretWork = secretRequests
    ..greeters.add(secretRequests.greeting);
  // Every local and WSL terminal (slice 5a): built here on this machine's OS
  // with the vault above, run in the registry, attached to by id.
  final terminals = ServerTerminals(
    registry: registry,
    environments: () => data.environments,
    tell: data.announce,
    overlay: envVault.overlay,
    hostEnvironment: hostEnvironment,
    remote: ssh.remote,
    boxShell: ssh.openShell,
  );
  data.terminalWork = terminals;
  // Each agent started on this Windows machine gets a TEMP of its own and is
  // tied to this server's life; those a killed server left are ended first.
  final acpTemp = AcpTempFolders.forDataDirectory(dataDirectory);
  final acpGuard = AcpProcessGuard(
    registryFile: p.join(dataDirectory, 'acp_processes.json'),
  );
  final reapedAgents = acpGuard.reapStale();
  if (reapedAgents.isNotEmpty) {
    sink.writeln(
      'acp: ended ${reapedAgents.length} agent process(es) a previous '
      'server left running: ${reapedAgents.join(', ')}',
    );
  }
  // An ACP agent says its version over the protocol: detection asks each one
  // it finds, in that agent's own environment.
  final acpVersions = AcpVersionProbe(
    runnerFor: ssh.runners.forEnvironment,
    tempFolders: acpTemp,
    processGuard: acpGuard,
    cache: AcpVersionCache(file: p.join(dataDirectory, 'acp_versions.json')),
    log: sink.writeln,
  );
  // Logging in to an ACP agent: a short-lived connection for its methods and
  // `authenticate`, a terminal tab for a login it runs itself, and the
  // method remembered for its next start.
  final acpAuth = ServerAcpAuth(
    installations: () => data.installations,
    environments: () => data.environments,
    registry: () => agentRegistry.current,
    choices: AcpAuthChoiceDao(database),
    spawn: (environment, request) => startAcpProcess(
      acpGuard.guarding(ssh.runners.forEnvironment(environment).start),
      request,
      temp: acpTemp.forEnvironment(environment),
    ),
    vault: envVault.overlay,
    openTerminal: (login) {
      final paneId = 'acp-login-${newUuid()}';
      final opened = terminals.open(
        TerminalOpen(
          paneId: paneId,
          environmentId: login.environment.id,
          agentLaunch: AgentPaneLaunch(
            agentId: login.agentId,
            executable: login.executable,
            arguments: login.arguments,
            environment: login.variables,
            workingDirectory: login.directory,
            wslDistribution: login.environment.kind == EnvironmentKind.wsl
                ? login.environment.wslDistribution
                : null,
            title: login.title,
          ),
          columns: 120,
          rows: 40,
        ),
      );
      final shown = data.tellIntent(
        OpenTerminalTab(paneId: paneId, title: opened.title),
      );
      return shown ? terminals.whenEnded(opened.sessionId) : null;
    },
    openLink: openInThisMachinesBrowser,
    tell: (progress) => data.announce([progress]),
  );
  final agentWork = ServerAgentWork(
    data: data,
    acpAuth: acpAuth,
    mayReach: wsl.mayReach,
    mayRead: wsl.mayRead,
    runners: ssh.runners,
    acpVersion: acpVersions.read,
    hostEnvironment: hostEnvironment,
    // `off`: work only when asked — no usage schedule, no start-up check. For
    // a test's server: its temporary HOME holds no credentials, and its
    // schedule would reach for this machine's Keychain whatever HOME says.
    onItsOwn: hostEnvironment[kAgentWorkVariable] != 'off',
    registry: agentRegistry.current,
    // Detection probes the agents added since, not the ones at start.
    registryHolder: agentRegistry,
  )..attach();
  // A container just made has its agents found as soon as it answers.
  ssh.detectAgents = (environmentId) =>
      agentWork.detection.detect(environmentId: environmentId);
  final companion = DaemonCompanion(
    database: database,
    data: data,
    usageService: agentWork.usage.service,
    registry: registry,
    hostName: settings.name,
    dataDirectory: dataDirectory,
    lanPort: settings.companionPort,
    lanAddress: settings.bind,
    config: settings.companion,
    localRelayEnabled: settings.localRelay,
    localRelayPort: settings.localRelayPort,
    prompts: prompts,
    onLog: (message) => errSink.writeln('karmashala_host: $message'),
  );
  // Session status and attention (slice 5c): every watched session's status
  // — the agents this server runs from its own reading, the rest from hooks
  // and transcripts — what needs a person, and the inbox; decided here and
  // told to every client, a desktop open or not. Phones hear it too.
  final transcripts = TranscriptStores.over(database, wsl: wsl);
  final attention = DaemonAttention(
    database: database,
    data: data,
    agentStatus: status,
    transcripts: transcripts.allRunning,
    mayRead: wsl.mayRead,
    onNewItems: companion.attentionFiled,
    onApprovalRequested: companion.approvalRequested,
    onStatusMoved: companion.sessionsMoved,
    log: (message) => errSink.writeln('karmashala_host: $message'),
    quietAfter: QuietThreshold(
      readSettings: () => database.readMetadata('settings.v1'),
      now: () => DateTime.now().toUtc(),
      overrideSeconds: hostEnvironment[kQuietAfterVariable],
    ).call,
  );
  data.attentionWork = attention.attention;
  companion
    ..statusOf = attention.status.reportForOpenId
    ..lastEvidenceOf = attention.status.evidenceAtForOpenId
    ..attentionOf = attention.attentionOf
    ..usageLimitOf = attention.usageLimitOf
    // A phone reads a session's transcript from its agent's own record.
    ..recordIndex = transcripts.all;

  // Agents' tools: the server runs every one that needs no desktop UI
  // itself (slice 2b); the rest are forwarded to the app.
  final tools = ServerToolContext(
    registry: agentRegistry,
    database: database,
    data: data,
    dataDirectory: dataDirectory,
    log: (message) => errSink.writeln('karmashala_host: $message'),
  )..activeModels = activeModels;
  final reach = CheckoutReach(
    database,
    runners: ssh.runners,
    github: github.client,
    wsl: wsl,
  );
  // Which code a checkout holds — read where its files are — so a check or
  // a verification is tied to the code it ran on.
  final identities = CodeIdentityReader(reach.ask);
  // A project an agent adds imports the CLI history of its new checkouts.
  final folders = ProjectFolders(
    tools,
    reach,
    onRecorded: agentWork.imports.checkoutsRecorded,
    botFolder: botFolderFor(environment ?? Platform.environment, dataDirectory),
  );
  final liveness = SessionLiveness(status.holds);
  final worktrees = daemonWorktrees(
    database: database,
    registry: registry,
    facts: DaemonCheckoutFacts(CheckoutRows(database)),
    newId: newUuid,
    record: data.recordWorktreeSetup,
    environmentOf: reach.environmentOf,
    runners: ssh.runners,
    // A box's setup command runs as a session of the box's host (slice 5d).
    remote: ssh.remote,
  );
  // The browser, Flutter runs and builds (slice 3d): a Chrome on this
  // machine, and commands run as sessions this server hosts, any client
  // attaches to — with every client closed as much as with one open.
  final browser = ServerBrowser(
    database: database,
    dataDirectory: dataDirectory,
    tell: data.announce,
    hostEnvironment: hostEnvironment,
  );
  data.browserWork = browser;
  // The devices on this machine (slice 4a): one claims registry — agents'
  // device tools, flutter run and a pane here answer to it, and every client
  // hears who holds what — and the adb every one of them resolves the same way.
  final deviceClaims = ServerDeviceClaims(
    database: database,
    tell: data.announce,
  )..start();
  data
    ..watchers.add(deviceClaims.watch)
    ..greeters.add(deviceClaims.greeting);
  final devices = ServerDevices(
    database: database,
    claims: deviceClaims,
    runners: ssh.runners,
    log: (message) => errSink.writeln('karmashala_host: $message'),
  );
  // The machines whose devices this one uses (docs/design/remote-devices.md):
  // each dialled the way a desktop dials its server and kept up in the
  // background; their devices are listed and driven under `<peer>/` ids.
  final devicePeerStore = DevicePeerStore(
    p.join(dataDirectory, kDevicePeersFileName),
  );
  final devicePeers = DevicePeers(
    store: devicePeerStore,
    connect: dialPeerWith(
      DesktopServerDialer(
        store: devicePeerStore,
        onLog: (message) => errSink.writeln('karmashala_host: peer $message'),
      ),
    ),
    log: (message) => errSink.writeln('karmashala_host: $message'),
  )..start();
  data.devicePeersWork = devicePeers;
  final flutter = ServerFlutterWork(
    claims: deviceClaims,
    androidSdkRoot: devices.androidSdkRoot,
    registry: registry,
    database: database,
    tell: data.announce,
    dataDirectory: dataDirectory,
    hostEnvironment: hostEnvironment,
    runners: ssh.runners,
    log: (message) => errSink.writeln('karmashala_host: $message'),
    // Runs and builds on an SSH box are sessions of its host (slice 5d).
    remote: ssh.remote,
  );
  // Live screens (remote devices P2): this machine's devices' pictures,
  // and a peer's relayed under its `<peer>/` ids.
  final deviceScreens = DeviceScreens(
    start: ServerLiveScreens.of(
      devices,
      scrcpyServer: scrcpyServerPath(
        environment: environment ?? Platform.environment,
      ),
    ).start,
    peer: devicePeers.link,
    log: (message) => errSink.writeln('karmashala_host: $message'),
  );
  // Flutter runs on a paired machine (remote devices P3): a `<peer>/`
  // device, app or pane id is run and driven there, from the checkout's
  // copy in that machine's mirror.
  // A remote app's VM service is answered as a listener here that tunnels
  // to it, so DevTools, an IDE or marionette on this machine can reach it.
  final peerTunnels = PeerTunnels(
    link: devicePeers.link,
    log: (message) => errSink.writeln('karmashala_host: $message'),
  );
  flutter.peers = PeerFlutterRuns(
    link: devicePeers.link,
    links: () => [
      for (final peer in devicePeers.peers) ?devicePeers.link(peer.id),
    ],
    sync: ServerPeerCheckoutSync.overPeers(
      devicePeers,
      log: (message) => errSink.writeln('karmashala_host: $message'),
    ),
  )..tunnels = peerTunnels;
  final hostMirrors = HostMirrors(dataDirectory: dataDirectory);
  // And the runs this machine hosts for a peer holding `device_runs`, with
  // the flutter_* tools as they run here alone, so nothing chains.
  final hostRuns = ServerHostRunsWork(
    dataDirectory: dataDirectory,
    flutter: LoopHostRunsFlutter(
      loop: flutter.loop,
      tools: FlutterToolSet(
        apps: flutter.apps,
        loop: flutter.loop,
        rows: CheckoutRows(database),
        configurations: flutter.configurations,
      ),
    ),
    sync: (request, device) => switch (request) {
      final HostRunsSyncBegin r => hostMirrors.begin(device, r),
      final HostRunsSyncChunk r => hostMirrors.chunk(device, r),
      final HostRunsSyncCommit r => hostMirrors.commit(device, r),
      _ => throw DataRefused.invalid('${request.kind} is not a sync'),
    },
  );
  // Its tunnels to the VM services of the apps those runs attached to,
  // over this machine's loopback only.
  final hostTunnels = HostTunnels(target: hostRuns.vmServiceOf);
  hostRuns.tunnels = hostTunnels;
  data
    ..flutterWork = flutter
    ..hostRunsWork = hostRuns
    // This machine's devices, for another machine's server paired with
    // `device_host` and for the app here (docs/design/remote-devices.md).
    ..hostDevicesWork = ServerHostDevicesWork(
      tools: DeviceToolSet(devices, peers: devicePeers),
      localTools: DeviceToolSet(devices),
      hostName: Platform.localHostname,
      os: Platform.operatingSystem,
      version: kHostVersion,
      protocol: kProtocolVersion,
      screens: deviceScreens,
    )
    // An app's console and a run's output, a peer's relayed under its
    // `<peer>/` ids.
    ..streamSources[kFlutterLogsStream] = PeerRelayedSource(
      local: flutter.logs,
      source: kFlutterLogsStream,
      peer: devicePeers.link,
    )
    ..streamSources[kRunOutputStream] = RunOutputSource(
      outputOf: flutter.loop.outputBytesOf,
      peer: devicePeers.link,
    )
    ..streamSources[kTunnelBytesStream] = hostTunnels.source
    ..streamSources[kDeviceScreenStream] = deviceScreens;
  // Each run started is shown in the window a person last used (slice 5b).
  HostedRunIntents(data).attach();
  // A phone on this machine announcing a Flutter app is attached while the
  // apps are being looked at — with no client on this machine at all.
  final appDiscovery = DeviceAppDiscovery(
    adb: devices.adb,
    offer: ({required hostUri, required serial}) async {
      try {
        await flutter.apps.attach(hostUri.toString(), deviceSerial: serial);
      } on FlutterAppException {
        // Nothing answered there; the registry says why.
      }
    },
    log: (message) => errSink.writeln('karmashala_host: $message'),
  );
  flutter.apps.onLooked = () => unawaited(appDiscovery.looked());
  final checkoutRows = CheckoutRows(database);
  // Where an agent's settings are for a folder Karmashala made: the folder's
  // machine, with this one and Windows beside it, which a WSL home is reached
  // through.
  final scratchTrust = AgentFolderTrust(
    log: (message) => errSink.writeln('karmashala_host: $message'),
    registry: () => agentRegistry.current,
    storeHome: (environmentId, agentId) async {
      final environments = [
        for (final e in data.environments)
          if (e.id == environmentId ||
              e.kind == EnvironmentKind.windowsNative ||
              e.kind == EnvironmentKind.localPosix)
            e,
      ];
      final stores = await CliStoreLocator(
        runnerFor: (id) => const CommandRunnerFactory().forEnvironment(
          checkoutRows.environment(id) ??
              localHostEnvironment(DateTime.now().toUtc()),
        ),
        installations: data.installations,
        environment: hostEnvironment,
      ).locate(environments);
      return stores
          .where((s) => s.environmentId == environmentId)
          .firstOrNull
          ?.homeFor(agentId);
    },
  );
  // Only folders Karmashala made (a scratch folder, a new session's worktree)
  // and, through [projectTrust], registered projects while that setting is on.
  Future<bool> trustMadeFolder(
    AgentInstallation installation,
    EnvironmentPath folder,
  ) async {
    final where = data.environments
        .where((e) => e.id == folder.environmentId)
        .firstOrNull;
    if (where == null) return false;
    try {
      return await scratchTrust.trust(
        agentId: installation.agentId,
        folder: folder,
        windowsAgent: where.kind == EnvironmentKind.windowsNative,
      );
    } on Object catch (error) {
      errSink.writeln(
        'karmashala_host: ${folder.path} could not be marked trusted for '
        '${installation.agentId}: $error',
      );
      return false;
    }
  }

  final projectTrust = RegisteredProjectTrust(
    database,
    trust: trustMadeFolder,
    log: (message) => errSink.writeln('karmashala_host: $message'),
  );
  // Every launcher below — a person's, a phone's, an automation's — trusts alike.
  final launcherTrust = LauncherTrust(
    createdWorktree: trustMadeFolder,
    registeredProject: projectTrust.trustForNewConversation,
  );

  // Which sessions the person let operate Karmashala: read per call, so
  // a grant given a moment ago counts on the next tool call.
  final grantRows = SessionDao(database);
  final grantCheckpoints = CheckpointDao(database);
  final slotWaits = SlotWaits();
  data.cancelSlotWait = slotWaits.cancel;
  final worktreeTools = WorktreeToolSet(
    tools,
    reach: reach,
    folders: folders,
    worktrees: worktrees,
    liveness: liveness,
    slotWaits: slotWaits,
  );
  final grantRepositories = RepositoryDao(database);
  final mentionGrants = SessionMentionGrants(database);
  final mcpTools = McpToolRelay(
    operatorGranted: (sessionId) =>
        grantRows.getById(sessionId)?.operatorGranted ?? false,
    checkpointOwner: (id) => grantCheckpoints.getById(id)?.sessionId,
    // A person's @ask: lets one session_send past the gate: read per call.
    mentionGranted: mentionGrants.allows,
    toolAccess: McpToolAccessLookup(
      policy: () =>
          McpToolAccessPolicy.parse(database.readMetadata(kAgentToolAccessKey)),
      projectOf: (sessionId) => switch (grantRows.getById(sessionId)) {
        final row? => grantRepositories.getById(row.repositoryId)?.projectId,
        null => null,
      },
      parentOf: (sessionId) => grantRows.getById(sessionId)?.parentSessionId,
      sessionsIn: (repositoryId) => sessionsRecordedIn(database, repositoryId),
    ),
    tools: ServerTools([
      const InstructionsToolSet(),
      InventoryToolSet(
        tools,
        isLive: prompts.status.holds,
        activityOf: (id) => status.statusOf(id)?.report.status,
        quietSinceOf: (id) => attention.status.reportForOpenId(id)?.quietSince,
        slotWaits: slotWaits,
      ),
      NotesTodosToolSet(tools),
      DecisionToolSet(tools),
      ReviewThreadToolSet(
        tools,
        anchors: LocalReviewAnchors(database, reach: reach),
      ),
      SnippetToolSet(tools),
      FanOutToolSet(tools),
      WorkspaceToolSet(
        tools,
        reach: reach,
        folders: folders,
        worktreesOf: worktrees.list,
        liveness: liveness,
      ),
      GitHubRunToolSet(tools, reach: reach),
      SecretToolSet(secretRequests),
      ProjectToolSet(tools, reach: reach, folders: folders),
      worktreeTools,
      // An agent attaches the checkouts its session spans — any of them,
      // when the session has no project of its own.
      SessionCheckoutToolSet(tools, worktrees: worktreeTools),
      VerificationToolSet(
        ServerVerificationRuns(
          tools,
          browser: browser,
          devices: devices,
          identities: identities,
        ),
      ),
    ]),
  );
  server =
      HostServer(
          registry: registry,
          ptyLibrary: pty.library,
          companion: companion,
          build: hostBuildOf(Platform.resolvedExecutable),
        )
        ..prompts = prompts
        // A client attached to a box's session is relayed its frames (5d).
        ..boxes = ssh.relay;
  // A desktop client on another machine, over the companion's sealed
  // channel (slice 5e), is one more connection with its pairing's grants.
  final hostServer = server;
  companion.onHostLink = (link) {
    final connection = SealedHostConnection(link);
    unawaited(hostServer.serveConnection(connection, trust: connection.trust));
  };
  server.lifecycle.statusSnapshot = status.snapshot;
  // Every turn's before and after checkpoints, taken here (slice 2b): off the
  // status of a session this server runs, and off the hooks of any other
  // row on this machine. A tool is held until its turn's checkpoint exists.
  final checkpoints = DaemonCheckpoints(
    database: database,
    data: data,
    heldHere: status.runsHere,
    ownsConversation: status.ownsConversation,
    mayReach: wsl.mayReach,
    log: (message) => errSink.writeln('karmashala_host: $message'),
  );
  data.checkpointWork = checkpoints.handle;
  checkpoints.start(status.changes);
  mcpTools.tools.add(CheckpointToolSet(checkpoints));
  // Pictures filed against a checkpoint, and two of them compared.
  final screenshotDirectory = p.join(dataDirectory, 'checkpoint-screenshots');
  mcpTools.tools.add(
    CheckpointScreenshotToolSet(
      checkpoints: checkpoints,
      screenshots: CheckpointScreenshotDao(database),
      browser: browser,
      devices: devices,
      directory: screenshotDirectory,
    ),
  );
  // What an agent shows in its thread, after the checkpoint families as
  // serverToolSchemas lists them.
  mcpTools.tools.add(ArtifactToolSet(artifacts, database: database));
  mcpTools.tools.add(VisualizeToolSet(artifacts.visuals, database: database));
  // Folders of checkpoints dropped without their files, by any path.
  unawaited(
    sweepCheckpointScreenshotFolders(
      screenshotDirectory,
      CheckpointDao(database).exists,
    ),
  );
  status.start();
  attention.start();
  // What a read of the stores found changed is filed, one item per app;
  // opening the app there sees its items here. Then the stores are read on
  // their own, window or no window.
  storeDesk
    ..onChanges = (found) {
      for (final changes in found) {
        attention.attention.raise(storeChangesInboxItem(changes));
      }
    }
    ..onSeen = (appKeys) {
      attention.attention.viewedElsewhere(storeInboxOpenIds(appKeys));
    }
    ..startSchedule();
  final recording = SessionStatusRecording(
    server.lifecycle,
    database,
    clock: () => DateTime.now().toUtc(),
    onWritten: (sessionId) => data.announceSessions([sessionId]),
    // An agent spoken to over ACP runs inside this server: a row of one left
    // `running` by the server before this one ended with it.
    resolveUnknown: sessionEndsWithServer(
      rows: checkoutRows,
      agents: liveAgents,
    ),
  )..start();
  // A row in a terminal window nobody here sees runs and ends by its hooks.
  attention.onReport = (hook, report) =>
      recording.hookReported(hook.sessionHeader, report);
  // A box's sessions start and exit as its host says (slice 5d).
  ssh.onBoxLifecycle = recording.applyRemote;
  // The timeline's history: what the server sees, written off the turn.
  final activity = ServerActivity.start(
    data: data,
    statuses: attention.status.statusChanges,
    lifecycle: recording.changes,
    settings: () => database.readMetadata(kLaunchSettingsKey),
    log: (message) => errSink.writeln('karmashala_host: $message'),
  );
  final companionServing = await _startCompanion(
    companion,
    server.lifecycle,
    errSink,
  );
  // Title sync, attribution and adoption: the server's, over its own store
  // and this machine's agent stores, over the panes of its own terminals.
  final sessionSync = DaemonSessionSync(
    database: database,
    data: data,
    registry: registry,
    // The panes are the server's own terminals (slice 5c), read off its own
    // screens; no client reports them.
    panes: terminals,
    openFiles: sessionOpenFilesOnThisMachine(),
    wsl: wsl,
    savedReadings: savedReadingsFile(dataDirectory),
    log: (message) => errSink.writeln('karmashala_host: $message'),
  );
  terminals.onPanesChanged = sessionSync.panesChanged;
  // A hook an agent on an SSH box fired, relayed by the box's host: its
  // status and what it needs of a person, as this machine's own.
  ssh.onBoxHook = (hook) {
    status.hook(hook);
    attention.hook(hook);
    sessionSync.hook(hook);
    server.lifecycle.relayHook(hook);
  };
  sessionSync.start();
  // Git, worktrees, their cleanup and GitHub for every client (slice 3b); a
  // turn ending tells them where to read again.
  final git = ServerGit(
    database: database,
    data: data,
    // Git for the clients runs wherever a checkout lives: this machine, WSL
    // from Windows, and an SSH box over the server's own connection.
    reach: reach,
    worktrees: worktrees,
    // A project added or rescanned by a client imports the CLI history of
    // its new checkouts, as an agent's does.
    folders: folders,
    hostsSession: status.holds,
    livePaneDirectories: () => [
      for (final pane in sessionSync.panes.all)
        if (pane.live) ?pane.workingDirectory,
    ],
    onItsOwn: hostEnvironment[kWorktreeCleanupVariable] != 'off',
    log: (message) => errSink.writeln('karmashala_host: $message'),
  )..attach();
  checkpoints.recorder.onTurnEnded = git.turnEnded;
  // Every live session's delivery, read here (slice 5c): the pull request
  // and its checks, on the server's own two-minute poll and when a turn ends
  // in a checkout — news filed, readings told to every window, a phone's
  // stage answered. Off for a test's server.
  final delivery = DeliveryWatch(
    database: database,
    git: git.handle,
    mayReach: reach.mayReach,
    tell: data.announce,
    news: attention.attention.deliveryRead,
    lookingAt: () => attention.attention.lookingAt,
    runs: attention.runs,
    working: (id) =>
        prompts.status.statusOf(id)?.report.status ==
        AgentActivityStatus.working,
    log: (message) => errSink.writeln('karmashala_host: $message'),
  );
  data
    ..addChangeListener(delivery.changed)
    ..greeters.add(delivery.greeting);
  companion.deliveryStageOf = delivery.stageOf;
  if (hostEnvironment[kDeliveryPollVariable] != 'off' &&
      hostEnvironment[kAgentWorkVariable] != 'off') {
    delivery.start();
  }
  final hookServer = await _openHookServer(
    paths,
    // The status first, so a watcher hears the status a hook moved no later
    // than the hook itself; then what the server does with it itself.
    (hook) {
      // The checkpoint first: it files the prompt and paths before the
      // status moves; the hook server awaits its hold.
      final held = checkpoints.hook(hook);
      status.hook(hook);
      attention.hook(hook);
      sessionSync.hook(hook);
      server.lifecycle.relayHook(hook);
      return held;
    },
    errSink,
  );
  // The WSL agents' hook spools, drained here (slice 5a): a WSL agent cannot
  // reach this server's loopback endpoint, so its hook script writes a file.
  // Never held — its tool has already run. Only the real server drains them
  // (a Windows one, in its own default data folder): a probe's or a test's
  // would take the owner's payloads.
  final spools =
      Platform.isWindows &&
          named == null &&
          hostEnvironment[kAgentWorkVariable] != 'off' &&
          hostEnvironment[kHookSpoolsVariable] != 'off'
      ? (HookSpools(
          sources: _wslSpoolSources(database, wsl),
          wsl: wsl,
          onHook: (hook) {
            checkpoints.spooled(hook);
            status.hook(hook);
            attention.hook(hook);
            sessionSync.hook(hook);
            server.lifecycle.relayHook(hook);
          },
        )..start())
      : null;
  final mcp = await _openMcp(
    paths,
    dataDirectory,
    mcpTools,
    database,
    settings.mcpPort,
    errSink,
  );
  terminals.serverPorts = () => {
    ?companion.port: 'Paired devices (LAN)',
    ?companion.localRelayStatus.boundPort: 'Local relay',
    if (mcp != null) mcp.endpoint.port: 'MCP endpoint',
  };
  // Every agent this server starts — a person's, a phone's, an automation's
  // — is one of its own terminals, under the session's own id, so
  // `terminal_list` and the windows see it (slice 5b).
  Future<void> openAgent(AgentPaneLaunch launch, int columns, int rows) async {
    await terminals.openAnywhere(
      TerminalOpen(
        paneId: 'session-${launch.sessionId}',
        agentLaunch: launch,
        columns: columns,
        rows: rows,
      ),
    );
  }

  // A phone starts and resumes sessions here with no app, once a launched
  // agent can be handed its tools.
  // Concurrency limits: every session launch passes one server-owned queue.
  final launchGate = SessionLaunchGate(
    limits: () => launchLimitsIn(database.readMetadata(kLaunchSettingsKey)),
    occupants: () => liveSlotHolders(
      sessions: SessionDao(database),
      rows: checkoutRows,
      holds: status.holds,
      activityOf: (id) => status.statusOf(id)?.report.status,
    ),
    clock: const SystemClock(),
    readQueue: () => database.readMetadata(kLaunchQueueKey),
    writeQueue: (json) => database.writeMetadata(kLaunchQueueKey, json),
    fiveHourPercent: (key) => fiveHourPercentOf(agentWork.usage.states(), key),
    names: launchScopeNames(database, checkoutRows),
    log: (message) => errSink.writeln('karmashala_host: $message'),
  );
  final awaitedLaunches = AwaitedLaunches(launchGate);
  slotWaits.gate = launchGate;
  companion.serveSessions(
    mcp: SessionMcpAccessPoint(
      mcp: mcp,
      configDirectory: p.join(dataDirectory, 'mcp'),
    ),
    openAgent: openAgent,
  );
  // A desktop's model pick moves the agent this server runs, as a phone's does.
  data.sessionModels = companion.modelSwitcher;
  // A phone's start is a person's; it waits in line, at the front of it.
  companion.launcher?.admit = awaitedLaunches.admitAt(
    LaunchPriority.interactive,
  );
  launcherTrust.applyTo(companion.launcher);
  // An agent whose adapter speaks ACP runs in a runtime of the server's, not
  // a PTY: its conversation is `session_messages`, its status its own word.
  final sessionMessages = SessionMessageDao(database);
  final acpHost = ServerAcpHost(
    agentStatus: status,
    checkpoints: checkpoints,
    data: data,
    titles: AcpTitles(sessionSync.rows),
    log: (message) => errSink.writeln('karmashala_host: $message'),
  )..activeModels = activeModels;
  // What an agent names in its own answer — Codex's `$visualize` marker — is
  // shown as an artifact of its session; one refused is said in the chat.
  final artifactMarkers = ServerArtifactMarkers(
    artifacts,
    database: database,
    notice: (sessionId, message) =>
        data.announce([SessionNoticed(sessionId: sessionId, message: message)]),
  );
  acpHost
    ..agentSaid = ((sessionId, agentId, text) =>
        unawaited(artifactMarkers.see(sessionId, agentId, text)))
    ..displayOf = artifactMarkers.displayOf;
  final sessionUsage = SessionUsageDao(database);
  final acpRuntimes = AcpRuntimes(
    messages: sessionMessages,
    usage: sessionUsage,
    host: acpHost,
    openLink: openInThisMachinesBrowser,
    runnerFor: (environment) => const CommandRunnerFactory().forEnvironment(
      environment ?? localHostEnvironment(DateTime.now().toUtc()),
    ),
    checkoutsOf: sessionCheckoutsIn(database),
    tempFolders: acpTemp,
    processGuard: acpGuard,
  );
  // The automations' "Run a pipeline" step, given the pipelines once built.
  final stepPipelines = ServerStepPipelines();
  final automations = await _startAutomations(
    stepPipelines: stepPipelines,
    database: database,
    data: data,
    recording: recording,
    registry: registry,
    server: server,
    mcp: mcp,
    mcpTools: mcpTools,
    dataDirectory: dataDirectory,
    errSink: errSink,
    agentStatus: status,
    remote: ssh.runners,
    usage: ServiceResumeUsage(
      agentWork.usage.service,
      environments: () => data.environments,
    ),
    // A usage limit is filed in the server's inbox, and what was done about
    // it told to every window (slice 5c).
    raise: (item) {
      attention.attention.raise(item);
      activity.inboxRaised(item);
    },
    noticeUsageLimit: (notice) => data.announce([UsageLimitNoticed(notice)]),
    openAgent: openAgent,
    // Automations and resumes fire on an SSH box it reaches (slice 5d).
    reachesBox: ssh.remote.reaches,
    // A resume of an ACP session that ended starts it again over ACP.
    acpRuntimes: acpRuntimes.start,
    acpAuth: acpAuth.startAuth,
    // GitHub automations poll through the server's GitHub access.
    githubSweepEvery:
        hostEnvironment[kGithubPollVariable] != 'off' &&
            hostEnvironment[kAgentWorkVariable] != 'off'
        ? kGithubSweepEvery
        : null,
    githubClient: github.client,
    worktrees: worktrees,
    identities: identities,
  );
  // Automations, webhooks and scheduled resumes are background work.
  automations?.agentLauncher.admit = awaitedLaunches.admitAt(
    LaunchPriority.background,
  );
  launcherTrust.applyTo(automations?.agentLauncher);
  // Webhooks reach this server through the relay it pairs through.
  final webhooks = await _startWebhooks(
    database: database,
    data: data,
    automations: automations,
    relay: () => companionServing ? companion.hostedRelay : null,
    dataDirectory: dataDirectory,
    errSink: errSink,
  );
  // Event rules and usage limits follow every status the server keeps,
  // app or no app.
  final statusFollow = automations == null
      ? null
      : attention.status.statusChanges.listen(automations.observeStatus);
  // The one launch path (slice 5b): a person's New session, a resume, an
  // agent's open_new_session, a handoff, a fork — each decided here and
  // started as one of this server's terminals, under the session's own id.
  final sessionRows = SessionDao(database);
  LaunchSettings launchSettings() =>
      LaunchSettings.parse(database.readMetadata(kLaunchSettingsKey));
  // A client that subscribes after an ACP agent started is greeted with the
  // modes and options the runtime announced before it arrived.
  final acpModes = AcpSessionModes(
    runtimeOf: status.acpRuntimeOf,
    running: () => registry.acpRuntimes,
  );
  data
    ..sessionModes = acpModes
    ..greeters.add(acpModes.greeting);
  data.liveAcpSessions = () => {
    for (final runtime in registry.acpRuntimes)
      if (!runtime.lifecycle.hasEnded) runtime.sessionId,
  };
  // The texts a launch hands its agent: rows, and temp files only while used.
  final handoffs = SessionHandoffs(
    dao: SessionHandoffDao(database),
    root: SessionHandoffs.rootFor(dataDirectory),
    now: () => DateTime.now().toUtc(),
    legacy: Directory(p.join(dataDirectory, 'handoff')),
  );
  final rewindCuts = RewindCuts(
    read: () => database.readMetadata(kRewindCutsKey),
    write: (value) => database.writeMetadata(kRewindCutsKey, value),
  );
  final hostedLauncher = HostedAgentLauncher(
    registry: registry,
    agents: liveAgents,
    sessions: sessionRows,
    mcp: SessionMcpAccessPoint(
      mcp: mcp,
      configDirectory: p.join(dataDirectory, 'mcp'),
    ),
    now: () => DateTime.now().toUtc(),
    newId: newUuid,
    worktrees: worktrees,
    onRowWritten: (sessionId) => data.announceSessions([sessionId]),
    environmentOf: checkoutRows.environment,
    openAgent: openAgent,
    settings: launchSettings,
    hasUsableLogin: (installation) async {
      final signIn = await agentWork.accounts.current(installation.id);
      return signIn is AnthropicSignIn && signIn.usableLogin;
    },
    runnerFor: (id) => const CommandRunnerFactory().forEnvironment(
      checkoutRows.environment(id) ??
          localHostEnvironment(DateTime.now().toUtc()),
    ),
    vaultNames: () => {for (final name in envVault.names) name.name},
    handoffs: handoffs,
    links: SessionRepositoryDao(database),
    acpRuntimes: acpRuntimes.start,
    acpAuth: acpAuth.startAuth,
    rewindCuts: rewindCuts,
    folderTrusted: (agentId, folder, kind) => scratchTrust.isTrusted(
      agentId: agentId,
      folder: folder,
      windowsAgent: kind == EnvironmentKind.windowsNative,
    ),
    hostEnvironment: hostEnvironment,
  );
  launcherTrust.applyTo(hostedLauncher);
  final checkoutFacts = DaemonCheckoutFacts(
    checkoutRows,
    agents: liveAgents,
    reachesBox: ssh.remote.reaches,
  );
  final presence = ConversationPresenceReader(
    locator: CliStoreLocator(
      runnerFor: (id) => const CommandRunnerFactory().forEnvironment(
        checkoutRows.environment(id) ??
            localHostEnvironment(DateTime.now().toUtc()),
      ),
      installations: data.installations,
      environment: hostEnvironment,
    ),
    environmentsHere: () => [
      for (final environment in data.environments)
        if (checkoutFacts.isHere(environment)) environment,
    ],
  );
  final launches = ServerSessionLauncher(
    gate: launchGate,
    launcher: hostedLauncher,
    agents: liveAgents,
    registry: registry,
    sessions: sessionRows,
    rows: checkoutRows,
    facts: checkoutFacts,
    installationsIn: data.installationsIn,
    settings: launchSettings,
    presenceOf: presence.presenceOf,
    repairAgents: () async {
      await agentWork.detection.repair();
    },
    discardFailedScratch: folders.discardFailedScratch,
    writeScratchInstructions: folders.writeScratchInstructions,
    trustScratchFolder: trustMadeFolder,
    log: (message) => errSink.writeln('karmashala_host: $message'),
  );
  late final SessionQueue sessionQueue;
  // A start that leaves the line tells the queue whether its opening went in.
  void slotWaitOver(LaunchTicket ticket) {
    if (ticket.claim.sessionId case final id?) sessionQueue.slotWaitOver(id);
  }

  launchGate.onGranted(
    kSessionStartLaunchKind,
    (ticket, reservation) => launches
        .startGranted(ticket, reservation)
        .whenComplete(() => slotWaitOver(ticket)),
    onCancelled: (ticket) {
      launches.waitCancelled(ticket);
      slotWaitOver(ticket);
    },
  );
  data.greeters.add(() => [CapacityChanged(launchGate.snapshot())]);
  final slotWaitInbox = SlotWaitInbox(
    raise: attention.waitingForSlot,
    retire: attention.slotWaitOver,
  );
  final capacityAnnounce = launchGate.changes.listen((_) {
    final capacity = launchGate.snapshot();
    data.announce([CapacityChanged(capacity)]);
    slotWaitInbox.update(capacity);
  });
  // A slot frees when a process ends or its agent goes idle, and the limits
  // live in Settings; the timer catches a change nothing announces.
  final capacityStatus = status.changes.listen((_) => launchGate.pump());
  final capacityPump = Timer.periodic(
    const Duration(seconds: 15),
    (_) => launchGate.pump(),
  );
  final sessionWaits = HostedSessionWait(status: prompts.status);
  final typist = SessionToolSet.typistOver(prompts);
  // A switch in place asks the queue and the transcripts, made below.
  SessionQueue? switchQueue;
  SessionTranscripts? switchTranscripts;
  final agentSpans = SessionAgentSpanDao(database);
  final continuations = SessionContinuations(
    launches: launches,
    sessions: sessionRows,
    rows: checkoutRows,
    decisions: DecisionRecordDao(database),
    checkpoints: CheckpointDao(database),
    reach: reach,
    transcripts: TranscriptStores.over(database),
    carryDecision: (record) => data.applyAsServer(DecisionAppend(record)),
    forks: checkpoints,
    waits: sessionWaits,
    send: typist.send,
    spans: agentSpans,
    conversationOf: (sessionId) async =>
        await switchTranscripts?.messagesOf(sessionId) ?? const [],
    turnRunning: (sessionId) => switchQueue?.busy(sessionId) ?? false,
    cancelResume: (sessionId, reason) =>
        automations?.cancelResumeOf(sessionId, reason) != null,
    holdQueue: (sessionId) => switchQueue?.hold(sessionId),
    releaseQueue: (sessionId) => switchQueue?.release(sessionId),
    nextMessageOrdinal: sessionMessages.countForSession,
    onSwitched: (sessionId, spans) {
      data.announceSessions([sessionId]);
      final row = sessionRows.getById(sessionId);
      if (row == null) return;
      data.announce([
        SessionAgentChanged(
          sessionId: sessionId,
          agentInstallationId: row.agentInstallationId,
          spans: spans,
        ),
      ]);
    },
    log: (message) => errSink.writeln('karmashala_host: $message'),
  );
  final sessionWork = ServerSessionWork(
    launches: launches,
    continuations: continuations,
  );
  data.sessionWork = sessionWork;
  // A client's chat sends and Stop (`sessions.send`, `.interrupt`), typed by
  // the same typist as MCP `session_send`.
  // An agent spoken to over ACP that nothing runs is resumed here to take a
  // client's message, whichever client sent it.
  final speaksAcp = sessionSpeaksAcp(
    rows: checkoutRows,
    agents: liveAgents,
    sessionOf: sessionRows.getById,
  );
  // Every send — a client's, an agent's `session_send`, the older companion
  // API's — waits here while the session's turn runs.
  // The one decision whether a turn still runs: the queue, a switch and the
  // open-turn record all read it.
  final turnSettlement = TurnSettlement(status: prompts.status)..start();
  String? inputHeld(String sessionId) {
    final own = prompts.status.runningSessionOf(sessionId);
    if (own == null) return null;
    return heldTypedInput(
      own.input.unsent,
      rows: typist.readScreen(sessionId),
      markers: typist.markersFor(sessionId),
    );
  }

  sessionQueue = SessionQueue(
    dao: SessionQueueDao(database),
    status: prompts.status,
    turns: turnSettlement,
    // A status stuck on working, over a still screen at the input prompt.
    promptMarkersOf: (sessionId) => prompts.agentOf(sessionId)?.menus?.markers,
    // A person's pause outlives a restart: it is theirs to lift.
    readPaused: () => database.readMetadata(kQueuePausedKey),
    writePaused: (value) => database.writeMetadata(kQueuePausedKey, value),
    resumesOnSend: speaksAcp,
    // A report or an approval's outcome resumes the bot; nobody else's.
    wakes: (sessionId) => sessionRows.getById(sessionId)?.isBot ?? false,
    // A PTY session nothing runs is resumed for its queue, never left
    // holding it.
    resumeStopped: (sessionId, prompt) => launches.resume(
      sessionId,
      prompt: prompt,
      priority: queuedPriority(
        SessionQueueDao(database).head(sessionId)?.origin,
      ),
    ),
    takesOpeningMessage: (sessionId) {
      final session = sessionRows.getById(sessionId);
      final agentId = session == null
          ? null
          : checkoutRows.installation(session.agentInstallationId)?.agentId;
      return agentId != null &&
          (liveAgents.descriptorOf(agentId)?.launch.acceptsPromptArgument ??
              false);
    },
    // A person's message goes into a running turn where the agent takes
    // typed input there and its composer can be read back to confirm it.
    takesInputMidTurn: (sessionId) {
      final agent = prompts.agentOf(sessionId);
      return agent != null &&
          agent.terminal.takesInputMidTurn &&
          typist.markersFor(sessionId) != null;
    },
    // A row closed on purpose: what still waits for it is cancelled at start.
    // Not the bot: its process stops unseen, and what waits is still wanted.
    endedDeliberately: (sessionId) {
      final row = sessionRows.getById(sessionId);
      return row?.status == SessionStatus.cancelled && !row!.isBot;
    },
    // A message is not typed over what a person is typing in the pane.
    personTypedAt: (sessionId) =>
        prompts.status.runningSessionOf(sessionId)?.token.lastActiveAt,
    // Nor is one typed on top of text left unsent in the agent's input.
    inputHeld: inputHeld,
    // A limit holds the queue until its resume, which sends the head.
    limitHold: (sessionId) {
      final session = sessionRows.getById(sessionId);
      return usageLimitQueueHold(
        live: automations?.liveResumeFor(sessionId),
        report: prompts.status.statusOf(sessionId)?.report,
        agentId: session == null
            ? null
            : checkoutRows.installation(session.agentInstallationId)?.agentId,
      );
    },
    announce: (sessionId, open) => data.announce([
      SessionQueueChanged(
        sessionId: sessionId,
        messages: open,
        delivered: sessionQueue.takeDelivered(sessionId),
      ),
    ]),
    log: (message) => errSink.writeln('karmashala_host: $message'),
  );
  switchQueue = sessionQueue;
  automations
    ?..resumeQueue = sessionQueue
    ..resumesMoved = sessionQueue.refreshAll;
  // A person's End cancels what waits, so nothing resumes what they ended.
  sessionWork.ending = (sessionId) => sessionQueue.ended(
    sessionId,
    reason:
        'The session was ended before it could take this message, so it was '
        'not sent.',
  );
  final sessionInput = SessionInput(
    prompts: prompts,
    typist: typist,
    resumesOnSend: speaksAcp,
    resume: (sessionId, prompt) => launches.resume(sessionId, prompt: prompt),
    queue: sessionQueue,
    inputHeld: inputHeld,
    log: (message) => errSink.writeln('karmashala_host: $message'),
  );
  // The apps MCP servers offer with a tool's result, in this machine's browser.
  final mcpApps = ServerMcpApps(
    runtimeOf: status.acpRuntimeOf,
    send: (sessionId, text) => sessionInput.handle(
      SessionSend(sessionId: sessionId, text: text),
      null,
      origin: QueuedMessageOrigin.app,
    ),
    nameOf: (sessionId) => sessionRows.getById(sessionId)?.title,
    log: (message) => errSink.writeln('karmashala_host: $message'),
  );
  data.mcpAppsWork = mcpApps;
  // An event rule's "tell the agent" goes the way every send goes, so a chat
  // session hears it too and a running turn queues it.
  automations?.eventRules.send = (sessionId, text) async =>
      await sessionInput.handle(
            SessionSend(sessionId: sessionId, text: text),
            null,
            origin: QueuedMessageOrigin.automation,
          )
          as SessionSent;
  // Turns the last stop or crash cut off are continued now, each resume
  // claimed before any client can connect and reopen the same row; then
  // every turn this server runs is recorded open until it settles.
  final openTurns = OpenTurns(
    read: () => database.readMetadata(kOpenTurnsKey),
    write: (value) => database.writeMetadata(kOpenTurnsKey, value),
  );
  // Read before the continuer takes them: a delegation waits for these.
  final cutOffTurns = hostEnvironment[kAgentWorkVariable] != 'off'
      ? openTurns.open.keys.toSet()
      : const <String>{};
  if (hostEnvironment[kAgentWorkVariable] != 'off') {
    unawaited(
      InterruptedTurnContinuer(
        turns: openTurns,
        sessionOf: sessionRows.getById,
        childrenOf: sessionRows.childrenOf,
        runsHere: launches.runsHere,
        takesOpeningMessage: (session) {
          final agentId = checkoutRows
              .installation(session.agentInstallationId)
              ?.agentId;
          if (agentId == null) return false;
          // Over ACP the message is the first `session/prompt`.
          return liveAgents.adapterOf(agentId)?.acp != null ||
              (liveAgents.descriptorOf(agentId)?.launch.acceptsPromptArgument ??
                  false);
        },
        // A window connected by the time the agent is back shows it, as
        // `session_send`'s resume does; the inbox item covers one that is not.
        personWaits: sessionQueue.personWaiting,
        resume: (sessionId, prompt) async {
          // A send meanwhile queues behind the start rather than racing it.
          sessionQueue.hold(sessionId);
          final started = await launches
              .resume(
                sessionId,
                prompt: prompt,
                priority: LaunchPriority.background,
              )
              .whenComplete(() => sessionQueue.release(sessionId));
          data.tellIntent(
            OpenSessionTab(
              sessionId: started.sessionId,
              title: started.session.title,
              launch: started.launch,
              // Nobody asked for it in the window, so it takes no one's tab.
              reveal: TabReveal.background,
            ),
          );
          return started;
        },
        now: () => DateTime.now().toUtc(),
        enabled: () =>
            continuesInterruptedTurns(database.readMetadata('settings.v1')),
        report: attention.turnCutOff,
        log: (message) => errSink.writeln('karmashala_host: $message'),
      ).run(),
    );
  }
  final turnFollow = followOpenTurns(
    openTurns,
    statuses: status.changes,
    lifecycle: server.lifecycle.events,
    runsHere: status.runsHere,
    clock: () => DateTime.now().toUtc(),
    settled: turnSettlement.settled,
  );
  sessionQueue.start();
  final handoffDelivery = HandoffDelivery.forServer(
    handoffs: handoffs,
    status: prompts.status,
    turns: turnSettlement,
    deliver: (sessionId, text, leadIn) =>
        sessionInput.deliverNow(sessionId, text, leadIn: leadIn),
    leadInFor: (sessionId) =>
        prompts.agentOf(sessionId)?.terminal.typedOpeningLeadIn,
    // So an opening left in the composer with no turn started is sent.
    markersOf: (sessionId) => prompts.agentOf(sessionId)?.menus?.markers,
    placeholderOf: (sessionId) =>
        prompts.agentOf(sessionId)?.terminal.pastePlaceholder,
    queue: sessionQueue,
    log: (message) => errSink.writeln('karmashala_host: $message'),
  );
  handoffs.onPending = handoffDelivery.watch;
  sessionSync.titles.openedByPointer = (row) =>
      handoffs.openedByPointer(row.id);
  Set<String> liveSessions() => {
    for (final row in sessionRows.getClaimingLive()) row.id,
  };
  final legacyHandoffs = handoffs.sweepLegacy(live: liveSessions());
  final sweptHandoffs = handoffs.sweep(live: liveSessions());
  if (legacyHandoffs + sweptHandoffs > 0) {
    errSink.writeln(
      'karmashala_host: handoffs: swept $legacyHandoffs old file(s) and '
      '$sweptHandoffs row(s) or folder(s)',
    );
  }
  handoffDelivery.start();
  final handoffSweep = Timer.periodic(
    const Duration(hours: 1),
    (_) => handoffs.sweep(live: liveSessions()),
  );
  ToolImageLimits toolImageLimits() =>
      ToolImageLimits.fromSettings(database.readMetadata(kLaunchSettingsKey));
  activity.sweep();
  final toolImageSweep = startToolImageUpkeep(
    dataDirectory,
    limits: toolImageLimits,
  );
  final backups = ServerBackups(
    dataDirectory: dataDirectory,
    database: database,
  )..start();
  // A failed start nobody retries still leaves the inbox after a day.
  data.retireStaleFailedStarts();
  final failedStartSweep = Timer.periodic(
    const Duration(hours: 1),
    (_) => data.retireStaleFailedStarts(),
  );
  // What killed agents left: their own TEMPs, and Antigravity's `_MEI*`
  // folders in %TEMP% — not from a probe, which keeps off shared state.
  final sharedTemp =
      Platform.isWindows &&
          (environment ?? Platform.environment)['KARMASHALA_PROBE'] != '1'
      ? Directory.systemTemp.path
      : null;
  Future<void> sweepAcpTemp() async {
    final root = acpTemp.root;
    final keep = acpTemp.live;
    try {
      final swept = await sweepAcpTempFoldersApart(
        ownRoot: root,
        systemTemp: sharedTemp,
        keep: keep,
      );
      if (swept.removed.isNotEmpty || swept.held.isNotEmpty) {
        sink.writeln(swept.describe());
      }
    } on Object catch (error) {
      sink.writeln('acp: the temp folder sweep failed: $error');
    }
  }

  // A reaped agent's files are let go a moment after it is ended.
  unawaited(
    Future<void>.delayed(
      reapedAgents.isEmpty ? Duration.zero : const Duration(seconds: 3),
      sweepAcpTemp,
    ),
  );
  final acpTempSweep = Timer.periodic(
    const Duration(days: 1),
    (_) => unawaited(sweepAcpTemp()),
  );
  // A process starting or ending tells what waits for it: a start-up is a
  // turn whose end delivers; an end leaves nothing running it.
  final queueEnds = server.lifecycle.events.listen((event) {
    launchGate.pump();
    if (event.kind == LifecycleEventKind.started) {
      sessionQueue.hostSessionStarted(event.sessionId);
    } else {
      sessionQueue.hostSessionEnded(event.sessionId);
    }
  });
  // Every launch kind's dispatcher is registered by now: restore the queue.
  launchGate.start();
  data.sessionInput = sessionInput;
  // A phone on the older companion API sends to such a session the same way;
  // to a PTY session it types its own keys, so only the queue's decision is
  // taken here.
  companion.sendOverProtocol = (sessionId, text) async {
    if (!speaksAcp(sessionId)) {
      return sessionQueue.queueIfBusy(
            sessionId,
            text,
            origin: QueuedMessageOrigin.companion,
          ) !=
          null;
    }
    try {
      await sessionInput.handle(
        SessionSend(sessionId: sessionId, text: text),
        null,
        origin: QueuedMessageOrigin.companion,
      );
    } on DataRefused catch (refusal) {
      throw StateError(refusal.message);
    }
    return true;
  };
  // Sessions' transcripts for any client (`sessions.transcript`): read here,
  // where the agents write them.
  Future<SessionRecordLookup> recordForSession(
    String sessionId, {
    bool forMedia = false,
  }) => lookUpSessionRecord(
    sessionId,
    imported: ImportedSessionDao(database),
    sessions: sessionRows,
    installation: checkoutRows.installation,
    locate: transcripts.recordFor,
    registry: transcripts.registry,
    forMedia: forMedia,
  );
  final sessionTranscripts = SessionTranscripts(
    lookUp: recordForSession,
    // An ACP session's transcript is the rows its runtime wrote (C3).
    messages: SessionMessageTranscriptSource(sessionMessages),
    servesFromMessages: speaksAcp,
    // A pointer opening reads as the message it stood for.
    openingBehindPointer: handoffs.openingBehindPointer,
    mayPoll: (sessionId, path) {
      if (path != null) return wsl.mayRead(path);
      final row = sessionRows.getById(sessionId);
      final installation = row == null
          ? null
          : checkoutRows.installation(row.agentInstallationId);
      return wsl.mayReach(
        installation == null
            ? null
            : checkoutRows.environment(installation.environmentId),
      );
    },
    // A session that switched agent is read span by span.
    spans: AgentSpanReaders(
      spansOf: (sessionId) {
        final all = agentSpans.forSession(sessionId);
        final row = all.isEmpty ? null : sessionRows.getById(sessionId);
        if (row == null) return all;
        return [
          ...all.take(all.length - 1),
          all.last.copyWith(externalSessionId: row.externalSessionId),
        ];
      },
      agentIdOf: (installationId) =>
          checkoutRows.installation(installationId)?.agentId,
      speaksAcp: (installationId) {
        final agentId = checkoutRows.installation(installationId)?.agentId;
        return agentId != null && liveAgents.adapterOf(agentId)?.acp != null;
      },
      locate: transcripts.recordFor,
    ),
  );
  switchTranscripts = sessionTranscripts;
  acpHost.transcriptsChanged = (sessionId) {
    unawaited(sessionTranscripts.messagesChanged(sessionId));
    data.conversations.messagesChanged(sessionId);
  };
  data.sessionTranscripts = sessionTranscripts;
  // A live session idle over background work it started still reads working,
  // by the runs the chat lists.
  attention.status.backgroundRunsOf = (session) async => [
    for (final message in await sessionTranscripts.messagesOf(session.openId))
      ?message.background,
  ];
  // Rewind points, changed files and the open question (Stage 0 step 7):
  // the adapters' readers of raw lines, run over the same records; and each
  // session's counts with its agent's lifetime totals (step 9).
  final sessionRecordReadings = SessionRecordReadings(
    lookUp: sessionTranscripts.lookUp,
    registry: transcripts.registry,
    sessions: sessionRows,
    rows: checkoutRows,
    runners: ssh.runners,
    storeHome: transcripts.storeHome,
    readRows: readSqliteRows,
    // An ACP session's counts come from the rows and usage this server kept.
    messages: sessionMessages,
    usage: sessionUsage,
    speaksAcp: speaksAcp,
    scans: SessionRecordWorker(
      registry: transcripts.registry,
      savedReadings: savedReadingsFile(dataDirectory),
      log: (message) => errSink.writeln('karmashala_host: $message'),
    ),
  );
  data.sessionRecordReadings = sessionRecordReadings;
  // A rewind reads the agent's record for its cut, restores through the
  // checkpoints, and holds the queue while it works.
  sessionWork.rewinds = SessionRewinds(
    sessions: sessionRows,
    agentOf: (id) => checkoutRows.installation(id)?.agentId,
    registry: () => agentRegistry.current,
    messages: sessionMessages,
    // A chat form's record is its terminal form's: Claude Code chat keeps
    // its conversation in Claude Code's own store.
    transcriptLines: (sessionId) async {
      final row = sessionRows.getById(sessionId);
      final agentId = row == null
          ? null
          : checkoutRows.installation(row.agentInstallationId)?.agentId;
      final conversation = row?.externalSessionId;
      if (agentId == null || conversation == null || conversation.isEmpty) {
        return null;
      }
      final String? path;
      try {
        path = await transcripts.recordFor(
          agentRegistry.current.foldedIdOf(agentId),
          conversation,
        );
      } on Object {
        return null;
      }
      if (path == null) return null;
      try {
        return await File(path).readAsLines();
      } on FileSystemException {
        return null;
      }
    },
    cuts: rewindCuts,
    runsHere: launches.runsHere,
    end: (sessionId) => launches.end(
      sessionId,
      quietly: true,
      reason: SessionEndedWithoutCode.rewound,
    ),
    resume: (sessionId) => launches.resume(sessionId),
    files: DaemonRewindFiles(checkpoints),
    terminal: ScreenTerminalRewind(
      screen: prompts.screen,
      press: prompts.press,
    ),
    turnRunning: (sessionId) => switchQueue?.busy(sessionId) ?? false,
    holdQueue: (sessionId) => switchQueue?.hold(sessionId),
    releaseQueue: (sessionId) => switchQueue?.release(sessionId),
    messagesChanged: (sessionId) {
      unawaited(sessionTranscripts.messagesChanged(sessionId));
      data.conversations.messagesChanged(sessionId);
    },
    log: (message) => errSink.writeln('karmashala_host: $message'),
  );
  // A CLI in a terminal names its model in its record: read again on each
  // status edge of a session this server runs.
  activeModels.readRecord = sessionRecordReadings.activeModel;
  // When each session was last active, kept on its row so the lists still
  // order it by that once it has stopped or been archived.
  final sessionActivity = SessionActivityRecorder(
    statusChanges: attention.status.statusChanges,
    removals: attention.status.removals,
    record: sessionRows.recordLastActive,
    announce: data.announceSessions,
  );
  attention.status.statusChanges.listen((entry) {
    final id = entry.openId;
    if (status.holds(id) && !speaksAcp(id)) {
      unawaited(activeModels.refresh(id));
    }
  });
  prompts.readQuestion = sessionRecordReadings.openQuestion;
  attention.attention.readQuestion = sessionRecordReadings.openQuestion;
  // Sessions' pictures (Stage 0 step 10), extracted from the same records.
  data.sessionMedia = SessionMedia(
    lookUp: (id) => recordForSession(id, forMedia: true),
    registry: transcripts.registry,
    root: p.join(dataDirectory, 'media'),
  );
  // A session's subagents and child sessions, from the same records and the
  // status this server keeps.
  final sessionSubagents = SessionSubagents(
    messagesOf: sessionTranscripts.messagesOf,
    childrenOf: sessionRows.childrenOf,
    liveStateOf: (sessionId) => status.holds(sessionId)
        ? liveSubagentState(status.statusOf(sessionId)?.report)
        : null,
    agentNameOf: (session) {
      final agentId = checkoutRows
          .installation(session.agentInstallationId)
          ?.agentId;
      return agentId == null ? null : liveAgents.nameOf(agentId);
    },
    sessionTokens: sessionRecordReadings.tokensOf,
    subagentTokens: sessionRecordReadings.subagentTokensOf,
    speaksAcp: speaksAcp,
    switched: agentSpans.hasSpans,
  );
  data.sessionSubagents = sessionSubagents;
  // What a session said last, read from its record: `subagent_run`'s answer
  // and `session_wait`'s.
  Future<({String text, DateTime? at})?> answerOf(
    String sessionId, {
    DateTime? since,
  }) async {
    try {
      return lastAgentAnswer(
        await sessionTranscripts.messagesOf(sessionId),
        since: since,
      );
    } on Object {
      return null;
    }
  }

  final childTurns = ChildTurnWait(
    waits: sessionWaits,
    answerOf: answerOf,
    settled: turnSettlement.settled,
  );
  Future<void> endChild(String sessionId) async {
    final id = hostSessionIdOf(sessionId);
    if (registry.findProcess(id) != null) await registry.close(id);
  }

  // An async child's result is pushed into its parent's queue when each of
  // its turns ends; a person's Stop on the child keeps it theirs.
  final delegations = DelegationResults(
    turnOf: (childId, since) =>
        childTurns.firstTurn(childId, bound: kDelegationBound, since: since),
    nextTurnOf: (childId, since) => childTurns.nextTurn(childId, since: since),
    answerOf: answerOf,
    queue: sessionQueue,
    store: SessionDelegationDao(database),
    isLive: prompts.status.holds,
    parentReachable: (id) {
      final parent = SessionDao(database).getById(id);
      // The one parent a report resumes: a stopped bot is not a gone one.
      if (parent?.isBot ?? false) return !parent!.isArchived;
      return parent != null &&
          !parent.isOver &&
          !parent.isArchived &&
          prompts.status.holds(id);
    },
    isWorking: sessionQueue.turns.running,
    inBackground: (id) => status.statusOf(id)?.report.backgroundOnly ?? false,
    isArchived: (id) => SessionDao(database).getById(id)?.isArchived ?? false,
    openAskOf: sessionWaits.openAskOf,
    waitsForSlot: (id) => slotWaits.of(id) != null,
    turnCutOff: cutOffTurns.contains,
    endChild: endChild,
    log: (message) => errSink.writeln('karmashala_host: $message'),
    modelOf: activeModels.modelWords,
  )..start();
  sessionQueue.restate = delegations.restate;
  // A session_send a person's @ask: allowed: the target's answer is brought
  // back to the asker when its turn ends, as a delegation's is.
  final mentionReplies = MentionReplies(
    allows: mentionGrants.allows,
    nextTurnOf: (targetId, since) =>
        childTurns.nextTurn(targetId, since: since),
    answerOf: answerOf,
    reachable: (id) {
      final asker = SessionDao(database).getById(id);
      return asker != null &&
          !asker.isOver &&
          !asker.isArchived &&
          prompts.status.holds(id);
    },
    post: (callerId, text, {required from}) =>
        sessionQueue.postDelegation(callerId, text, originId: from),
    delegatedTo: (callerId, targetId) =>
        SessionDelegationDao(database).byChild(targetId)?.parentSessionId ==
        callerId,
    titleOf: (id) => SessionDao(database).getById(id)?.title,
    log: (message) => errSink.writeln('karmashala_host: $message'),
  );
  sessionInput.interrupted = delegations.stopped;
  // A child started again after its process ended is followed again.
  final delegationStarts = server.lifecycle.events.listen((event) {
    const prefix = 'karmashala_';
    if (event.kind != LifecycleEventKind.started ||
        !event.sessionId.startsWith(prefix)) {
      return;
    }
    delegations.started(event.sessionId.substring(prefix.length));
  });
  // A person's Detach and a parent's `delegation_detach`: one path, which
  // leaves a line in the parent's thread.
  final detacher = SessionDetacher(
    database: database,
    announce: data.announceSessions,
    delegations: delegations,
    note: (parentId, child) => artifacts.visuals.draw(
      sessionId: parentId,
      environmentId: localHostEnvironmentId,
      id: 'detached-${child.id}',
      kind: VisualKind.note,
      data: {'text': detachedNote(child.title)},
    ),
    log: (message) => errSink.writeln('karmashala_host: $message'),
  );
  sessionWork.detach = detacher.detach;
  // A person's Attach to…: Detach's way back, with its own line.
  final attacher = SessionAttacher(
    database: database,
    announce: data.announceSessions,
    agentOf: (session) {
      final agentId = checkoutRows
          .installation(session.agentInstallationId)
          ?.agentId;
      return agentId == null ? 'not recorded' : liveAgents.nameOf(agentId);
    },
    isLive: prompts.status.holds,
    delegations: delegations,
    note: (parentId, child) => artifacts.visuals.draw(
      sessionId: parentId,
      environmentId: localHostEnvironmentId,
      id: 'attached-${child.id}',
      kind: VisualKind.note,
      data: {'text': attachedNote(child.title)},
    ),
    log: (message) => errSink.writeln('karmashala_host: $message'),
  );
  sessionWork.attach = attacher.attach;
  // The bot: one hidden conversation, made on the first message. Its gate sits
  // in the relay beside the operator grant, and never holds a call open.
  final botApprovals = BotApprovals(
    database: database,
    run: mcpTools.runApproved,
    post: (sessionId, text, approvalId) =>
        sessionQueue.postNotice(sessionId, text, originId: approvalId),
    queueQuietly: (sessionId, text, approvalId) =>
        sessionQueue.postQuiet(sessionId, text, originId: approvalId),
    terminalTitle: (id) {
      for (final record in terminals.records) {
        if (record.sessionId == id || record.paneId == id) return record.title;
      }
      return null;
    },
    live: prompts.status.holds,
    announce: data.announce,
    raise: attention.attention.raise,
    retire: (id) {
      if (attention.attention.snapshot.inbox.items.any((i) => i.id == id)) {
        attention.attention.handle(InboxDismiss(id), null);
      }
    },
    log: (message) => errSink.writeln('karmashala_host: $message'),
  );
  mcpTools.approvalGate = botApprovals.hold;
  PermissionSelection botMode(String agentId) => carryPermission(
    PermissionRisk.autoRun,
    liveAgents.descriptorOf(agentId),
  ).selection;
  final bot = ServerBot(
    database: database,
    data: data,
    environmentId: localHostEnvironmentId,
    agents: () => liveAgents.registry,
    installationsIn: launches.installationsIn,
    defaultInstallation: (found) =>
        launches.settings?.call().defaultInstallationAmong(found),
    ensureCheckout: () async {
      final environment =
          checkoutRows.environment(localHostEnvironmentId) ??
          (throw StateError('This server has no record of its own machine.'));
      return folders.createBotCheckout(environment);
    },
    runs: prompts.status.holds,
    busy: sessionQueue.busy,
    end: (sessionId) => launches.end(sessionId, quietly: true),
    cancelQueue: (sessionId) => sessionQueue.ended(
      sessionId,
      reason: 'The conversation was cleared before it could take this.',
    ),
    detach: (childId) => detacher.detach(childId),
    approvals: botApprovals,
    switchAgent: (sessionId, installationId) async {
      final agentId = checkoutRows.installation(installationId)?.agentId;
      await continuations.switchAgent(
        sessionId: sessionId,
        targetInstallationId: installationId,
        // One that reads no instruction file is told them here.
        instruction:
            botFilesCover(
              liveAgents.descriptorOf(agentId ?? '')?.instructionFiles ??
                  const [],
            )
            ? kBotSwitchInstruction
            : withBotPreamble(kBotSwitchInstruction),
        permissionMode: agentId == null ? null : botMode(agentId).canonical,
      );
    },
    permissionFor: (agentId) => botMode(agentId).canonical,
    log: (message) => errSink.writeln('karmashala_host: $message'),
  )..start();
  data.botWork = bot;
  // The person's opt-in idle sleep: an idle agent stopped to free its memory,
  // its conversation resumed by the next message ([sleepingResumesOnSend]).
  final idleSleep = IdleAgentSleep(
    runningHere: () =>
        prompts.status.keeper.tracked.where(prompts.status.runsHere),
    reportOf: (id) => prompts.status.statusOf(id)?.report,
    rowOf: sessionRows.getById,
    lastActivityOf: (id) {
      final screen = prompts.status.statusOf(id)?.activeAt;
      final typed = prompts.status.runningSessionOf(id)?.token.lastActiveAt;
      if (screen == null) return typed;
      if (typed == null) return screen;
      return typed.isAfter(screen) ? typed : screen;
    },
    busy: sessionQueue.busy,
    // A parent whose children still run waits on their reports.
    keepAwake: (id) => sessionRows
        .childrenOf(id)
        .any((child) => prompts.status.holds(child.id)),
    after: () =>
        idleAgentSleepAfter(database.readMetadata(kSettingsPreferenceKey)),
    sleep: (id) async {
      sessionRows.markAsleep(id, DateTime.now().toUtc());
      try {
        await launches.end(id, quietly: true);
      } on Object {
        // Still running: it is awake.
        sessionRows.updateStatus(id, SessionStatus.running);
        rethrow;
      } finally {
        data.announceSessions([id]);
      }
    },
    log: (message) => errSink.writeln('karmashala_host: $message'),
  )..start();
  sessionQueue.refreshAll();
  // Recordings the server writes itself (slice 5b): a terminal's output as
  // an asciicast, and its own machine's devices.
  final recordings = RecordingToolSet.over(
    terminals: terminals,
    registry: registry,
    recordingsDirectory: p.join(dataDirectory, 'recordings'),
    devices: devices,
  );
  // Pipelines: each stage a real session through the one launch path, its
  // turn followed as subagent_run follows one, its gate the automations'
  // verified checks. Runs left running carry on from their current stage.
  final pipelines = ServerPipelines(
    records: PipelineDao(database),
    launcher: ServerStageLauncher(
      // Behind the launch limits: a stage may wait for a slot.
      start: (spec, priority) => launches.start(spec, priority: priority),
      defaultInstallation: (repositoryId) {
        final repository =
            checkoutRows.repository(repositoryId) ??
            (throw StateError('That checkout is not in the workspace.'));
        final environmentId = repository.path.environmentId;
        final installation =
            launches.defaultInstallationIn(environmentId) ??
            launches.installationsIn(environmentId).firstOrNull ??
            (throw StateError('No agent is installed in $environmentId.'));
        return installation.id;
      },
      opened: (started, launch) => data.tellIntent(
        OpenSessionTab(
          sessionId: started.session.id,
          title: started.session.title,
          launch: started.launch,
          reveal: TabReveal.background,
        ),
      ),
    ),
    watcher: ServerStageWatcher(turns: childTurns, end: endChild),
    evidence: ServerStageEvidence(
      listArtifacts: (sessionId) => [
        for (final artifact in artifacts.library.forSession(sessionId))
          PipelineArtifactRef(
            id: artifact.id,
            title: artifact.title,
            path: artifact.source?.path ?? artifact.fileName,
            revision: artifact.revision,
          ),
      ],
      contentOf: (id) => artifacts.library.content(id),
      runChecks: (sessionId, {only}) =>
          automations?.runStageChecks(sessionId, only: only) ??
          (throw StateError('this server runs no checks')),
      now: () => DateTime.now().toUtc(),
      worktreeOf: (sessionId) {
        final session = SessionDao(database).getById(sessionId);
        return session == null || session.worktreeRemoved
            ? null
            : session.worktree;
      },
    ),
    tell: data.announce,
    hasRepository: (id) => checkoutRows.repository(id) != null,
    now: () => DateTime.now().toUtc(),
    newId: newUuid,
    log: (message) => errSink.writeln('karmashala_host: $message'),
  );
  stepPipelines.pipelines = pipelines;
  final pipelineInbox = PipelineInbox(
    raise: (item) {
      attention.attention.raise(item);
      activity.inboxRaised(item);
    },
    retire: (id) {
      if (attention.attention.snapshot.inbox.items.any((i) => i.id == id)) {
        attention.attention.handle(InboxDismiss(id), null);
      }
    },
    projectName: (id) => checkoutRows.repository(id)?.name ?? 'its checkout',
    now: () => DateTime.now().toUtc(),
  );
  pipelines
    ..onRunChanged = (run) {
      automations?.pipelineRunMoved(run);
      pipelineInbox.moved(run);
    }
    ..start();
  data.pipelinesWork = pipelines;
  // `checks_run` for a checkout on this machine or an SSH box is the
  // automations'.
  mcpTools.tools
    ..add(ChecksToolSet(automations?.localTool ?? (_, _, _) => null))
    // Saved through the same rules a person's save follows.
    ..add(
      WebhookToolSet(
        save: (automation) => data.applyAsServer(AutomationSave(automation)),
        webhooks: AutomationDao(database).webhooks,
        work: () => webhooks,
        permissionsOf: (installationId) {
          final installation = checkoutRows.installation(installationId);
          return installation == null
              ? null
              : liveAgents
                    .descriptorOf(installation.agentId)
                    ?.launch
                    .permission;
        },
        now: () => DateTime.now().toUtc(),
        newId: newUuid,
        // "Claude Code in "Fix the cart"": who proposed it, in the inbox.
        proposerOf: (sessionId) {
          final session = sessionId == null
              ? null
              : SessionDao(database).getById(sessionId);
          final installation = session == null
              ? null
              : checkoutRows.installation(session.agentInstallationId);
          final agent = installation == null
              ? 'An agent'
              : liveAgents.descriptorOf(installation.agentId)?.displayName ??
                    installation.agentId;
          return session == null ? agent : '$agent in "${session.title}"';
        },
        proposed: (proposal) => automations?.fileProposal(proposal),
        // A reference request_secret handed an agent, spent here.
        redeemSecret: secretRequests.redeem,
      ),
    )
    // Every session is operated here: every agent runs in this server.
    ..add(
      SessionToolSet(
        tools,
        slotWaits: slotWaits,
        // Every answer through the tool is an agent's, caller named or not.
        prompts: prompts.forAgents,
        registry: registry,
        waits: sessionWaits,
        queue: sessionQueue,
        typist: typist,
        answerOf: answerOf,
        sentBy: (callerId, sessionId, at) {
          delegations.sent(callerId, sessionId, at);
          mentionReplies.sent(callerId, sessionId, at);
        },
        endedBy: delegations.endedBy,
        resumeWith: (sessionId, prompt, reveal) async {
          final started = await launches.resume(
            sessionId,
            prompt: prompt,
            priority: LaunchPriority.background,
          );
          data.tellIntent(
            OpenSessionTab(
              sessionId: started.sessionId,
              title: started.session.title,
              launch: started.launch,
              reveal: reveal,
            ),
          );
          return started;
        },
      ),
    )
    ..add(
      SessionArchiveToolSet(
        tools,
        liveness: liveness.or((id) => slotWaits.of(id) != null),
      ),
    )
    // An agent's `open_new_session` and `subagent_run`, through the one
    // launch path.
    ..add(
      LaunchToolSet(
        tools,
        launches: launches,
        agents: liveAgents,
        reach: reach,
        folders: folders,
        turns: childTurns,
        tokensOf: (sessionId) async =>
            (await sessionRecordReadings.tokensOf(sessionId)).total,
        endChild: endChild,
        callHolds: openTurns.heldByCall,
        delegate: delegations.watch,
        reportToParent: delegations.report,
        delegationOf: delegations.viewOf,
        setReport: delegations.setMode,
        detach: (childId, by) => detacher.detach(childId, by: by),
        defaultReportMode: () => launchSettings().childReportMode,
      ),
    )
    ..add(PipelineToolSet(tools, pipelines: () => pipelines))
    // `get_usage` is read here from the server's own usage (slice 2a).
    ..add(UsageToolSet(agentWork.usage))
    ..add(CapacityToolSet(launchGate))
    ..add(StoreToolSet(storeDesk))
    // The inbox is the server's (slice 5c), app or no app.
    ..add(InboxToolSet(attention.attention))
    // The browser, the Flutter loop and builds are the server's (slice 3d).
    ..add(BrowserToolSet(browser))
    ..add(
      FlutterToolSet(
        apps: flutter.apps,
        loop: flutter.loop,
        rows: checkoutRows,
        configurations: flutter.configurations,
        peers: flutter.peers,
      ),
    )
    ..add(BuildToolSet(builds: flutter.builds, rows: checkoutRows))
    // list_devices and device_* drive this machine's devices (slice 4a).
    ..add(DeviceToolSet(devices, peers: devicePeers))
    // What the app's own tools did, the server's since slice 5b: a window
    // is only asked to show the result.
    ..add(OpenSessionToolSet(tools, launches: launches))
    ..add(
      ContinuationToolSet(
        tools,
        continuations: continuations,
        rewinds: sessionWork.rewinds,
      ),
    )
    ..add(TerminalToolSet(terminals: terminals, registry: registry, data: data))
    ..add(DevServerToolSet(terminals))
    ..add(recordings)
    ..add(SnippetInsertToolSet(tools, terminals: terminals))
    ..add(SessionDraftToolSet(tools))
    ..add(SelectCheckoutToolSet(tools));
  // A client composes its catalogue from `serverToolSchemas`: a family
  // served here but missing there is a tool no client lists (found once).
  assert(
    _names(mcpTools.tools.schemas).join(',') ==
        _names(serverToolSchemas).join(','),
    'serverToolSchemas does not list what serve registers',
  );
  // `server.config.set` brings the phone listener in line at once.
  if (companionServing) {
    config.apply = (settings) async {
      await companion.reconfigure(
        config: settings.companion,
        lanAddress: settings.bind,
        lanPort: settings.companionPort,
        localRelayEnabled: settings.localRelay,
        localRelayPort: settings.localRelayPort,
      );
      // The relay may have moved, or hosted pairing been turned off.
      webhooks?.reconcile();
    };
  }
  // Devices, revoke, agents and the config, from `karmashala_host` and the
  // desktop app on this machine; the server looks for its agent CLIs now.
  final agents =
      (agentsFor ??
      (data) => ServerAgents(
        data: data,
        registryHolder: agentRegistry,
        acpVersion: acpVersions.read,
      ))(data);
  server.data = data;
  server.admin = ServerAdministration(
    companion: companionServing ? companion : null,
    agents: agents,
    config: config,
    dataDirectory: dataDirectory,
    storage: ServerStorage(
      dataDirectory: dataDirectory,
      database: database,
      toolImages: Directory(p.join(dataDirectory, kToolImageFolderName)),
      limits: toolImageLimits,
    ),
    backups: backups,
  );
  final remembered = registry.sessions.length;
  final listener = await UnixSocketHostListener.bind(paths.socketPath);

  final stopping = Completer<int>();
  void stop(int code) {
    if (!stopping.isCompleted) stopping.complete(code);
  }

  // `karmashala_host stop` on Windows asks rather than kills (stopNow).
  server.onStopRequested = () => stop(0);

  // Not in the first moments: the probe starts a dozen processes, and a
  // server SIGKILLed while the VM is between fork and exec for one of them
  // can leave that half-born child behind for good, holding the socket —
  // connections accepted, never answered (found live: a start killed at
  // once). A server killed that early probes nothing; `agents.refresh`
  // still probes at once when asked.
  unawaited(
    Future<void>.delayed(agentScanDelay).then((_) async {
      if (stopping.isCompleted) return;
      try {
        final scan = await agents.refresh();
        sink.writeln('agents: ${scan.summary}');
      } on Object catch (error) {
        errSink.writeln('karmashala_host: agent probe failed ($error)');
      }
      if (stopping.isCompleted) return;
      await agentWork.start(log: sink.writeln);
    }),
  );

  // The sessions an SSH box kept while this server was down: a copy of each
  // is kept again, so their status, exits and panes are read as before
  // (slice 5d). Only boxes a row still claims to run on are dialled.
  unawaited(
    Future<void>.delayed(agentScanDelay).then((_) async {
      final hostIds = <String>{};
      for (final row in sessionRows.getClaimingLive()) {
        final path =
            row.worktree ?? checkoutRows.repository(row.repositoryId)?.path;
        final hostId = path == null
            ? null
            : checkoutRows.environment(path.environmentId)?.sshHostId;
        if (hostId != null) hostIds.add(hostId);
      }
      for (final hostId in hostIds) {
        if (stopping.isCompleted) return;
        final kept = await ssh.adoptRunning(hostId);
        if (kept > 0) sink.writeln('ssh: kept $kept session(s) on $hostId');
      }
    }),
  );

  // The conversation index: every conversation a written row names is read
  // from its agent's store, and once per store, what the workspace already
  // had — not in the first moments either. An ACP session's is its
  // `session_messages`, read again whenever they move.
  data.conversations.start(transcripts, servesFromMessages: speaksAcp);
  unawaited(
    Future<void>.delayed(agentScanDelay).then((_) async {
      if (stopping.isCompleted) return;
      final indexed = await data.conversations.backfill();
      if (indexed > 0) {
        sink.writeln('conversation index: $indexed conversation(s) read');
      }
    }),
  );
  // The activity log's backfill: what the store held before the log, once,
  // in chunks, resumed after a restart, and never in the first moments. After
  // the conversation index's: run together, they doubled a client's p95.
  unawaited(
    Future<void>.delayed(agentScanDelay).then((_) async {
      await data.conversations.backfill();
      if (stopping.isCompleted) return;
      final backfill = ActivityBackfill(
        database,
        log: data.activity,
        messagesOf: sessionTranscripts.messagesOf,
        onWritten: activity.nudge,
      );
      try {
        final written = await backfill.run(
          shouldStop: () => stopping.isCompleted,
        );
        if (written > 0) {
          sink.writeln('activity log: $written entr(ies) backfilled');
        }
      } on Object catch (error) {
        errSink.writeln('karmashala_host: activity backfill stopped ($error)');
      }
    }),
  );

  // Asked by platform: SIGINT is the only signal Windows has, and watching
  // SIGTERM there throws errno 50 from `onListen`'s own microtask, where no
  // try/catch around `listen` can see it.
  final subscriptions = <StreamSubscription<void>>[
    server.listen(listener),
    if (until != null) until.asStream().listen((_) => stop(0)),
    ProcessSignal.sigint.watch().listen((_) => stop(0)),
    if (!Platform.isWindows) ...[
      ProcessSignal.sigterm.watch().listen((_) => stop(0)),
      // Ignored on purpose: an SSH channel closing sends this.
      ProcessSignal.sighup.watch().listen((_) {}),
    ],
  ];

  sink
    ..writeln('karmashala_host serving on ${listener.address}')
    ..writeln('server "${settings.name}", data in $dataDirectory')
    ..writeln('pty library ${pty.library}')
    ..writeln(
      hookServer == null
          ? 'agent hooks unavailable — the line above says why'
          : 'agent hooks on port ${hookServer.port}',
    )
    ..writeln(
      mcp == null
          ? 'agent tools unavailable — the line above says why'
          : mcp.serving
          ? 'agent tools on port ${mcp.endpoint.port}'
          : 'agent tools refused — the line above says why',
    )
    ..writeln('store ${p.join(dataDirectory, kStoreFileName)}')
    ..writeln(
      automations == null
          ? 'automations unavailable — the line above says why'
          : 'automations scheduled here',
    )
    ..writeln(
      !companionServing
          ? 'companion unavailable — the line above says why'
          : companion.service == null
          ? 'companion off — remote access is switched off '
                '(companion.enabled in server.json), '
                '${companion.paired()} phone(s) paired'
          : 'companion on port ${companion.port} (bound to ${settings.bind}), '
                '${companion.paired()} phone(s) paired',
    )
    ..writeln(_localRelayLine(companionServing ? companion : null))
    // Said out loud: coming back with nothing and coming back with four dead
    // sessions are different situations.
    ..writeln(
      'restored $remembered session(s) from ${paths.sessionsDirectory}',
    );
  await sink.flush();

  final code = await stopping.future;
  // First: a turn this stop cuts off must stay recorded open.
  for (final subscription in turnFollow) {
    await subscription.cancel();
  }
  for (final subscription in subscriptions) {
    await subscription.cancel();
  }
  await listener.close();
  spools?.close();
  await hookServer?.close();
  await mcp?.close();
  await recordings.close();
  tools.close();
  await companion.close();
  agentWork.stop();
  delivery.stop();
  await git.stop();
  artifacts.close();
  await mcpApps.close();
  await files.close();
  await sessionTranscripts.close();
  await sessionRecordReadings.close();
  await terminals.dispose();
  await ssh.close();
  storeDesk.close();
  await sessionActivity.close();
  await attention.close();
  await queueEnds.cancel();
  await capacityAnnounce.cancel();
  await capacityStatus.cancel();
  capacityPump.cancel();
  await launchGate.dispose();
  await delegationStarts.cancel();
  await delegations.close();
  bot.close();
  idleSleep.close();
  handoffSweep.cancel();
  toolImageSweep.cancel();
  backups.cancel();
  failedStartSweep.cancel();
  acpTempSweep.cancel();
  await handoffDelivery.close();
  await sessionQueue.close();
  await turnSettlement.close();
  await status.close();
  // Before the sessions end: a check the shutdown kills is not a verdict.
  await statusFollow?.cancel();
  await webhooks?.close();
  await automations?.close();
  // Its links and watchers, before the sessions it hosts end; then the
  // Chrome this server launched (never one it only attached to).
  await flutter.close();
  appDiscovery.close();
  deviceClaims.close();
  // The live screens before the peers they relay and the devices they show.
  await deviceScreens.close();
  await hostMirrors.close();
  hostTunnels.closeAll();
  await peerTunnels.close();
  await devicePeers.close();
  await devices.close();
  await browser.close();
  await activity.close();
  await recording.close();
  await registry.shutdown();
  await sessionSync.close();
  await checkpoints.close();
  data.conversations.close();
  database.close();
  lock.release();
  // Last, so clients still hear every session end, and after the lock, so a
  // client that redials on the hang-up can start the next serve at once.
  // Each is half-closed and waited for: the exit leaves no disconnect
  // pending (Windows only, orderly_close.dart).
  await settleUnixSockets(log: sink.writeln);
  // Bounded: a reader that is there but not reading must not hold the exit.
  await Future.wait([
    sink.flush(),
    errSink.flush(),
  ]).timeout(const Duration(seconds: 1), onTimeout: () => const []);
  return code;
}

List<Object?> _names(List<Map<String, Object?>> schemas) => [
  for (final schema in schemas) schema['name'],
];

/// `--data-dir=<dir>`, absolute, or null when missing or empty.
String? dataDirectoryOf(List<String> args) {
  const flag = '--data-dir=';
  for (final arg in args) {
    if (!arg.startsWith(flag)) continue;
    final value = arg.substring(flag.length).trim();
    if (value.isNotEmpty) return p.absolute(value);
  }
  return null;
}
