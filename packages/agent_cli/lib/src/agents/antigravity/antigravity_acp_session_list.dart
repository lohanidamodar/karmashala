import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../environments/environment_kind.dart';
import '../../environments/environment_path.dart';
import '../../process/command_runner.dart';
import '../../process/command_runner_factory.dart';
import '../../process/process_handle.dart';
import '../adapter/store_server_launch.dart';
import '../domain/agent_version_reading.dart' show compareAgentVersions;

/// One conversation `agy acp`'s `session/list` names.
class AntigravityListedSession {
  const AntigravityListedSession({
    required this.sessionId,
    required this.cwd,
    this.title,
    this.updatedAt,
  });

  final String sessionId;

  /// Where agy says it ran, in the environment's own spelling.
  final String cwd;

  /// agy's own generated title — not a name a person gave it.
  final String? title;
  final DateTime? updatedAt;
}

/// Opens one `agy acp` for [launch], from [directory], and answers its
/// stdio; a test hands back a scripted process instead.
typedef AntigravityAcpConnect =
    Future<ProcessHandle> Function(StoreServerLaunch launch, String directory);

/// **Antigravity's conversations, as agy itself lists them over ACP** —
/// `initialize`, then `session/list` — in place of reading its private
/// store. The supported way to ask agy, where the store reader is only a
/// read-only fallback.
///
/// What agy 1.5.21 does, read live on 2026-12-02: `session/list` answers
/// `{sessionId, cwd, title, updatedAt}` for every conversation with a turn,
/// ignores a `cwd` filter, and sends no cursor. An old conversation that
/// recorded no workspace reads as the directory the server was started in,
/// so it is started in a scratch folder and anything listed there is left
/// out rather than filed under it.
///
/// **It costs a process**, so it is asked at most once per [freshFor] per
/// environment, and after a failure not again for [backoff]; between them
/// the last list answers. A release older than the launch's
/// `AcpStoreListing.since`, whether discovery or the server itself says so,
/// is never asked.
class AntigravityAcpSessionList {
  AntigravityAcpSessionList({
    AntigravityAcpConnect? connect,
    this.runnerFactory = const CommandRunnerFactory(),
    this.freshFor = const Duration(minutes: 10),
    this.backoff = const Duration(minutes: 30),
    this.timeout = const Duration(seconds: 20),
    DateTime Function()? now,
  }) : _connect = connect,
       _now = now ?? DateTime.now;

  final CommandRunnerFactory runnerFactory;
  final Duration freshFor;
  final Duration backoff;

  /// How long one start, handshake and listing may take.
  final Duration timeout;
  final AntigravityAcpConnect? _connect;
  final DateTime Function() _now;

  final Map<String, _Listed> _byEnvironment = {};
  final Map<String, Future<List<AntigravityListedSession>?>> _inFlight = {};

  /// How many times a process was started, over this list's life.
  int asked = 0;

  /// Why each environment last could not be listed, in words.
  final Map<String, String> lastFailureByEnvironment = {};

  /// The conversations [launch]'s agy lists, or null when it cannot be asked
  /// now — too old, failed lately, or not answering — and the store reader
  /// should answer instead.
  Future<List<AntigravityListedSession>?> list(StoreServerLaunch launch) {
    final listing = launch.acpListing;
    if (listing == null) return Future.value();
    final key = '${launch.environmentId}|${launch.executable}';
    final version = listing.version;
    if (version == null || !_newEnough(version, listing.since)) {
      lastFailureByEnvironment[launch.environmentId] =
          'agy ${version ?? '(version not read)'} is older than '
          '${listing.since}, so its conversations are read from its store.';
      return Future.value();
    }
    final held = _byEnvironment[key];
    final now = _now();
    if (held != null && now.isBefore(held.until)) {
      return Future.value(held.sessions);
    }
    return _inFlight[key] ??= _ask(launch, listing)
        .then((sessions) {
          _byEnvironment[key] = _Listed(
            sessions,
            _now().add(sessions == null ? backoff : freshFor),
          );
          return sessions;
        })
        .whenComplete(() {
          // A block: `=> _inFlight.remove(key)` answers this very future, and
          // `whenComplete` would wait on it forever.
          _inFlight.remove(key);
        });
  }

  /// The scratch folder agy is started in, in the environment's spelling.
  static String scratchDirectoryFor(EnvironmentKind kind) =>
      kind == EnvironmentKind.windowsNative
      ? Directory.systemTemp.path
      : '/tmp';

