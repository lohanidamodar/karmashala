import 'dart:async';
import 'dart:typed_data';

import 'package:agent_cli/descriptors.dart';
import 'package:karmashala_agent_status/karmashala_agent_status.dart';
import 'package:karmashala_automations/store.dart' show CheckoutRows;
import 'package:karmashala_core/util.dart';
import 'package:karmashala_session_engine/karmashala_session_engine.dart';
import 'package:karmashala_store/database.dart';

import '../acp/acp_session_runtime.dart';
import '../domain/host_session.dart';
import '../domain/hosted_process.dart';
import '../domain/screen_session.dart';
import '../domain/session_registry.dart';
import '../hooks/hook_body.dart';
import '../ssh/ssh_domain.dart';
import 'package:karmashala_host_protocol/protocol.dart';
import 'package:karmashala_session_engine/store.dart';

/// How often the daemon reads the screens of the agents it holds. The app's
/// registry cycled at the same pace: a status badge is what somebody is
/// looking at.
const Duration kDaemonStatusInterval = Duration(milliseconds: 1200);

/// **What the agent in each session this host holds is doing**, kept here —
/// not in whichever app happens to be open. Every hook the host takes and every
/// screen it holds goes through [HostedStatusKeeper] (the agent's adapter's
/// rules, hooks first); each change is published to watchers and on
/// [changes], for the companion, automations and `session_answer`.
///
/// Only sessions whose host id is a row's (`karmashala_<rowId>`) and whose row
/// names an agent installation are kept: a check the daemon runs has no
/// agent to read. An agent on an SSH box (slice 5d) is read the same way,
/// off the server's copy of its screen ([remoteScreens]) and the hooks its
/// box's host relays.
class DaemonAgentStatus {
  DaemonAgentStatus({
    required this.registry,
    required AppDatabase database,
    required this.publish,
    AgentRegistry agents = AgentRegistry.builtIn,
    Clock clock = const SystemClock(),
    this.interval = kDaemonStatusInterval,
    this.remoteScreens,
  }) : keeper = HostedStatusKeeper(agents: agents, clock: clock),
       _sessions = SessionDao(database),
       _checkouts = CheckoutRows(database);

  final SessionRegistry registry;

  /// Tells watchers a session's status moved — `HostedAgentStatus.toJson` —
  /// or, with null, that it is no longer kept.
  final void Function(String sessionId, Map<String, Object?>? status) publish;
  final Duration interval;

  /// The server's copies of the sessions on SSH boxes, read like its own.
  final Iterable<ScreenSession> Function()? remoteScreens;
  final HostedStatusKeeper keeper;
  final SessionDao _sessions;
  final CheckoutRows _checkouts;
  final _changes = StreamController<HostedAgentStatus>.broadcast(sync: true);

  /// Host ids already found to be no agent's row, so a check session is not
  /// looked up on every tick.
  final _notAgentRows = <String>{};
  Timer? _timer;

  /// Each status that moved, as it moves.
  Stream<HostedAgentStatus> get changes => _changes.stream;

  /// What the agent in the row [sessionId] is doing, while this host holds it.
  HostedAgentStatus? statusOf(String sessionId) => keeper.statusOf(sessionId);

  /// Reads and publishes the current PTY status before a guarded input write.
  HostedAgentStatus? refreshTerminalStatus(String sessionId) {
    final screen = liveScreenOf(sessionId);
    if (screen != null &&
        screen is! AcpSessionRuntime &&
        _rowOf(screen.id) == sessionId) {
      final tail = screen.tailText(keeper.scanLinesFor(sessionId));
      _announce(keeper.screen(sessionId, tail));
    }
    return statusOf(sessionId);
  }

  /// Every status kept, as a watcher that has just arrived is sent them.
  List<Map<String, Object?>> snapshot() => [
    for (final status in keeper.snapshot()) status.toJson(),
  ];

  /// The agent row [sessionId] runs: the keeper's word, else its
  /// installation's, for a row the keeper has not taken up yet.
  AgentDescriptor? installedAgentOf(String sessionId) {
    var agentId = keeper.agentOf(sessionId);
    if (agentId == null) {
      final row = _sessions.getById(sessionId);
      agentId = row == null
          ? null
          : _checkouts.installation(row.agentInstallationId)?.agentId;
    }
    return agentId == null ? null : keeper.agents.byId(agentId);
  }

  /// A menu or dialog drawn on row [sessionId]'s screen now, whatever its
  /// status says; never a question's rows read as one.
  AgentScreenMenu? menuDrawnOn(String sessionId) {
    if (statusOf(sessionId)?.report.hasOpenQuestion ?? false) return null;
    final support = installedAgentOf(sessionId)?.menus;
    final rows = liveScreenOf(sessionId)?.tailText(kMenuScreenRows);
    if (support == null || rows == null) return null;
    return readScreenMenu(rows, support);
  }

  /// The running session this host holds for the row [sessionId], or null.
  HostSession? runningSessionOf(String sessionId) {
    final session = registry.find(hostSessionIdOf(sessionId));
    if (session == null || session.lifecycle.hasEnded) return null;
    return session;
  }

  /// The running ACP runtime this host holds for the row [sessionId], or null.
  AcpSessionRuntime? acpRuntimeOf(String sessionId) {
    final runtime = registry.findAcp(hostSessionIdOf(sessionId));
    if (runtime == null || runtime.lifecycle.hasEnded) return null;
    return runtime;
  }

  /// Whether this server itself runs row [sessionId]'s agent: in one of its
  /// PTYs, or over ACP. Not a session on an SSH box.
  bool runsHere(String sessionId) =>
      runningSessionOf(sessionId) != null || acpRuntimeOf(sessionId) != null;

