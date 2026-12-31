import 'dart:async';
import 'dart:math' as math;

import 'package:agent_cli/descriptors.dart';
import 'package:agent_cli/process.dart';
import 'package:agent_cli/read.dart';
import 'package:karmashala_core/util.dart';
import 'package:karmashala_environments/store.dart'
    show ExecutionEnvironmentDao;
import 'package:karmashala_session/session.dart';
import 'package:karmashala_session_engine/karmashala_session_engine.dart'
    show hostSessionIdOf;
import 'package:karmashala_store/database.dart';

import '../data/data_service.dart';
import '../domain/screen_session.dart';
import '../domain/session_registry.dart';
import '../domain/uuid.dart';
import 'package:karmashala_host_protocol/protocol.dart' show AgentHookEvent;
import 'pane_source.dart';
import '../wsl/wsl_running.dart';
import 'directory_attribution.dart';
import 'launched_attribution.dart';
import 'session_adoption.dart';
import 'session_open_files.dart';
import 'session_sync_rows.dart';
import 'store_session_scan.dart';
import 'title_sync.dart';

/// How often the server looks at its agents' stores for what its session
/// rows are missing — the app's store slot's pace.
const Duration kSessionSyncInterval = Duration(seconds: 10);

/// How often one machine's processes are looked inside while a session row
/// there waits for its conversation: a `wsl.exe` start, so not every pass.
const Duration kOpenFilesInterval = Duration(seconds: 30);

/// **The session rows' agent-side facts, kept by the server** (slice 2b):
/// the title an agent gave its conversation ([TitleSync]), the conversation
/// a launched session is on when its agent takes no id ([LaunchedAttribution],
/// [DirectoryAttribution]), and a session a person started by hand in a
/// client's pane ([SessionAdoption]). Every write goes through the data
/// service, so every client is told the row.
///
/// Runs on its own timer: cheap `wantsStoreSweep` checks first, then at most
/// one store scan per pass, on a worker isolate. Takes every agent hook the
/// server receives ([hook]) and reads the server's own terminal panes as
/// facts ([panes], told of a change through [panesChanged]).
class DaemonSessionSync {
  DaemonSessionSync({
    required AppDatabase database,
    required DataService data,
    required this.registry,
    this.panes = const NoPanes(),
    Future<List<CliStore>> Function()? locateStores,
    StoreScan? scan,
    this.agents = AgentRegistry.builtIn,
    Clock clock = const SystemClock(),
    String Function()? newId,
    this.interval = kSessionSyncInterval,
    this.openFiles,
    this.openFilesEvery = kOpenFilesInterval,
    this.wsl,
    String? savedReadings,
    void Function(String message)? log,
  }) : rows = SessionSyncRows(database, data, log: log),
       _clock = clock,
       _log = log {
    final locate =
        locateStores ?? _machineStores(database, wsl ?? WslRunning());
    _scanner = scan == null
        ? StoreSessionScanner(
            locate: locate,
            savedReadings: savedReadings,
            log: log,
          )
        : null;
    _scan = scan ?? _scanner!.scan;
    adoption = SessionAdoption(
      rows: rows,
      newId: newId ?? newUuid,
      clock: clock,
      agents: agents,
    );
    titles = TitleSync(rows: rows, agents: agents, isRunning: _runsNow);
    launched = LaunchedAttribution(rows: rows, agents: agents, log: log);
    directories = DirectoryAttribution(
      rows: rows,
      agents: agents,
      locateStores: locate,
      readTail: _tailOf,
    );
    adoption.observePanes(panes.all);
  }

  final SessionRegistry registry;
  final AgentRegistry agents;
  final Duration interval;
  final SessionSyncRows rows;

  /// The server's terminal panes, as facts.
  final PaneSource panes;
  late final SessionAdoption adoption;
  late final TitleSync titles;
  late final LaunchedAttribution launched;
  late final DirectoryAttribution directories;

  /// Looks inside the machine a waiting row's agent runs on for the
  /// transcripts its process holds open — the one answer that needs no hook.
  /// Null looks nowhere.
  final SessionOpenFiles? openFiles;