  Future<List<AntigravityListedSession>?> _ask(
    StoreServerLaunch launch,
    AcpStoreListing listing,
  ) async {
    final directory = scratchDirectoryFor(launch.environment.kind);
    ProcessHandle? handle;
    _Rpc? rpc;
    try {
      asked++;
      handle = await (_connect ?? _open)(launch, directory);
      rpc = _Rpc(handle);
      final init = await rpc
          .call('initialize', {
            'protocolVersion': 1,
            'clientCapabilities': {
              'fs': {'readTextFile': false, 'writeTextFile': false},
              'terminal': false,
            },
            'clientInfo': {'name': 'Karmashala', 'version': '0.0.0'},
          })
          .timeout(timeout);
      final reported = _string(_map(init['agentInfo'])?['version']);
      if (reported == null || !_newEnough(reported, listing.since)) {
        return _failed(
          launch,
          'agy acp reports ${reported ?? 'no version'}, older than '
          '${listing.since}, so its conversations are read from its store.',
        );
      }
      final capabilities = _map(init['agentCapabilities']);
      final sessionCapabilities = _map(capabilities?['sessionCapabilities']);
      if (_map(sessionCapabilities?['list']) == null) {
        return _failed(launch, 'agy acp does not offer session/list.');
      }
      final listed = await rpc.call('session/list', {}).timeout(timeout);
      final sessions = <AntigravityListedSession>[];
      for (final raw in (listed['sessions'] as List?) ?? const []) {
        final session = _map(raw);
        final id = _string(session?['sessionId']);
        final cwd = _string(session?['cwd']);
        if (id == null || id.isEmpty || cwd == null || cwd.isEmpty) continue;
        // agy's own fallback for a conversation that recorded no workspace.
        if (_sameDirectory(cwd, directory)) continue;
        sessions.add(
          AntigravityListedSession(
            sessionId: id,
            cwd: cwd,
            title: _string(session?['title']),
            updatedAt: switch (_string(session?['updatedAt'])) {
              final at? => DateTime.tryParse(at)?.toUtc(),
              null => null,
            },
          ),
        );
      }
      lastFailureByEnvironment.remove(launch.environmentId);
      return sessions;
    } on Object catch (error) {
      return _failed(launch, 'agy acp could not list conversations: $error');
    } finally {
      await rpc?.close();
      if (handle != null) await _end(handle);
    }
  }

  List<AntigravityListedSession>? _failed(
    StoreServerLaunch launch,
    String why,
  ) {
    lastFailureByEnvironment[launch.environmentId] = why;
    return null;
  }

  Future<ProcessHandle> _open(StoreServerLaunch launch, String directory) =>
      runnerFactory
          .forEnvironment(launch.environment)
          .start(
            CommandRequest(
              executable: launch.executable,
              arguments: launch.acpListing!.arguments,
              workingDirectory: EnvironmentPath(
                environmentId: launch.environmentId,
                path: directory,
              ),
              endsAsTree: true,
            ),
          );

  static Future<void> _end(ProcessHandle handle) async {
    try {
      await handle.closeStdin();
      await handle.exitCode.timeout(const Duration(seconds: 3));
    } on Object {
      try {
        await handle.kill();
      } on Object {
        // Already gone is what was wanted.
      }
    }
  }

  static bool _newEnough(String version, String since) =>
      compareAgentVersions(version, '0.0.0') > 0 &&
      compareAgentVersions(version, since) >= 0;

  static bool _sameDirectory(String a, String b) {
    String norm(String path) => path
        .replaceAll(r'\', '/')
        .replaceFirst(RegExp(r'/+$'), '')
        .toLowerCase();
    return norm(a) == norm(b);
  }

  static Map<String, Object?>? _map(Object? value) =>
      value is Map ? value.cast<String, Object?>() : null;

  static String? _string(Object? value) => value is String ? value : null;
}

class _Listed {
  _Listed(this.sessions, this.until);

  final List<AntigravityListedSession>? sessions;
  final DateTime until;
}

/// JSON-RPC 2.0 over one process's stdio: requests out, their answers in.
/// Anything the agent sends of its own — notifications, requests — is
/// ignored; listing asks for none.
class _Rpc {
  _Rpc(this._handle) {
    _subscription = _handle.stdoutLines.listen(_onLine, onError: (Object _) {});
    unawaited(
      _handle.exitCode
          .then((_) => _failAll('agy acp exited'))
          .catchError((Object _) {}),
    );
  }

  final ProcessHandle _handle;
  late final StreamSubscription<String> _subscription;
  final _pending = <int, Completer<Map<String, Object?>>>{};
  var _next = 0;

  Future<Map<String, Object?>> call(
    String method,
    Map<String, Object?> params,
  ) {
    final id = ++_next;
    // Pending only once written: one that threw has nobody to fail.
    _handle.writeLine(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        'method': method,
        'params': params,
      }),
    );
    final answer = _pending[id] = Completer<Map<String, Object?>>();
    return answer.future;
  }

  Future<void> close() async {
    _failAll('closed');
    await _subscription.cancel();
  }

  void _onLine(String line) {
    final Object? decoded;
    try {
      decoded = jsonDecode(line.trim());
    } on FormatException {
      return;
    }
    if (decoded is! Map) return;
    final id = decoded['id'];
    if (id is! int || decoded.containsKey('method')) return;
    final answer = _pending.remove(id);
    if (answer == null) return;
    final error = decoded['error'];
    if (error is Map) {
      answer.completeError(StateError('${error['message'] ?? error}'));
      return;
    }
    final result = decoded['result'];
    answer.complete(result is Map ? result.cast<String, Object?>() : const {});
  }

  void _failAll(String why) {
    for (final answer in _pending.values) {
      if (!answer.isCompleted) answer.completeError(StateError(why));
    }
    _pending.clear();
  }
}
