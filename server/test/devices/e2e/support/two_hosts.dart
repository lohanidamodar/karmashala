/// Two Karmashala servers in one test process, wired the way `serve` wires
/// them (`server/lib/src/serve/serve_command.dart`): **mac**, whose devices
/// are used, and **win**, which uses them. Only the very bottom is fake —
/// adb, xcrun (simctl and devicectl), the live-screen producer, and the Flutter
/// loop on mac. Everything above — the data API and its gates, the companion,
/// the sealed LAN link, pairing by code, the peer links and their routing, the
/// tool sets, the streams, the mirrors and the git sync over real repositories
/// in temporary folders, the tunnels — is the production code.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:agent_cli/process.dart';
import 'package:karmashala_automations/store.dart' show CheckoutRows;
import 'package:karmashala_companion_server/karmashala_companion_server.dart';
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_devices/karmashala_devices.dart';
import 'package:karmashala_flutter_apps/flutter_apps.dart';
import 'package:karmashala_host/data.dart' show DataService, HostDataLink;
import 'package:karmashala_host/karmashala_host.dart';
import 'package:karmashala_host/src/data/data_streams.dart';
import 'package:karmashala_host/src/devices/device_screens.dart';
import 'package:karmashala_host/src/devices/host_devices_work.dart';
import 'package:karmashala_host/src/devices/peers/device_peer_store.dart';
import 'package:karmashala_host/src/devices/peers/device_peers.dart';
import 'package:karmashala_host/src/devices/peers/peer_link.dart';
import 'package:karmashala_host/src/devices/peers/peer_sync.dart';
import 'package:karmashala_host/src/devices/runs/host_mirrors.dart';
import 'package:karmashala_host/src/devices/runs/host_runs_work.dart';
import 'package:karmashala_host/src/devices/runs/host_tunnels.dart';
import 'package:karmashala_host/src/devices/runs/peer_flutter_runs.dart';
import 'package:karmashala_host/src/devices/runs/peer_tunnels.dart';
import 'package:karmashala_host/src/devices/runs/run_streams.dart';
import 'package:karmashala_host/src/devices/server_device_claims.dart';
import 'package:karmashala_host/src/devices/server_devices.dart';
import 'package:karmashala_host/src/flutter/flutter_loop.dart'
    show FlutterLoopOutcome;
import 'package:karmashala_host/src/mcp/tools/device_tool_set.dart';
import 'package:karmashala_host/src/mcp/tools/flutter_tool_set.dart';
import 'package:karmashala_mcp/access.dart' show HandshakePermissions;
import 'package:karmashala_remote/client.dart';
import 'package:karmashala_remote/remote.dart' hide kProtocolVersion;
import 'package:karmashala_store/database.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../../flutter/flutter_fixture.dart';
import '../../../serve/pipe_connection.dart';
import '../../../support/fake_command_runner.dart';

const String kMacEmulator = 'emulator-5554';
const String kMacSimulator = 'SIM-UDID-0001';
const String kMacPhone = '00008130-001A2B3C4D5E6F70';
const String kAdbPath = '/sdk/platform-tools/adb';

