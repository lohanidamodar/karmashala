import 'dart:io';

import 'package:agent_cli/process.dart';
import 'package:karmashala_automations/store.dart' show CheckoutRows;
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_flutter_apps/flutter_apps.dart';
import 'package:karmashala_store/database.dart';
import 'package:karmashala_verification/artifacts.dart';
import 'package:karmashala_verification/command_checks.dart';
import 'package:karmashala_verification/store.dart';
import 'package:path/path.dart' as p;

import '../data/runs_work.dart';
import '../domain/session_registry.dart';
import '../devices/runs/peer_flutter_runs.dart';
import '../devices/server_device_claims.dart' show FlutterDeviceClaims;
import '../domain/uuid.dart';
import '../ssh/ssh_domain.dart' show RemoteSessions;
import 'attached_apps.dart';
import 'flutter_logs_source.dart';
import 'flutter_loop.dart';
import 'flutter_sdk_readings.dart';
import 'hosted_runs.dart';
import 'project_builds.dart';
import 'run_configurations.dart';

/// Where the server's runs write their `--vmservice-out-file`, under its data
/// directory.
const String kVmServiceDirectoryName = 'vmservice';

/// The server's Flutter work (slice 3d), whole: its hosted runs, the SDK in
/// each environment, the apps it is attached to, the Flutter loop and the
/// project builds — and the answers to what a client asks of them.
class ServerFlutterWork implements FlutterWork {
  ServerFlutterWork({
    required SessionRegistry registry,
    required AppDatabase database,
    required void Function(List<DataChange> changes) tell,
    required String dataDirectory,
    required Map<String, String> hostEnvironment,
    CommandRunnerFactory runners = const CommandRunnerFactory(),
    DtdChannelOpener openDtd = openDtdOverWebSocket,
    VmServiceConnector connect = connectVmServiceOverWebSocket,
    DtdPidFiles? dtdPidFiles,
    required FlutterDeviceClaims claims,
    Future<String?> Function()? androidSdkRoot,
    String? operatingSystem,
    bool? windows,
    DateTime Function()? clock,
    String Function()? newId,
    void Function(String message)? log,
    RemoteSessions? remote,
  }) {
    final now = clock ?? () => DateTime.now().toUtc();
    final ids = newId ?? newUuid;
    final os = operatingSystem ?? Platform.operatingSystem;
    final rows = CheckoutRows(database);
    hosted = HostedRuns(
      registry: registry,
      tell: tell,
      newId: ids,
      clock: now,
      windows: windows,
      remote: remote,
    );
    sdk = ServerFlutterSdk(database: database, runners: runners, clock: now);
    apps = ServerAttachedApps(
      directory: VmServiceUriDirectory(
        Directory(p.join(dataDirectory, kVmServiceDirectoryName)),
      ),
      dtdPidFiles:
          dtdPidFiles ??
          DtdPidFiles.forEnvironment(hostEnvironment, operatingSystem: os),
      openDtd: openDtd,
      connect: connect,
      clock: now,
      // Peers' apps ride along, or a local change would drop them.
      onChanged: (_) => tell([FlutterAppsChanged(_merged())]),
      log: log,
    );
    loop = ServerFlutterLoop(
      hosted: hosted,
      sdk: sdk,
      apps: apps,
      rows: rows,
      recorder: CommandCheckRecorder(
        StoreVerificationRecords(
          VerificationDao(database),
          onRecorded: (run) => tell([VerificationRunChanged(run)]),
        ),
        VerificationArtifactStore(
          Directory(p.join(dataDirectory, 'verification')),
        ),
        newId: () => verificationRunId(now()),
        now: now,
      ),
      runners: runners,
      hostEnvironment: hostEnvironment,
      claims: claims,
      androidSdkRoot: androidSdkRoot,
      operatingSystem: os,
      newId: ids,
      clock: now,
    );
    builds = ServerProjectBuilds(
      hosted: hosted,
      sdk: sdk,
      rows: rows,
      runners: runners,
    );
    logs = FlutterLogsSource(apps);
    configurations = FlutterRunConfigurations(database, clock: now, newId: ids);
    _rows = rows;
    _tell = tell;
  }

