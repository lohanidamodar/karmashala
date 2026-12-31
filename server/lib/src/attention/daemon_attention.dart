import 'dart:async';

import 'package:agent_cli/descriptors.dart';
import 'package:agent_cli/discovery.dart' show AgentInstallation;
import 'package:agent_cli/read.dart' show ImportedSession;
import 'package:karmashala_agent_reporting/hooks.dart';
import 'package:karmashala_agent_reporting/status.dart';
import 'package:karmashala_agent_status/karmashala_agent_status.dart'
    show HostedAgentStatus, ToolAskTracker;
import 'package:karmashala_core/util.dart';
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_notifications/attention.dart';
import 'package:karmashala_notifications/persistence.dart'
    show NotificationSettingsRepository;
import 'package:karmashala_notifications/watched.dart';
import 'package:karmashala_session/events.dart'
    show FollowUp, FollowUpResolution;
import 'package:karmashala_session/session.dart';
import 'package:karmashala_session_engine/store.dart';
import 'package:karmashala_store/database.dart';

import '../data/data_service.dart';
import 'package:karmashala_host_protocol/protocol.dart' show AgentHookEvent;
import '../hooks/hook_body.dart';
import '../status/daemon_agent_status.dart';
import 'server_attention.dart';
import 'server_session_status.dart';
import 'watched_sessions.dart';

/// The server's session status and attention, put together over its store
/// (slice 5c): the hooks it takes ([hook]), its own reading of the agents it
/// runs ([DaemonAgentStatus]), the agents' transcripts on this machine, and
/// the data service every client is told through. `serve` builds one and
/// sets it as the data service's `attentionWork`.
class DaemonAttention {
  DaemonAttention({
    required AppDatabase database,
    required DataService data,
    required DaemonAgentStatus agentStatus,
    Future<Map<String, String>> Function()? transcripts,
    Future<bool> Function(String path)? mayRead,
    AgentRegistry agents = AgentRegistry.builtIn,
    Clock clock = const SystemClock(),
    void Function(List<InboxItem> items)? onNewItems,
    void Function(String sessionId)? onApprovalRequested,
    void Function()? onStatusMoved,
    void Function(String message)? log,
    Duration statusInterval = kStatusCycleInterval,
    Duration pollInterval = kAttentionPollInterval,
    Duration Function()? quietAfter,
  }) : _data = data,
       _database = database,
       _clock = clock,
       _agentStatus = agentStatus,
       _sessions = SessionDao(database),
       _followUps = FollowUpDao(database) {
    _archived.addAll([
      for (final row in _sessions.getAll())
        if (row.isArchived) row.id,
    ]);
    receiver = AgentHookReceiver(
      registry: agents,
      reports: hookReports,
      clock: clock,
    );
    watched = WatchedSessions(
      rows: _StoreRows(database, data),
      hookReports: hookReports,
      clock: clock,
      isRunningOnHost: (id) => agentStatus.holds(id),
      transcriptPathFor: (id) => status.transcriptPathForOpenId(id),
    );
    status = ServerSessionStatus(
      statusService: AgentStatusService(
        registry: agents,
        hookReports: hookReports,
        clock: clock,
      ),
      agents: agents,
      loadSessions: watched.load,
      clock: clock,
      resolveTranscripts: transcripts,
      mayRead: mayRead,
      visibleSessionIds: () => attention.lookingAt,
      heldByHost: (session) => agentStatus.holds(session.openId),
      hostStatusFor: (session) => agentStatus.statusOf(session.openId),
      interval: statusInterval,
      log: log,
      toolAsks: ToolAskTracker(agents: agents),
      quietAfter: quietAfter,
      quietExempt: _waitsOnOthers,
      onQuiet: _wentQuiet,
    );
    attention = ServerAttention(
      status: status,
      tell: data.announce,
      clock: clock,
      followUps: _openFollowUps,
      resolveFollowUp: (rowId) => data.applyAsServer(
        FollowUpResolve(rowId, FollowUpResolution.dismissed),
      ),
      sessionOf: _watchedSessionOf,
      windows: () => data.subscriberCount,
      pollInterval: pollInterval,
      onNewItems: onNewItems,
      onApprovalRequested: onApprovalRequested,
      onStatusMoved: onStatusMoved,
      endedSessions: watched.ended,
      archivedSessions: () => _archived,
    );
    _agentStatuses = agentStatus.changes.listen(_hostStatusMoved);
    data.addChangeListener(_rowsMoved);
  }