/// A temporary folder, removed after the test (best effort: Windows may
/// hold a file a moment longer).
Directory tempFolder(String prefix) {
  final dir = Directory.systemTemp.createTempSync(prefix);
  addTearDown(() async {
    for (var i = 0; i < 5; i++) {
      try {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
        return;
      } on FileSystemException {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
  });
  return dir;
}

/// Waits until [ready] holds, or fails naming [what].
Future<void> until(
  bool Function() ready, {
  String what = 'the condition',
  Duration within = const Duration(seconds: 20),
}) async {
  final deadline = DateTime.now().add(within);
  while (!ready()) {
    if (DateTime.now().isAfter(deadline)) fail('$what never became true');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

// ---------------------------------------------------------------------------
// The bottom of mac: adb, xcrun, a live-screen producer, a Flutter loop
// ---------------------------------------------------------------------------

/// The Mac's machine: one Android emulator over adb, one booted iOS
/// Simulator over simctl, one physical iPhone over devicectl.
class FakeMacMachine {
  final commands = <CommandRequest>[];
  final _devicectlFiles = <String, String>{};
  var _devicectlNext = 0;

  List<String> get commandLines => [
    for (final request in commands)
      '${request.executable} ${request.arguments.join(' ')}',
  ];

  CommandResult _answer(CommandRequest request) {
    commands.add(request);
    final args = request.arguments;
    if (request.executable == kAdbPath) {
      if (args.contains('devices')) {
        return const CommandResult(
          exitCode: 0,
          stdout:
              'List of devices attached\n'
              '$kMacEmulator  device product:sdk model:Pixel transport_id:7\n',
          stderr: '',
        );
      }
      if (args.contains('pull')) {
        File(
          args.last,
        ).writeAsBytesSync(Uint8List.fromList(const [0x89, 0x50, 0x4E, 0x47]));
      }
      if (args.contains('wm')) {
        return const CommandResult(
          exitCode: 0,
          stdout: 'Physical size: 1080x2400',
          stderr: '',
        );
      }
      return const CommandResult(exitCode: 0, stdout: '', stderr: '');
    }
    if (request.executable == 'xcrun' && args.isNotEmpty) {
      if (args.first == 'devicectl') {
        final at = args.indexOf('--json-output');
        if (at >= 0) {
          _devicectlFiles[args[at + 1]] = switch (args.sublist(1, at)) {
            ['list', 'devices'] => jsonEncode({
              'info': {'outcome': 'success', 'jsonVersion': 2},
              'result': {
                'devices': [_phone],
              },
            }),
            _ => jsonEncode({
              'info': {'outcome': 'success', 'jsonVersion': 2},
              'result': <String, Object?>{},
            }),
          };
        }
        return const CommandResult(exitCode: 0, stdout: '', stderr: '');
      }
      if (args.first == 'simctl' && args.length >= 2 && args[1] == 'list') {
        return CommandResult(
          exitCode: 0,
          stdout: jsonEncode({
            'devices': {
              'com.apple.CoreSimulator.SimRuntime.iOS-26-4': [
                {
                  'udid': kMacSimulator,
                  'name': 'iPhone 17 Pro',
                  'state': 'Booted',
                  'isAvailable': true,
                  'deviceTypeIdentifier':
                      'com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro',
                },
              ],
            },
          }),
          stderr: '',
        );
      }
    }
    return const CommandResult(exitCode: 0, stdout: '', stderr: '');
  }

  static const Map<String, Object?> _phone = {
    'connectionProperties': {
      'pairingState': 'paired',
      'transportType': 'wired',
      'tunnelState': 'connected',
    },
    'deviceProperties': {
      'name': 'Test iPhone',
      'osVersionNumber': '18.1',
      'developerModeStatus': 'enabled',
    },
    'hardwareProperties': {
      'marketingName': 'iPhone 15 Pro',
      'platform': 'iOS',
      'reality': 'physical',
      'udid': kMacPhone,
    },
    'identifier': 'CORE-$kMacPhone',
  };

  FakeCommandRunner runner() => FakeCommandRunner(
    environmentId: 'localPosix',
    responder: _answer,
    processFactory: (request) {
      commands.add(request);
      return FakeProcessHandle()..complete();
    },
  );

  DevicectlService devicectl(CommandRunner runner) => DevicectlService(
    runner: runner,
    outputPath: () => '/tmp/devicectl-${_devicectlNext++}.json',
    readOutput: (path) async => _devicectlFiles.remove(path),
  );
}

/// A device's live picture as scrcpy would give it, and the touches it took.
class FakeLiveScreen implements LiveScreen {
  final _items = StreamController<DeviceScreenItem>();
  final sink = FakeGestureSink();
  var stopped = false;

  void add(DeviceScreenItem item) => _items.add(item);

  @override
  Stream<DeviceScreenItem> get items => _items.stream;

  @override
  DeviceGestureSink? get gestures => sink;

  @override
  Future<void> stop() async {
    stopped = true;
    unawaited(_items.close());
  }
}

class FakeGestureSink implements DeviceGestureSink {
  final events = <String>[];

  @override
  DeviceGestureTransport get transport => DeviceGestureTransport.scrcpyControl;

  @override
  void pointerDown(int pointer, double fx, double fy) =>
      events.add('down $pointer $fx $fy');

  @override
  void pointerMove(int pointer, double fx, double fy) =>
      events.add('move $pointer $fx $fy');

  @override
  void pointerUp(int pointer, double fx, double fy, Duration held) =>
      events.add('up $pointer $fx $fy');

  @override
  void pointerCancel(int pointer) => events.add('cancel $pointer');
}

/// What `flutter run` would be on the Mac: each launch a pane `hosted-<n>`
/// whose app attaches at once, its VM service the [vmServicePort] on the
/// loopback (a real TCP echo standing in for it). Records what it was asked.
class FakeMacFlutter implements HostRunsFlutter {
  FakeMacFlutter({required this.vmServicePort});

  final int vmServicePort;
  final runs = <String, FlutterCommandRun>{};
  final launches =
      <
        ({String project, String deviceId, String sessionId, List<String> args})
      >[];
  final calls = <(String, Map<String, dynamic>, String)>[];
  final pubGets = <String>[];
  final output = <String, StreamController<Uint8List>>{};
  final logs = <String, StreamController<Object?>>{};

  String appIdOf(String pane) =>
      '127.0.0.1:$vmServicePort/${pane.replaceAll('-', '')}=';

  @override
  Future<FlutterLoopOutcome> pubGet(EnvironmentPath project) async {
    pubGets.add(project.path);
    final run = FlutterCommandRun(
      paneId: 'pub-${pubGets.length}',
      kind: FlutterCommandKind.pubGet,
      projectDirectory: project.path,
      environmentId: project.environmentId,
      command: const ['flutter', 'pub', 'get'],
      startedAt: DateTime.utc(2026, 12, 11),
      endedAt: DateTime.utc(2026, 12, 11),
      exitCode: 0,
    );
    runs[run.paneId] = run;
    return (preflight: const FlutterPreflight.clear(), run: run);
  }

  @override
  Future<FlutterCommandRun?> whenEnded(String paneId) async => runs[paneId];

  @override
  List<String> tailOf(String paneId) => const [];

  @override
  FlutterCommandRun? byPane(String paneId) => runs[paneId];

  @override
  Future<Map<String, Object?>> launch({
    required EnvironmentPath project,
    required String deviceId,
    required String sessionId,
    required List<String> arguments,
  }) async {
    launches.add((
      project: project.path,
      deviceId: deviceId,
      sessionId: sessionId,
      args: arguments,
    ));
    final pane = 'hosted-${launches.length}';
    final appId = appIdOf(pane);
    runs[pane] = FlutterCommandRun(
      paneId: pane,
      kind: FlutterCommandKind.run,
      projectDirectory: project.path,
      environmentId: project.environmentId,
      command: ['flutter', 'run', '-d', deviceId],
      startedAt: DateTime.utc(2026, 12, 11),
      deviceId: deviceId,
      appId: appId,
      vmServiceUri: 'ws://$appId/ws',
    );
    output[pane] = StreamController<Uint8List>.broadcast();
    return {
      'preflight': {'ok': true},
      'run': {'paneId': pane, 'deviceId': deviceId, 'appId': appId},
    };
  }

  Map<String, Object?> _appRow(FlutterCommandRun run) => {
    'id': run.appId,
    'label': 'demo',
    'vmServiceUri': run.vmServiceUri,
    'discoveredBy': 'hostedRun',
    'reachability': 'attached',
    'observedAt': '2026-12-11T10:00:00.000Z',
    'canHotReload': true,
  };

  @override
  Future<Object?> call(
    String tool,
    Map<String, dynamic> arguments,
    String sessionId,
  ) async {
    calls.add((tool, arguments, sessionId));
    switch (tool) {
      case 'flutter_apps':
        return {
          'apps': [
            for (final run in runs.values)
              if (run.appId != null && run.endedAt == null) _appRow(run),
          ],
        };
      case 'flutter_reload':
        return {
          'reloaded': arguments['appId'],
          'mode': arguments['mode'] ?? 'reload',
        };
      case 'flutter_run' when arguments['action'] == 'status':
        final run = runs[arguments['paneId']];
        return {
          'run': {...?run?.toJson(), 'liveness': 'running'},
        };
    }
    return {'tool': tool};
  }

  /// The pane's raw output here, as the loop's `outputBytesOf` answers.
  ({Uint8List recent, Stream<Uint8List> live})? outputOf(String pane) {
    final live = output[pane];
    if (live == null) return null;
    return (
      recent: Uint8List.fromList(utf8.encode('Launching lib/main.dart\n')),
      live: live.stream,
    );
  }

  /// The app's console here, as the attached apps' logs source answers.
  late final DataStreamSource logsSource = _LogsSource(this);
}

class _LogsSource implements DataStreamSource {
  _LogsSource(this._owner);

  final FakeMacFlutter _owner;

  @override
  DataStreamFeed open(String key) {
    final live = _owner.logs[key] = StreamController<Object?>();
    return DataStreamFeed([
      {'line': 'flutter: hello from $key'},
    ], live.stream);
  }
}

/// Mirrors are written owner-only on a real machine; this test's "mac" is
/// whatever machine runs it, so nothing is checked.
class OpenPermissions extends HandshakePermissions {
  const OpenPermissions();

  @override
  Future<bool> restrictDirectory(Directory dir, {Object? logger}) async => true;

  @override
  Future<bool> restrictFile(File file, {Object? logger}) async => true;
}

// ---------------------------------------------------------------------------
// The two servers
// ---------------------------------------------------------------------------

/// The serving side, as `serve` builds it on the owner's Mac.
class MacHost {
  MacHost._();

  final machine = FakeMacMachine();
  late final Directory dataDir;
  late final AppDatabase database;
  late final SessionRegistry registry;
  late final HostServer server;
  late final DataService data;
  late final DaemonCompanion companion;
  late final StreamController<LifecycleEvent> _events;
  late final ServerDeviceClaims claims;
  late final ServerDevices devices;
  late final DevicePeers ownPeers;
  late final DeviceScreens screens;
  late final HostMirrors mirrors;
  late final FakeMacFlutter flutter;
  late final ServerHostRunsWork hostRuns;
  late final HostTunnels tunnels;
  final liveScreens = <String, FakeLiveScreen>{};
  final told = <DataChange>[];

  /// [vmServicePort]: where the apps it runs answer (a real echo server).
  static Future<MacHost> start({required int vmServicePort}) async {
    final mac = MacHost._();
    await mac._start(vmServicePort);
    return mac;
  }

  Future<void> _start(int vmServicePort) async {
    dataDir = tempFolder('e2e_mac_');
    database = AppDatabase.memory();
    registry = SessionRegistry(launcher: FakePtyLauncher());
    _events = StreamController<LifecycleEvent>.broadcast();
    data = DataService(database);
    server = HostServer(registry: registry, ptyLibrary: 'libc.so.6')
      ..data = data;
    claims = ServerDeviceClaims(database: database, tell: told.addAll)..start();
    final runner = machine.runner();
    devices = ServerDevices(
      database: database,
      claims: claims,
      runners: FakeCommandRunnerFactory(fallback: runner),
      canRunSimulators: true,
      backendFor: (_, _) => null,
      devicectlFor: machine.devicectl,
      findSdk: (_) async => const AndroidSdk(
        root: EnvironmentPath(environmentId: 'localPosix', path: '/sdk'),
        adb: EnvironmentPath(environmentId: 'localPosix', path: kAdbPath),
      ),
    );
    final peerStore = DevicePeerStore(
      p.join(dataDir.path, kDevicePeersFileName),
    );
    ownPeers = DevicePeers(
      store: peerStore,
      connect: dialPeerWith(DesktopServerDialer(store: peerStore)),
    )..start();
    data.devicePeersWork = ownPeers;
    screens = DeviceScreens(
      start: (deviceId) async => liveScreens[deviceId] = FakeLiveScreen()
        ..add(
          const DeviceScreenFormat(
            codec: DeviceScreenCodec.h264,
            width: 1080,
            height: 2400,
          ),
        ),
      peer: ownPeers.link,
    );
    flutter = FakeMacFlutter(vmServicePort: vmServicePort);
    mirrors = HostMirrors(
      dataDirectory: dataDir.path,
      permissions: const OpenPermissions(),
    );
    hostRuns = ServerHostRunsWork(
      dataDirectory: dataDir.path,
      flutter: flutter,
      sync: (request, device) => switch (request) {
        final HostRunsSyncBegin r => mirrors.begin(device, r),
        final HostRunsSyncChunk r => mirrors.chunk(device, r),
        final HostRunsSyncCommit r => mirrors.commit(device, r),
        _ => throw DataRefused.invalid('${request.kind} is not a sync'),
      },
    );
    tunnels = HostTunnels(target: hostRuns.vmServiceOf);
    hostRuns.tunnels = tunnels;
    data
      ..hostRunsWork = hostRuns
      ..hostDevicesWork = ServerHostDevicesWork(
        tools: DeviceToolSet(devices, peers: ownPeers),
        localTools: DeviceToolSet(devices),
        hostName: 'studio-mac',
        os: 'macos',
        version: kHostVersion,
        protocol: kProtocolVersion,
        xcodeVersion: () async => 'Xcode 16.2',
        screens: screens,
      )
      ..streamSources[kFlutterLogsStream] = PeerRelayedSource(
        local: flutter.logsSource,
        source: kFlutterLogsStream,
        peer: ownPeers.link,
      )
      ..streamSources[kRunOutputStream] = RunOutputSource(
        outputOf: flutter.outputOf,
        peer: ownPeers.link,
      )
      ..streamSources[kTunnelBytesStream] = tunnels.source
      ..streamSources[kDeviceScreenStream] = screens;
    companion = DaemonCompanion(
      database: database,
      registry: registry,
      hostName: 'studio-mac',
      lanPort: 0,
      lanAddress: '127.0.0.1',
      config: const CompanionConfig(enabled: true),
      localRelayEnabled: false,
      transcriptPollInterval: Duration.zero,
    );
    // What `serve` wires: a switched link is one more connection, at the
    // trust its pairing grants.
    companion.onHostLink = (link) {
      final connection = SealedHostConnection(link);
      unawaited(server.serveConnection(connection, trust: connection.trust));
    };
    await companion.start(sessionEvents: _events.stream);
  }

  String get lanAddress => '127.0.0.1:${companion.service!.lanPortBound}';

  /// `karmashala_host pair --grants <grants>`: the typed code it prints.
  Future<String> pairingCode(List<Capability> grants) async {
    final window = await companion.openPairing(
      capabilities: CapabilitySet.of(grants).bits,
      relay: '',
      relayIsLocal: false,
    );
    unawaited(window.paired.then((_) {}, onError: (Object _) {}));
    return window.code;
  }

  Future<void> close() async {
    await screens.close();
    tunnels.closeAll();
    await ownPeers.close();
    await companion.close();
    await _events.close();
    claims.close();
    await devices.close();
    await registry.shutdown();
    for (final c in flutter.output.values) {
      await c.close();
    }
    database.close();
  }
}

/// The using side, as `serve` builds it on the owner's Windows PC.
class WinHost {
  WinHost._();

  late final Directory dataDir;
  late final FlutterFixture fixture;
  late final DevicePeerStore peerStore;
  late final DevicePeers devicePeers;
  late final ServerDevices devices;
  late final DeviceScreens screens;
  late final PeerTunnels peerTunnels;
  late final PeerFlutterRuns peerRuns;
  late final ServerPeerCheckoutSync sync;
  late final HostServer server;
  late final DataService data;
  late final DeviceToolSet deviceTools;
  late final FlutterToolSet flutterTools;
  final log = <String>[];

  AppDatabase get database => fixture.database;

  static Future<WinHost> start() async {
    final win = WinHost._();
    await win._start();
    return win;
  }

  Future<void> _start() async {
    dataDir = tempFolder('e2e_win_');
    fixture = FlutterFixture();
    data = DataService(database);
    server = HostServer(registry: fixture.registry, ptyLibrary: 'libc.so.6')
      ..data = data;
    devices = ServerDevices(
      database: database,
      claims: fixture.claims,
      runners: FakeCommandRunnerFactory(),
      canRunSimulators: false,
      backendFor: (_, _) => null,
      devicectlFor: (_) => null,
      findSdk: (_) async => null,
    );
    peerStore = DevicePeerStore(p.join(dataDir.path, kDevicePeersFileName));
    devicePeers = DevicePeers(
      store: peerStore,
      connect: dialPeerWith(
        DesktopServerDialer(store: peerStore, onLog: log.add),
      ),
      log: log.add,
    )..start();
    data.devicePeersWork = devicePeers;
    screens = DeviceScreens(
      start: (_) async => throw const LiveScreenRefused('no devices here'),
      peer: devicePeers.link,
    );
    peerTunnels = PeerTunnels(link: devicePeers.link, log: log.add);
    sync = ServerPeerCheckoutSync.overPeers(devicePeers, log: log.add);
    peerRuns = PeerFlutterRuns(
      link: devicePeers.link,
      links: () => [
        for (final peer in devicePeers.peers) ?devicePeers.link(peer.id),
      ],
      sync: sync,
    )..tunnels = peerTunnels;
    fixture.work.peers = peerRuns;
    deviceTools = DeviceToolSet(devices, peers: devicePeers);
    flutterTools = FlutterToolSet(
      apps: fixture.work.apps,
      loop: fixture.work.loop,
      rows: CheckoutRows(database),
      configurations: fixture.work.configurations,
      peers: peerRuns,
    );
    data
      ..flutterWork = fixture.work
      ..hostDevicesWork = ServerHostDevicesWork(
        tools: deviceTools,
        localTools: DeviceToolSet(devices),
        hostName: 'windows-pc',
        os: 'windows',
        version: kHostVersion,
        protocol: kProtocolVersion,
        xcodeVersion: () async => null,
        screens: screens,
      )
      ..streamSources[kFlutterLogsStream] = PeerRelayedSource(
        local: fixture.work.logs,
        source: kFlutterLogsStream,
        peer: devicePeers.link,
      )
      ..streamSources[kRunOutputStream] = RunOutputSource(
        outputOf: fixture.work.loop.outputBytesOf,
        peer: devicePeers.link,
      )
      ..streamSources[kDeviceScreenStream] = screens;
  }

  /// `devicePeers.add` from the app on this machine, with [code] and the
  /// Mac's address.
  Future<DevicePeer> pair(String code, String address) async {
    final local = await localSocket();
    return (await local.send(
      DevicePeerAdd(code: code, address: address, label: 'mac'),
    )).value;
  }

  /// The data API as the app on this machine reaches it: its own socket.
  Future<HostDataLink> localSocket() async {
    final (client, host) = PipeEnd.pair();
    unawaited(server.serveConnection(host));
    final link = await HostDataLink.over(client, clientId: 'app');
    addTearDown(link.close);
    return link;
  }

  /// An agent's MCP call to [tool], as the endpoint runs it for session s1.
  Future<Object?> tool(String tool, Map<String, Object?> arguments) {
    final set = DeviceToolSet.handles(tool) ? deviceTools : flutterTools;
    return set.call(tool, Map<String, dynamic>.of(arguments), 's1')!;
  }

  /// Registers [path] as checkout `rw` on this machine.
  void addCheckout(String id, String path) {
    final at = DateTime.utc(2026, 12, 11).toIso8601String();
    database
      ..execute(
        'INSERT OR IGNORE INTO execution_environments '
        '(id, kind, name, created_at) '
        "VALUES ('$localHostEnvironmentId', 'windowsNative', 'This PC', ?);",
        [at],
      )
      ..execute(
        'INSERT INTO repositories (id, project_id, name, environment_id, '
        "path, created_at) VALUES (?, 'p1', 'e2e', "
        "'$localHostEnvironmentId', ?, ?);",
        [id, path, at],
      );
  }

  Future<void> close() async {
    peerRuns.close();
    await peerTunnels.close();
    await screens.close();
    await devicePeers.close();
    await devices.close();
    await fixture.close();
  }
}

/// A git repository in a temporary folder: a Flutter app's two files,
/// committed.
class GitRepo {
  GitRepo() : dir = tempFolder('e2e_repo_') {
    git(['init', '-q', '-b', 'main']);
    write('pubspec.yaml', appPubspec);
    write('lib/main.dart', 'void main() {}\n');
    write('.gitignore', '.dart_tool/\n');
    git(['add', '-A']);
    git(['commit', '-q', '-m', 'first']);
  }

  final Directory dir;

  String get path => dir.path;

  void write(String relative, String text) {
    File(p.joinAll([dir.path, ...relative.split('/')]))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(text);
  }

  String git(List<String> args) {
    final result = Process.runSync('git', [
      '-c',
      'user.name=E2E',
      '-c',
      'user.email=e2e@example.invalid',
      '-c',
      'commit.gpgsign=false',
      ...args,
    ], workingDirectory: dir.path);
    if (result.exitCode != 0) {
      fail('git ${args.join(' ')}: ${result.stderr}');
    }
    return '${result.stdout}'.trim();
  }
}
