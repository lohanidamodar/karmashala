import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agent_cli/process.dart'
    show EnvironmentPath, localHostEnvironmentId;
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_flutter_apps/flutter_apps.dart';
import 'package:path/path.dart' as p;

import '../../data/runs_work.dart';
import '../../flutter/flutter_loop.dart';
import '../../mcp/tools/flutter_tool_set.dart';
import '../peers/peer_checkout_sync.dart';
import '../server_device_claims.dart' show kPeerDeviceHolderPrefix;
import 'host_tunnels.dart';

/// What `hostRuns.syncBegin`/`syncChunk`/`syncCommit` are handed to: the
/// mirrors kept here for the paired [device] (builder P3-S's `HostMirrors`).
typedef HostRunsSyncHandler =
    Future<Object?> Function(HostRunsRequest<Object?> request, String device);

/// How long a mirror's first `flutter pub get` may take before the run is
/// refused.
const Duration kMirrorPubGetTimeout = Duration(minutes: 10);

/// The Flutter work a peer's runs use on this machine: the loop and the
/// flutter_* tools as they run here alone, never through a peer of this
/// machine's own.
abstract interface class HostRunsFlutter {
  /// `flutter pub get` in [project], started.
  Future<FlutterLoopOutcome> pubGet(EnvironmentPath project);

  /// [paneId]'s run once it has ended; null for a pane not started here.
  Future<FlutterCommandRun?> whenEnded(String paneId);

  /// The bottom rows of [paneId]'s screen.
  List<String> tailOf(String paneId);

  FlutterCommandRun? byPane(String paneId);

  /// `flutter run` in [project] on [deviceId] for [sessionId] (the claim's
  /// holder): the flutter_run tool's own answer.
  Future<Map<String, Object?>> launch({
    required EnvironmentPath project,
    required String deviceId,
    required String sessionId,
    required List<String> arguments,
  });

  /// [tool] as the MCP endpoint runs it here, for [sessionId].
  Future<Object?> call(
    String tool,
    Map<String, dynamic> arguments,
    String sessionId,
  );
}

/// [HostRunsFlutter] over this server's own loop and tools.
class LoopHostRunsFlutter implements HostRunsFlutter {
  LoopHostRunsFlutter({required this.loop, required this.tools});

  final ServerFlutterLoop loop;

  /// Built without a peer router: nothing a peer asks chains onwards.
  final FlutterToolSet tools;

  @override
  Future<FlutterLoopOutcome> pubGet(EnvironmentPath project) =>
      loop.pubGet(project);

  @override
  Future<FlutterCommandRun?> whenEnded(String paneId) => loop.whenEnded(paneId);

  @override
  List<String> tailOf(String paneId) => loop.tailOf(paneId, lines: 20);

  @override
  FlutterCommandRun? byPane(String paneId) => loop.byPane(paneId);

  @override
  Future<Map<String, Object?>> launch({
    required EnvironmentPath project,
    required String deviceId,
    required String sessionId,
    required List<String> arguments,
  }) => tools.launchAt(
    project: project,
    deviceId: deviceId,
    sessionId: sessionId,
    arguments: arguments,
  );

  @override
  Future<Object?> call(
    String tool,
    Map<String, dynamic> arguments,
    String sessionId,
  ) =>
      tools.call(tool, arguments, sessionId) ??
      (throw DataRefused.unavailable('this server cannot run $tool'));
}

/// The runs this machine hosts for a paired peer holding `device_runs`
/// (docs/design/remote-devices.md P3). The sync requests go to the mirrors
/// ([HostRunsSyncHandler]); `hostRuns.flutterRun` runs the peer's mirror on
/// this machine's own device with the claim held as `peer:<device>`; and
/// `hostRuns.call` drives only the runs and apps that peer started here.
class ServerHostRunsWork implements HostRunsWork, HostRunFollowing {
  ServerHostRunsWork({
    required this.dataDirectory,
    required HostRunsFlutter flutter,
    HostRunsSyncHandler? sync,
    this.environmentId = localHostEnvironmentId,
    this.pubGetTimeout = kMirrorPubGetTimeout,
  }) : _flutter = flutter,
       _sync = sync;