  final DataService _data;
  final AppDatabase _database;
  final Clock _clock;
  final DaemonAgentStatus _agentStatus;
  final SessionDao _sessions;
  final FollowUpDao _followUps;

  /// The archived rows, kept from what the data service tells.
  final Set<String> _archived = {};

  /// The latest hook per agent session, as the server took them.
  final AgentHookReports hookReports = AgentHookReports();
  late final AgentHookReceiver receiver;
  late final WatchedSessions watched;
  late final ServerSessionStatus status;
  late final ServerAttention attention;
  late final StreamSubscription<HostedAgentStatus> _agentStatuses;
  var _followUpsDue = false;

  /// Each hook's report as it is read — what moves an external row's lifecycle.
  void Function(AgentHookEvent hook, AgentStatusReport report)? onReport;

  void start() => attention.start();

  Future<void> close() async {
    _data.removeChangeListener(_rowsMoved);
    await _agentStatuses.cancel();
    await attention.close();
  }

  /// One hook the server took, folded in now: the report the agent's
  /// adapter reads off it, then the session it names.
  void hook(AgentHookEvent hook) {
    final body = hookBodyJson(hook);
    final report = receiver.handle(
      agentId: hook.agent,
      event: hook.event,
      body: body,
      observedAt: hook.receivedAt,
    );
    onReport?.call(hook, report);
    if (report.sessionId.isEmpty) return;
    // Before the status is recomposed, so a prompt reads the call it is for.
    status.toolAsks?.hook(
      agentId: hook.agent,
      event: hook.event,
      body: body,
      report: report,
    );
    status.hookReported(AgentSessionKey(report.agentId, report.sessionId));
  }

  void _hostStatusMoved(HostedAgentStatus moved) =>
      status.hostStatusMoved(moved.sessionId);

  /// A write the data service told: rows the watch set is chosen from, or
  /// the follow-ups the inbox files, may have moved.
  void _rowsMoved(List<DataChange> changes) {
    var rows = false;
    var followUps = false;
    for (final change in changes) {
      switch (change) {
        case FollowUpChanged():
          followUps = true;
        case SessionRowChanged(:final session):
          if (session.isArchived) {
            _archived.add(session.id);
          } else {
            _archived.remove(session.id);
          }
          watched.sessionMoved(session.id);
          followUps = true;
        case SessionRowRemoved(:final id):
          _archived.remove(id);
          watched.sessionMoved(id);
          followUps = true;
        case ImportedChanged() || ImportedRemoved():
          rows = true;
        case InstallationChanged() || InstallationRemoved():
          rows = true;
        default:
          break;
      }
    }
    if (rows) watched.invalidate();
    if (followUps && !_followUpsDue) {
      // One read per turn, however many rows it wrote.
      _followUpsDue = true;
      scheduleMicrotask(() {
        _followUpsDue = false;
        attention.followUpsMoved();
      });
    }
  }

  List<InboxItem> _openFollowUps() {
    final open = _followUps.open();
    if (open.isEmpty) return const [];
    final agentOf = _agentOf();
    return [
      for (final followUp in open)
        if (!_archived.contains(followUp.sessionId))
          ?_followUpItem(followUp, agentOf),
    ];
  }

  InboxItem? _followUpItem(FollowUp followUp, Map<String, String> agentOf) {
    final session = _sessions.getById(followUp.sessionId);
    return followUpInboxItem(
      followUp,
      session,
      agentId: session == null
          ? ''
          : agentOf[session.agentInstallationId] ?? '',
    );
  }

  Map<String, String> _agentOf() => {
    for (final installation in _data.installations)
      installation.id: installation.agentId,
  };

  /// Files what happened to row [sessionId]'s turn that the session host's
  /// stop cut off ([detail]); nothing for a row that is gone.
  void turnCutOff(String sessionId, String detail) {
    final session = _watchedSessionOf(sessionId);
    if (session == null) return;
    attention.raise(
      InboxItem(
        session: session,
        kind: InboxItemKind.turnCutOff,
        at: DateTime.now().toUtc(),
        detail: detail,
      ),
    );
  }