  late final HostedRuns hosted;
  late final ServerFlutterSdk sdk;
  late final ServerAttachedApps apps;
  late final ServerFlutterLoop loop;
  late final ServerProjectBuilds builds;
  late final FlutterRunConfigurations configurations;

  /// Registered under `kFlutterLogsStream`.
  late final FlutterLogsSource logs;
  late final CheckoutRows _rows;

  /// Runs on paired machines (remote devices P3), set by `serve`: a
  /// `<peer>/` device or app id goes there. Null runs all here. Its apps
  /// moving tells the app, merged with this machine's own.
  PeerFlutterRuns? get peers => _peers;
  set peers(PeerFlutterRuns? runs) {
    _peers?.onAppsChanged = null;
    _peers = runs;
    runs?.onAppsChanged = () => _tell([FlutterAppsChanged(_merged())]);
  }

  PeerFlutterRuns? _peers;
  late final void Function(List<DataChange> changes) _tell;

  /// This machine's apps and every peer's as last read, without asking.
  FlutterAppRegistry _merged() {
    final remote = _peers?.cachedAttachedApps() ?? const <AttachedApp>[];
    if (remote.isEmpty) return apps.registry;
    return apps.registry.copyWith(apps: [...apps.registry.apps, ...remote]);
  }

  @override
  Future<Object?> handle(FlutterWorkRequest<Object?> request) async {
    try {
      return await _handle(request);
    } on FlutterAppException catch (error) {
      throw DataRefused(
        error.failure == FlutterAppFailure.unknownApp
            ? DataRefusalCode.notFound
            : DataRefusalCode.failed,
        error.message,
      );
    }
  }

  /// The run-configuration requests' own refusals, in their own words.
  static T _refusing<T>(T Function() action) {
    try {
      return action();
    } on FlutterRunConfigurationInvalid catch (error) {
      throw DataRefused.invalid(error.message);
    } on ArgumentError catch (error) {
      throw DataRefused.invalid('${error.message}');
    } on StateError catch (error) {
      throw DataRefused.notFound(error.message);
    }
  }

  /// A run the app's Run button asked for, with the configuration's flags.
  Future<String> _runConfigured(FlutterRunStart request) async {
    final resolved = _refusing(
      () => resolveConfiguredRun(
        rows: _rows,
        configurations: configurations,
        checkoutId: request.checkoutId,
        configuration: request.configurationId,
        deviceId: request.deviceId,
      ),
    );
    final device =
        resolved.deviceId ??
        (throw const DataRefused.invalid(
          'No device: this configuration names none, so pick one to run on.',
        ));
    final named = resolved.configuration == null
        ? ''
        : ' (${resolved.configuration!.name})';
    final remote = peers?.remoteId(device);
    if (remote != null) {
      final answer = await peers!.runResolved(
        rows: _rows,
        checkoutId: request.checkoutId,
        resolved: resolved,
        peerId: remote.peerId,
        localDeviceId: remote.localId,
      );
      final run = answer['run'];
      if (run is! Map || run['paneId'] is! String) {
        final preflight = answer['preflight'];
        throw DataRefused(
          DataRefusalCode.failed,
          preflight is Map && preflight['reason'] is String
              ? '${answer['hostName'] ?? remote.peerId}: ${preflight['reason']}'
              : 'flutter run did not start on ${remote.peerId}',
        );
      }
      return 'flutter run$named is starting on $device in session '
          '${run['paneId']}.';
    }
    final outcome = await loop.run(
      project: resolved.project,
      deviceId: device,
      extraArguments: resolved.arguments,
    );
    final run = outcome.run;
    if (run == null) {
      throw DataRefused(DataRefusalCode.failed, outcome.preflight.reason);
    }
    return 'flutter run${resolved.configuration == null ? '' : ' (${resolved.configuration!.name})'} '
        'is starting on $device in session ${run.paneId}.';
  }