  /// Where the mirrors are ([hostMirrorPath]).
  final String dataDirectory;

  /// This machine's own environment, which every mirror is run in.
  final String environmentId;
  final Duration pubGetTimeout;
  final HostRunsFlutter _flutter;

  /// Set by `serve` once the mirrors exist; null refuses every sync.
  HostRunsSyncHandler? _sync;
  set sync(HostRunsSyncHandler? handler) => _sync = handler;

  /// The tunnels to the VM services of the apps a peer's runs here attached
  /// to (`hostRuns.tunnel*`); null refuses every tunnel.
  HostTunnels? tunnels;

  /// The panes each peer started here, by pane id → paired device.
  final _panes = <String, String>{};

  /// The tools a peer may call on its runs.
  static const Set<String> allowedTools = {
    'flutter_reload',
    'flutter_logs',
    'flutter_pick_widget',
    'flutter_apps',
    'flutter_run',
  };

  static const Set<String> _appTools = {
    'flutter_reload',
    'flutter_logs',
    'flutter_pick_widget',
  };

  /// The panes [device] started here.
  Iterable<String> panesOf(String device) => [
    for (final MapEntry(:key, :value) in _panes.entries)
      if (value == device) key,
  ];

  /// The apps [device]'s runs here attached to.
  Set<String> appsOf(String device) => {
    for (final pane in panesOf(device)) ?_flutter.byPane(pane)?.appId,
  };

  /// The VM service address [appId] announced, when it is an app a run
  /// [device] started here attached to and that run has not ended; null
  /// otherwise. What a tunnel may reach ([HostTunnels]).
  Uri? vmServiceOf(String device, String appId) {
    for (final pane in panesOf(device)) {
      final run = _flutter.byPane(pane);
      if (run == null || run.appId != appId || run.endedAt != null) continue;
      final uri = run.vmServiceUri;
      if (uri != null) return Uri.tryParse(uri);
    }
    return null;
  }

  @override
  Future<Object?> handle(
    HostRunsRequest<Object?> request, {
    String? device,
  }) async {
    final peer =
        device ??
        (throw const DataRefused.denied(
          'hostRuns.* is asked by another machine\'s server, paired with '
          '--grants device_host,device_runs',
        ));
    return switch (request) {
      HostRunsSyncBegin() ||
      HostRunsSyncChunk() ||
      HostRunsSyncCommit() => _syncOf(request, peer),
      HostRunsFlutterRun(
        :final project,
        :final deviceId,
        :final arguments,
        :final directory,
      ) =>
        _run(peer, project, deviceId, arguments, directory),
      HostRunsCall(:final tool, :final arguments) => _call(
        peer,
        tool,
        arguments,
      ),
      HostRunsTunnelOpen() ||
      HostRunsTunnelWrite() ||
      HostRunsTunnelClose() => _tunnelsOrRefuse().handle(request, peer),
    };
  }

  @override
  String? followRefusal(String device, String source, String key) {
    if (source == kRunOutputStream) {
      return _panes[key] == device
          ? null
          : 'no run "$key" was started on this machine by yours';
    }
    if (source == kFlutterLogsStream) {
      return appsOf(device).contains(key)
          ? null
          : '"$key" is not an app this machine runs for yours';
    }
    if (source == kTunnelBytesStream) {
      final open = tunnels;
      if (open == null) return 'this server opens no tunnels';
      return open.followRefusal(device, key);
    }
    return 'this pairing may not follow $source';
  }

  HostTunnels _tunnelsOrRefuse() =>
      tunnels ??
      (throw const DataRefused.unavailable(
        'this server opens no tunnels to the apps it runs for other machines',
      ));

  Future<Object?> _syncOf(HostRunsRequest<Object?> request, String device) {
    final handler =
        _sync ??
        (throw const DataRefused.unavailable(
          'this server keeps no mirrors for other machines yet',
        ));
    return handler(request, device);
  }