  /// Which distributions run: only those are looked into.
  final WslRunning? wsl;

  /// How often one environment is looked inside while a row there waits.
  final Duration openFilesEvery;
  final Map<String, DateTime> _openFilesAt = {};
  final Clock _clock;
  final void Function(String message)? _log;

  StoreSessionScanner? _scanner;
  late final StoreScan _scan;
  Timer? _timer;
  Future<int>? _passing;
  var _closed = false;

  /// The tails the current pass took, by pane.
  Map<String, List<String>> _tails = const {};

  /// Passes run, and store scans they bought — the cost claims.
  int passes = 0;
  int scans = 0;

  /// This machine's stores and those of the environments it records, each
  /// reached the way the conversation index reaches them.
  static Future<List<CliStore>> Function() _machineStores(
    AppDatabase database,
    WslRunning wsl,
  ) {
    final environments = ExecutionEnvironmentDao(database);
    final locator = RunningStoreLocator(
      wsl: wsl,
      runnerFor: (id) => const CommandRunnerFactory().forEnvironment(
        environments.getById(id) ??
            localHostEnvironment(DateTime.now().toUtc()),
      ),
    );
    return () => locator.locate(environments.getAll());
  }

  void start() {
    if (_closed) return;
    _timer ??= Timer.periodic(interval, (_) => unawaited(pass()));
  }

  Future<void> close() async {
    _closed = true;
    _timer?.cancel();
    _timer = null;
    try {
      await _passing;
    } on Object {
      // Closing: a pass that failed has nothing left to say.
    }
    _scanner?.close();
    rows.close();
  }

  /// The server's panes moved (a terminal started, ran a command, moved
  /// folder or ended): what each pane's shell ran is noticed now. All in
  /// memory.
  void panesChanged() {
    if (_closed) return;
    adoption.observePanes(panes.all);
  }

  /// One hook the server received: a conversation of an agent in a pane it
  /// may not know about — a session a person started by hand. Synchronous
  /// and cheap. Never throws.
  void hook(AgentHookEvent hook) {
    if (_closed) return;
    try {
      final descriptor = agents.adapterFor(hook.agent)?.descriptor;
      final spec = descriptor?.hooks;
      if (descriptor == null || spec == null) return;
      final conversationId = hookStringAt(spec.sessionIdPath, hook.body);
      // A hook from a pane that runs a row of ours is that row's, and names
      // the conversation it is on when the row has not learned one.
      final pane = hook.sessionHeader;
      if (pane != null && rows.sessions.getById(pane) != null) {
        launched.hookNamed(pane, conversationId);
        return;
      }
      adoption.hook(
        agentId: descriptor.id,
        conversationId: conversationId,
        cwd: spec.cwdPath.isEmpty ? '' : hookStringAt(spec.cwdPath, hook.body),
      );
    } on Object catch (error) {
      _log?.call('session sync: adoption from a hook failed ($error)');
    }
  }

  /// One pass: the screens the clients sent, directory attribution, then —
  /// only when a row or pane waits for one — one store scan shared by
  /// adoption, launched attribution and the title sync, in that order
  /// (attribution learns an id; the title sync can only match one). Ends by
  /// asking the clients for the tails the next pass reads. One at a time.
  Future<int> pass() {
    if (_closed) return Future.value(0);
    return _passing ??= _pass().whenComplete(() => _passing = null);
  }

  Future<int> _pass() async {
    passes++;
    var wrote = 0;
    try {
      adoption.observePanes(panes.all);
      _tails = _readTails();
      adoption.armFromScreens(_tails);
      if (directories.wantsStoreSweep) wrote += await directories.attribute();
      if (_closed) return wrote;
      if (launched.wantsStoreSweep) await _lookInside();
      if (_closed) return wrote;
      if (adoption.wantsStoreSweep ||
          launched.wantsStoreSweep ||
          titles.wantsStoreSweep) {
        final pass = StoreScanPass(_scan);
        List<DetectedSession>? detected;
        try {
          scans++;
          detected = await pass.read();
        } on Object catch (error) {
          // A store we cannot read is the same answer as one with nothing in
          // it — never a reason to change a row.
          _log?.call('session sync: the store scan failed ($error)');
        }
        if (detected != null && !_closed) {
          wrote += adoption.sweep(detected);
          wrote += launched.attribute(detected);
          wrote += titles.sync(detected);
        }
      }
    } on Object catch (error) {
      _log?.call('session sync: a pass failed ($error)');
    } finally {
      _tails = const {};
    }
    return wrote;
  }

