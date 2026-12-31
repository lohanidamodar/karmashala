import 'dart:async';
import 'dart:isolate';

import 'package:agent_cli/descriptors.dart'
    show
        AgentRegistry,
        SessionStatsReader,
        StoreServerFileChange,
        TranscriptFileEdits;
import 'package:agent_cli/read.dart' show SavedReadings, TranscriptEditsReader;
import 'package:agent_cli/usage.dart' show SessionStats;

import 'saved_readings_db.dart';

/// What reads whole session records: counts, and the files they changed.
abstract interface class SessionRecordScans {
  /// The counts of [agentId]'s record at [path], or null.
  Future<SessionStats?> stats(String agentId, String path);

  /// The files [path]'s edits name; throws when it cannot be read.
  Future<List<StoreServerFileChange>> edits(String agentId, String path);

  void close();
}

/// [SessionRecordScans] on the calling isolate.
///
/// Each keeps where it stopped in a record, so a second read costs what was
/// appended. One read of a record at a time: a second asker waits for the
/// first and then reads only what came after.
class InlineRecordScans implements SessionRecordScans {
  InlineRecordScans(this.registry);

  final AgentRegistry registry;
  final _stats = <String, SessionStatsReader>{};
  final _edits = <(String, String), TranscriptEditsReader>{};
  final _running = <(String, String), Future<void>>{};

  @override
  Future<SessionStats?> stats(String agentId, String path) {
    final stats = registry.adapterFor(agentId)?.stats;
    if (stats == null) return Future.value();
    return _alone(('stats', path), () {
      final reader = _stats.putIfAbsent(agentId, stats.sessionStatsReader);
      return reader.readSessionStats(path);
    });
  }

  @override
  Future<List<StoreServerFileChange>> edits(String agentId, String path) {
    final record = registry.adapterFor(agentId)?.fileChanges;
    if (record is! TranscriptFileEdits) return Future.value(const []);
    return _alone(('edits', path), () async {
      final reader = _edits.putIfAbsent((
        agentId,
        path,
      ), () => TranscriptEditsReader(path, record.editsOnLine));
      return [
        for (final edit in await reader.read())
          StoreServerFileChange(path: edit.path, kind: edit.kind),
      ];
    });
  }

  @override
  void close() {}

  Future<T> _alone<T>((String, String) key, Future<T> Function() read) {
    final run = (_running[key] ?? Future<void>.value()).then((_) => read());
    final done = run.then((_) {}, onError: (Object _) {});
    _running[key] = done;
    unawaited(
      done.whenComplete(() {
        if (identical(_running[key], done)) _running.remove(key);
      }),
    );
    return run;
  }
}

/// [InlineRecordScans] on one long-lived isolate. A live record has reached
/// 1.2 GB, and parsing it on the server's own isolate held up every
/// terminal's keys and output for as long as it took. Reads on the calling
/// isolate only when a worker cannot be started.
class SessionRecordWorker implements SessionRecordScans {
  SessionRecordWorker({
    this.registry = AgentRegistry.builtIn,
    this.savedReadings,
    this.log,
  });

  /// The file the worker keeps what it read in (`savedReadingsFile`); null
  /// reads every record whole after a restart.
  final String? savedReadings;

  final AgentRegistry registry;
  final void Function(String message)? log;

  Isolate? _isolate;
  ReceivePort? _replies;
  Future<SendPort>? _jobs;
  final _open = <int, Completer<Object?>>{};
  var _nextId = 0;
  var _closed = false;
  InlineRecordScans? _inline;

  @override
  Future<SessionStats?> stats(String agentId, String path) async =>
      await _ask('stats', agentId, path) as SessionStats?;

  @override
  Future<List<StoreServerFileChange>> edits(
    String agentId,
    String path,
  ) async =>
      (await _ask('edits', agentId, path))! as List<StoreServerFileChange>;

  Future<Object?> _ask(String what, String agentId, String path) async {
    if (_closed) throw StateError('the record worker is closed');
    if (_inline case final inline?) return _run(inline, what, agentId, path);
    final SendPort jobs;
    try {
      jobs = await (_jobs ??= _start());
    } on Object catch (error) {
      if (_closed) rethrow;
      if (_inline == null) {
        log?.call(
          'session records: no reading worker ($error); reading on the main '
          'isolate',
        );
      }
      return _run(_inline ??= InlineRecordScans(registry), what, agentId, path);
    }
    final id = _nextId++;
    final answer = _open[id] = Completer<Object?>();
    jobs.send((id, what, agentId, path));
    return answer.future;
  }

  Future<SendPort> _start() async {
    final replies = _replies = ReceivePort('karmashala.records');
    final ready = Completer<SendPort>();
    replies.listen((Object? message) {
      switch (message) {
        case final SendPort port:
          ready.complete(port);
        case (final int id, final Object? value, null):
          _open.remove(id)?.complete(value);
        case (final int id, _, final String error):
          _open.remove(id)?.completeError(StateError(error));
        default:
          // It died (`onExit`): fail what it held; the next ask starts another.
          log?.call('session records: the reading worker exited');
          _abandon();
          if (!ready.isCompleted) {
            ready.completeError(StateError('the record worker exited'));
          }
      }
    });
    try {
      _isolate = await Isolate.spawn(
        _recordWorkerMain,
        (replies.sendPort, registry, savedReadings),
        debugName: 'karmashala.records',
        onExit: replies.sendPort,
      );
    } on Object {
      _abandon();
      rethrow;
    }
    return ready.future;
  }

  void _abandon() {
    _jobs = null;
    _isolate = null;
    _replies?.close();
    _replies = null;
    final orphaned = _open.values.toList();
    _open.clear();
    for (final answer in orphaned) {
      answer.completeError(StateError('the record worker exited mid-read'));
    }
  }

  @override
  void close() {
    _closed = true;
    _isolate?.kill(priority: Isolate.immediate);
    _abandon();
  }
}

Future<Object?> _run(
  SessionRecordScans scans,
  String what,
  String agentId,
  String path,
) => what == 'stats' ? scans.stats(agentId, path) : scans.edits(agentId, path);

void _recordWorkerMain((SendPort, AgentRegistry, String?) start) {
  final (replies, registry, saved) = start;
  if (saved != null) SavedReadings.here = SavedReadingsDb.open(saved);
  final jobs = ReceivePort('karmashala.records.jobs');
  replies.send(jobs.sendPort);
  final scans = InlineRecordScans(registry);
  jobs.listen((Object? message) async {
    if (message is! (int, String, String, String)) return;
    final (id, what, agentId, path) = message;
    try {
      replies.send((id, await _run(scans, what, agentId, path), null));
    } on Object catch (error) {
      replies.send((id, null, '$error'));
    }
  });
}