  Future<Object?> _run(
    String device,
    String project,
    String deviceId,
    List<String> arguments,
    String? directory,
  ) async {
    if (project.isEmpty || project != peerProjectKey(project)) {
      throw DataRefused.invalid(
        '"$project" is not a project key: letters, digits, "_" and "-" only',
      );
    }
    if (splitRemoteDeviceId(deviceId) != null) {
      throw DataRefused.denied(
        '$deviceId is a device on another machine: this machine runs on its '
        'own devices only, so name them as its list_devices does',
      );
    }
    final mirror = hostMirrorPath(dataDirectory, device, project);
    if (!Directory(mirror).existsSync()) {
      throw DataRefused.notFound(
        'this machine holds no copy of "$project" for yours: sync it first '
        '(hostRuns.syncBegin)',
      );
    }
    final folder = _inside(mirror, directory);
    if (!Directory(folder).existsSync()) {
      throw DataRefused.notFound(
        '${directory ?? '.'} is not a folder in this machine\'s copy of '
        '"$project"',
      );
    }
    final where = EnvironmentPath(environmentId: environmentId, path: folder);
    final holder = '$kPeerDeviceHolderPrefix$device';
    if (!File(
      p.join(folder, '.dart_tool', 'package_config.json'),
    ).existsSync()) {
      await _pubGet(where);
    }
    final answer = _json(
      await _refusing(
        'flutter_run',
        () => _flutter.launch(
          project: where,
          deviceId: deviceId,
          sessionId: holder,
          arguments: arguments,
        ),
      ),
    );
    if (answer case {'run': {'paneId': final String pane}}) {
      _panes[pane] = device;
    }
    return answer;
  }

  /// `flutter pub get` in a mirror that has not resolved its packages, to
  /// its end: a run before it would be refused for want of them.
  Future<void> _pubGet(EnvironmentPath project) async {
    final outcome = await _flutter.pubGet(project);
    final started =
        outcome.run ??
        (throw DataRefused(
          DataRefusalCode.failed,
          'flutter pub get in this machine\'s copy could not start: '
          '${outcome.preflight.reason}',
        ));
    final FlutterCommandRun? ended;
    try {
      ended = await _flutter.whenEnded(started.paneId).timeout(pubGetTimeout);
    } on TimeoutException {
      throw DataRefused(
        DataRefusalCode.failed,
        'flutter pub get in this machine\'s copy did not finish within '
        '${pubGetTimeout.inMinutes} minutes (session ${started.paneId})',
      );
    }
    final code = ended?.exitCode;
    if (code != 0) {
      final tail = _flutter.tailOf(started.paneId);
      throw DataRefused(
        DataRefusalCode.failed,
        'flutter pub get in this machine\'s copy failed'
        '${code == null ? '' : ' (exit $code)'}'
        '${tail.isEmpty ? '' : ':\n${tail.join('\n')}'}',
      );
    }
  }

  Future<Object?> _call(
    String device,
    String tool,
    Map<String, Object?> given,
  ) async {
    if (!allowedTools.contains(tool)) {
      throw DataRefused.denied(
        '$tool is not one hostRuns.call runs: ${allowedTools.join(', ')}',
      );
    }
    final arguments = <String, dynamic>{...given};
    for (final key in const ['paneId', 'deviceId']) {
      final id = arguments[key];
      if (id is String && splitRemoteDeviceId(id) != null) {
        throw DataRefused.denied(
          '$id is on another machine: this machine drives its own runs only',
        );
      }
    }
    final holder = '$kPeerDeviceHolderPrefix$device';
    Future<Object?> run(Map<String, dynamic> args) async =>
        _json(await _refusing(tool, () => _flutter.call(tool, args, holder)));

    if (_appTools.contains(tool)) {
      arguments['appId'] = _ownApp(device, arguments['appId']);
      return run(arguments);
    }
    if (tool == 'flutter_apps') {
      final mine = appsOf(device);
      final answer = await run(const {});
      if (answer is! Map) return answer;
      final apps = [
        for (final row in (answer['apps'] as List?) ?? const [])
          if (row is Map && mine.contains(row['id'])) row,
      ];
      return {
        ...answer.cast<String, Object?>(),
        'apps': apps,
        'summary': apps.isEmpty
            ? 'No Flutter app this machine runs for yours is attached.'
            : '${apps.length} Flutter ${apps.length == 1 ? 'app' : 'apps'} '
                  'this machine runs for yours.',
      }..remove('howToMakeOneVisible');
    }
    // flutter_run: stop or status, on its own panes only.
    final action = (arguments['action'] as String?)?.trim() ?? '';
    final pane = (arguments['paneId'] as String?)?.trim() ?? '';
    switch (action) {
      case 'stop':
        arguments['paneId'] = _ownPane(device, pane, verb: 'stop');
        return run(arguments);
      case 'status' when pane.isNotEmpty:
        arguments['paneId'] = _ownPane(device, pane, verb: 'read');
        return run(arguments);
      case 'status':
        final runs = <Object?>[];
        for (final own in panesOf(device)) {
          final answer = await run({'action': 'status', 'paneId': own});
          if (answer case {'run': final Object run}) runs.add(run);
        }
        return {
          'runs': runs,
          if (runs.isEmpty)
            'summary':
                'This machine has started nothing for yours since its server '
                'last started.',
        };
      default:
        throw DataRefused.denied(
          'flutter_run on another machine\'s run takes action "stop" or '
          '"status"; "$action" runs on the machine that asks',
        );
    }
  }