  /// Tells [launched] what each waiting row's process holds open, one look per
  /// environment at most every [openFilesEvery]. A machine that cannot be
  /// looked inside, or does not answer, leaves it to the hooks.
  Future<void> _lookInside() async {
    final look = openFiles;
    if (look == null) return;
    final environments = rows.environments();
    final now = _clock.nowUtc();
    for (final MapEntry(key: environmentId, value: sessionIds)
        in launched.waitingByEnvironment().entries) {
      final environment = environments[environmentId];
      if (environment == null) continue;
      if (!(await wsl?.mayReach(environment) ?? true)) continue;
      final last = _openFilesAt[environmentId];
      if (last != null && now.difference(last) < openFilesEvery) continue;
      _openFilesAt[environmentId] = now;
      try {
        final open = await look(environment, sessionIds);
        if (open == null) continue;
        for (final id in sessionIds) {
          launched.holding(id, open[id] ?? const {});
        }
      } on Object catch (error) {
        _log?.call(
          'session sync: could not read what $environmentId sessions hold '
          'open ($error)',
        );
      }
    }
  }

  /// The bottom rows this pass reads, read off the server's own screens:
  /// those of panes a screen could arm, and those of rows waiting for
  /// directory attribution that no session of their own holds.
  Map<String, List<String>> _readTails() {
    final wanted = <String, int>{
      for (final paneId in adoption.screenCandidates)
        paneId: adoption.screenLines,
    };
    for (final row in directories.waitingRows()) {
      final paneId = row.paneId;
      if (paneId == null || _hosted(row) != null) continue;
      wanted[paneId] = math.max(wanted[paneId] ?? 0, directories.tailLines);
    }
    return {
      for (final MapEntry(key: paneId, value: lines) in wanted.entries)
        if (lines > 0) paneId: ?panes.tailOf(paneId, lines),
    };
  }

  /// The screen [row] runs on: its own session's for a row the server hosts,
  /// else the pane's it runs in, read this pass.
  List<String> _tailOf(Session row, int lines) {
    final hosted = _hosted(row);
    if (hosted != null) return hosted.tailText(lines);
    final paneId = row.paneId;
    final tail = paneId == null ? null : _tails[paneId];
    if (tail == null) return const [];
    return tail.length <= lines ? tail : tail.sublist(tail.length - lines);
  }

  /// The screen of [row]'s own process here, a PTY's or an ACP runtime's.
  ScreenSession? _hosted(Session row) =>
      registry.findProcess(hostSessionIdOf(row.id))?.screen;

  /// Whether [row]'s agent runs now: a host session of it runs here, or its
  /// pane is live and running what it launched.
  bool _runsNow(Session row) {
    final hosted = _hosted(row);
    if (hosted != null && !hosted.lifecycle.hasEnded) return true;
    final paneId = row.paneId;
    if (paneId == null) return false;
    final pane = adoption.pane(paneId);
    return pane != null && pane.live && pane.hostsLaunchedSession;
  }
}

/// The string at [path] in a hook's JSON [body], or `''` for anything else.
/// A list's first string is its value: some agents report the directories
/// they work in as a list, the first being the one.
String hookStringAt(List<String> path, Object? body) {
  Object? value = body;
  for (final segment in path) {
    if (value is Map) {
      value = value[segment];
    } else if (value is List) {
      final index = int.tryParse(segment);
      if (index == null || index < 0 || index >= value.length) return '';
      value = value[index];
    } else {
      return '';
    }
  }
  if (value is String) return value;
  if (value is List && value.isNotEmpty && value.first is String) {
    return value.first as String;
  }
  return '';
}