  Future<Object?> _handle(FlutterWorkRequest<Object?> request) async {
    final remote = switch (request) {
      FlutterReload(:final appId) ||
      FlutterPickWidget(:final appId) ||
      FlutterDetach(:final appId) ||
      FlutterForget(:final appId) => peers?.remoteApp(appId),
      _ => null,
    };
    if (remote != null) return _onPeer(request, remote);
    switch (request) {
      case FlutterApps(:final look):
        if (look) await apps.look();
        final remoteApps = await peers?.attachedApps() ?? const [];
        if (remoteApps.isEmpty) return apps.registry;
        return apps.registry.copyWith(
          apps: [...apps.registry.apps, ...remoteApps],
        );
      case FlutterAttach(
        :final vmServiceUri,
        :final deviceSerial,
        :final label,
      ):
        return apps.attach(
          vmServiceUri,
          deviceSerial: deviceSerial,
          label: label,
        );
      case FlutterReload(:final appId, :final full):
        if (full) {
          await apps.hotRestart(appId);
        } else {
          await apps.hotReload(appId);
        }
        return const DataAck();
      case FlutterDetach(:final appId):
        await apps.detach(appId);
        return const DataAck();
      case FlutterForget(:final appId):
        await apps.forget(appId);
        return const DataAck();
      case FlutterPickWidget(:final appId, :final timeoutSeconds):
        final selection = await apps.pickWidget(
          appId,
          timeout: Duration(seconds: timeoutSeconds.clamp(1, 600)),
        );
        return selection.toPromptText();
      case FlutterSdk(:final environmentId, :final force):
        final environment =
            _rows.environment(environmentId) ??
            (throw DataRefused.notFound(
              'no environment "$environmentId" is recorded',
            ));
        return sdk.readFor(environment, force: force);
      case FlutterRunConfigs(:final projectId):
        return configurations.list(projectId: projectId);
      case FlutterRunConfigSave(:final configuration):
        return _refusing(() => configurations.save(configuration));
      case FlutterRunConfigDelete(:final id):
        configurations.delete(id);
        return const DataAck();
      case final FlutterRunStart start:
        return _runConfigured(start);
    }
  }

  /// [request] on an app a paired machine runs (P3), by its own id there.
  Future<Object?> _onPeer(
    FlutterWorkRequest<Object?> request,
    ({String peerId, String localId}) remote,
  ) async {
    final runs = peers!;
    switch (request) {
      case FlutterReload(:final full):
        await runs.call(remote.peerId, 'flutter_reload', {
          'appId': remote.localId,
          'fullRestart': full,
        });
        return const DataAck();
      case FlutterPickWidget(:final timeoutSeconds):
        final answer = await runs.call(remote.peerId, 'flutter_pick_widget', {
          'appId': remote.localId,
          'timeoutSeconds': timeoutSeconds.clamp(1, 600),
        });
        return _textOf(answer);
      default:
        throw DataRefused.invalid(
          '${remote.peerId}/${remote.localId} runs on ${remote.peerId}: it '
          'is attached there, and ends when its run is stopped',
        );
    }
  }

  /// The prose of a tool's `_mcpContent` answer.
  static String _textOf(Object? answer) {
    if (answer case {'_mcpContent': final List<Object?> blocks}) {
      return [
        for (final block in blocks)
          if (block case {'text': final String text}) text,
      ].join('\n');
    }
    return '$answer';
  }

  @override
  List<DataChange> greeting() => [
    // Only what is under way: a server that has not looked says nothing.
    if (_merged() case final merged
        when merged.hasLooked || merged.apps.isNotEmpty)
      FlutterAppsChanged(merged),
    for (final run in hosted.runs)
      if (run.isLive) HostedRunChanged(run),
  ];

  /// Lets go of every link, daemon and watcher; every run keeps going.
  Future<void> close() async {
    _peers?.close();
    await loop.close();
    await apps.close();
  }
}