  /// Files that row [sessionId], which a person started, waits for a
  /// concurrency slot, and why.
  void waitingForSlot(String sessionId, String reason) {
    final session = _watchedSessionOf(sessionId);
    if (session == null) return;
    attention.raise(
      InboxItem(
        session: session,
        kind: InboxItemKind.waitingForSlot,
        at: DateTime.now().toUtc(),
        detail: reason,
      ),
    );
  }

  /// Takes row [sessionId]'s wait for a slot off the inbox: it started, or
  /// the wait was cancelled.
  void slotWaitOver(String sessionId) {
    final session = _watchedSessionOf(sessionId);
    if (session == null) return;
    final id = InboxItem.idFor(InboxItemKind.waitingForSlot, session.key);
    if (!attention.snapshot.inbox.items.any((item) => item.id == id)) return;
    attention.handle(InboxDismiss(id), null);
  }

  /// Whether [session] waits on something other than itself: a sub-session
  /// at work or asking, or a usage limit whose reset is known.
  bool _waitsOnOthers(WatchedSession session) {
    if (usageLimitOf(session.openId) != null) return true;
    for (final row in _sessions.childrenOf(session.openId)) {
      if (row.isArchived) continue;
      switch (status.reportForOpenId(row.id)?.status) {
        case AgentActivityStatus.working ||
            AgentActivityStatus.awaitingApproval:
          return true;
        default:
      }
    }
    return false;
  }

  /// Files a quiet spell's one inbox item, when notifications are on.
  void _wentQuiet(SessionStatusEntry entry) {
    final since = entry.report.quietSince;
    if (since == null) return;
    final settings = NotificationSettingsRepository(
      read: _database.readMetadata,
      write: (_, _) {},
    ).load();
    if (!settings.enabled) return;
    final now = _clock.nowUtc();
    final minutes = now.difference(since).inMinutes;
    attention.raise(
      InboxItem(
        session: entry.session,
        kind: InboxItemKind.wentQuiet,
        at: now,
        detail: [
          'Nothing new for ${minutes < 1 ? 'under a minute' : '${minutes}m'}',
          ?entry.report.working?.word ?? entry.report.detail,
        ].join(' · '),
      ),
    );
  }

  /// Row [sessionId] in the inbox's terms, keyed as its hooks key it.
  WatchedSession? _watchedSessionOf(String sessionId) {
    final session = _sessions.getById(sessionId);
    if (session == null) return null;
    final agentId = _agentOf()[session.agentInstallationId];
    final external = session.externalSessionId;
    return WatchedSession(
      key: AgentSessionKey(
        agentId ?? 'unknown',
        external == null || external.isEmpty ? session.id : external,
      ),
      label: session.title,
      openId: session.id,
      imported: false,
    );
  }

  /// What session [sessionId] asks of a person now, in a phone's words
  /// (`needs_approval`, `failed`), or null.
  String? attentionOf(String sessionId) {
    for (final waiting in attention.waiting) {
      if (waiting.session.openId != sessionId) continue;
      return switch (waiting.kind) {
        AttentionKind.needsInput => 'needs_approval',
        AttentionKind.failed => 'failed',
      };
    }
    return null;
  }

  /// The words for a usage limit [sessionId] hit, while its item is unseen.
  String? usageLimitOf(String sessionId) {
    for (final item in attention.inbox.pending) {
      if (item.kind == InboxItemKind.usageLimit &&
          item.session.openId == sessionId) {
        return item.detail;
      }
    }
    return null;
  }

  /// Whether the server runs row [sessionId]'s agent itself.
  bool runs(String sessionId) => _agentStatus.holds(sessionId);
}

/// The watch set's rows, read from the server's store.
class _StoreRows implements WatchedRows {
  _StoreRows(AppDatabase database, this._data)
    : _sessions = SessionDao(database),
      _imported = ImportedSessionDao(database);

  final SessionDao _sessions;
  final ImportedSessionDao _imported;
  final DataService _data;

  @override
  List<Session> sessions() => _sessions.getAll();

  @override
  Session? session(String id) => _sessions.getById(id);

  @override
  List<ImportedSession> imported() => _imported.getAll();

  @override
  List<AgentInstallation> installations() => _data.installations;
}