  /// Whether the server holds row [sessionId]'s agent — one of its own
  /// PTYs or ACP runtimes, or a session on an SSH box it keeps a copy of
  /// (slice 5d).
  bool holds(String sessionId) => liveScreenOf(sessionId) != null;

  /// The screen of row [sessionId]'s running agent: one of this host's own
  /// PTYs, its ACP runtime's rendered conversation, or its copy of a session
  /// on an SSH box. Null when none runs it.
  ScreenSession? liveScreenOf(String sessionId) {
    final own = runningSessionOf(sessionId) ?? acpRuntimeOf(sessionId);
    if (own != null) return own;
    final id = hostSessionIdOf(sessionId);
    for (final screen in remoteScreens?.call() ?? const <ScreenSession>[]) {
      if (screen.id == id && !screen.lifecycle.hasEnded) return screen;
    }
    return null;
  }

  /// Types [bytes] into row [sessionId]'s agent as the server, past every
  /// client's write token: its own PTY, or a box session over the server's
  /// own link. False when neither can take them.
  bool typeAsServer(String sessionId, List<int> bytes) {
    if (bytes.isEmpty) return false;
    return switch (liveScreenOf(sessionId)) {
      final HostSession own => own.typeAsHost(Uint8List.fromList(bytes)),
      final RemoteSession box => box.type(bytes),
      _ => false,
    };
  }

  void start() {
    tick();
    _timer ??= Timer.periodic(interval, (_) => tick());
  }

  Future<void> close() async {
    _timer?.cancel();
    _timer = null;
    await _changes.close();
  }

  /// One pass: starts keeping each running agent session, reads each screen,
  /// and lets go of what has ended. An ACP session has no screen to read:
  /// its agent's word arrives through [report].
  void tick() {
    final running = <String>{};
    for (final process in registry.processes) {
      if (process.lifecycle.hasEnded) continue;
      final rowId = _rowOf(process.id);
      if (rowId == null) continue;
      running.add(rowId);
      if (process is AcpProcess) continue;
      final tail = process.screen.tailText(keeper.scanLinesFor(rowId));
      _announce(keeper.screen(rowId, tail));
    }
    for (final screen in remoteScreens?.call() ?? const <ScreenSession>[]) {
      if (screen.lifecycle.hasEnded) continue;
      final rowId = _rowOf(screen.id);
      if (rowId == null) continue;
      running.add(rowId);
      final tail = screen.tailText(keeper.scanLinesFor(rowId));
      _announce(keeper.screen(rowId, tail));
    }
    for (final rowId in keeper.tracked.toList()) {
      if (running.contains(rowId)) continue;
      keeper.forget(rowId);
      publish(rowId, null);
    }
  }

  /// Whether a hook fired in row [sessionId]'s pane about [conversationId]
  /// is its agent's own, not an agent it ran (`HostedStatusKeeper`).
  bool ownsConversation(String sessionId, String conversationId) =>
      keeper.ownsConversation(sessionId, conversationId);

  /// Folds in one hook the host took: the pane it names when its own agent
  /// fired it, else the row whose conversation it is about.
  void hook(AgentHookEvent hook) {
    final body = hookBodyJson(hook);
    final report = keeper.classify(
      agentId: hook.agent,
      event: hook.event,
      body: body,
      receivedAt: hook.receivedAt,
    );
    final named = hook.sessionHeader;
    String? rowId;
    if (named != null && runningSessionOf(named) != null) {
      rowId = _rowOf(hostSessionIdOf(named));
    }
    if (rowId != null && !keeper.ownsConversation(rowId, report.sessionId)) {
      rowId = null;
    }
    rowId ??= keeper.sessionForConversation(hook.agent, report.sessionId);
    if (rowId == null) return;
    _announce(keeper.hookLanded(rowId, report, body: body));
  }

  /// What the agent of row [sessionId] said of itself over its protocol
  /// (`AgentStatusSource.protocol`), from the ACP runtime that holds it.
  void report(
    String sessionId,
    AgentStatusReport report, {
    AgentQuestionSet? question,
  }) {
    final rowId = _rowOf(hostSessionIdOf(sessionId));
    if (rowId == null) return;
    _announce(keeper.report(rowId, report, question: question));
  }

  void _announce(HostedAgentStatus? status) {
    if (status == null) return;
    publish(status.sessionId, status.toJson());
    if (!_changes.isClosed) _changes.add(status);
  }

  /// The row a host session runs, starting to keep it — or null for one that
  /// is no agent's row.
  String? _rowOf(String hostSessionId) {
    if (_notAgentRows.contains(hostSessionId)) return null;
    const prefix = 'karmashala_';
    if (!hostSessionId.startsWith(prefix)) {
      _notAgentRows.add(hostSessionId);
      return null;
    }
    // Row ids are UUIDs, which the host id's sanitising leaves alone; the
    // round trip below refuses anything it did not.
    final candidate = hostSessionId.substring(prefix.length);
    if (keeper.isTracked(candidate)) return candidate;
    final row = _sessions.getById(candidate);
    final agentId = row == null
        ? null
        : _checkouts.installation(row.agentInstallationId)?.agentId;
    if (row == null ||
        agentId == null ||
        hostSessionIdOf(row.id) != hostSessionId) {
      // Not remembered for a missing row: the app writes the row before it
      // opens the session, but a restarted host may read it back first.
      if (row != null) _notAgentRows.add(hostSessionId);
      return null;
    }
    keeper.track(
      row.id,
      agentId: agentId,
      conversationId: row.externalSessionId,
    );
    return row.id;
  }
}