  /// [given] when it names an app [device] started here, or the one such app
  /// when it names none.
  String _ownApp(String device, Object? given) {
    final mine = appsOf(device);
    final named = given is String ? given.trim() : '';
    if (named.isEmpty) {
      if (mine.length == 1) return mine.single;
      throw DataRefused.invalid(
        mine.isEmpty
            ? 'no app this machine runs for yours is attached yet'
            : 'appId is required: this machine runs ${mine.length} apps for '
                  'yours (flutter_apps names them)',
      );
    }
    if (!mine.contains(named)) {
      throw DataRefused.denied(
        '"$named" is not an app this machine runs for yours',
      );
    }
    return named;
  }

  String _ownPane(String device, String given, {required String verb}) {
    if (given.isEmpty) {
      final live = [
        for (final pane in panesOf(device))
          if (_flutter.byPane(pane)?.endedAt == null) pane,
      ];
      if (live.length == 1) return live.single;
      throw DataRefused.invalid(
        'paneId is required to $verb a run here: name one this machine '
        'started for yours',
      );
    }
    if (_panes[given] != device) {
      throw DataRefused.denied(
        'no run "$given" was started on this machine by yours',
      );
    }
    return given;
  }

  /// [directory] (relative, `/`-separated) inside [mirror]; nothing may
  /// climb out of it.
  static String _inside(String mirror, String? directory) {
    final relative = directory?.trim() ?? '';
    if (relative.isEmpty || relative == '.') return mirror;
    final parts = relative.split('/');
    if (relative.startsWith('/') ||
        relative.contains('\\') ||
        relative.contains(':') ||
        parts.any((part) => part == '..' || part.isEmpty)) {
      throw DataRefused.invalid(
        'directory "$relative" must be a relative folder inside the checkout',
      );
    }
    return p.joinAll([mirror, ...parts]);
  }

  /// [action]'s answer, or its failure as a refusal in the tool's words.
  static Future<Object?> _refusing(
    String tool,
    Future<Object?> Function() action,
  ) async {
    try {
      return await action();
    } on DataRefused {
      rethrow;
    } on ArgumentError catch (error) {
      throw DataRefused.invalid('${error.message}');
    } on StateError catch (error) {
      throw DataRefused(DataRefusalCode.failed, error.message);
    } on FlutterAppException catch (error) {
      throw DataRefused(
        error.failure == FlutterAppFailure.unknownApp
            ? DataRefusalCode.notFound
            : DataRefusalCode.failed,
        error.message,
      );
    } on Object catch (error) {
      throw DataRefused(DataRefusalCode.failed, '$tool: $error');
    }
  }

  static Object? _json(Object? value) {
    try {
      return jsonDecode(jsonEncode(value));
    } on JsonUnsupportedObjectError catch (error) {
      throw DataRefused(
        DataRefusalCode.failed,
        'the answer is not JSON: ${error.unsupportedObject}',
      );
    }
  }
}
