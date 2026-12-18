import 'dart:convert';
import 'dart:io';

import 'package:agent_cli/process.dart';

import '../domain/device_driver.dart' show DeviceRefusal;
import '../domain/ios_physical_device.dart';

/// Reads the file `devicectl --json-output` wrote, or null when there is none.
typedef DevicectlOutputReader = Future<String?> Function(String path);

/// Where the next `--json-output` file goes.
typedef DevicectlOutputPath = String Function();

/// An app installed on a physical iOS device, as `device info apps` lists it.
class IosInstalledApp {
  const IosInstalledApp({
    required this.bundleId,
    this.name,
    this.version,
    this.url,
    this.builtByDeveloper = false,
  });

  final String bundleId;
  final String? name;
  final String? version;

  /// The bundle's location on the device (`file:///private/var/…/X.app/`):
  /// what a running process's executable path starts with.
  final String? url;

  /// Signed for development — what `flutter run` and Xcode put there.
  final bool builtByDeveloper;
}

/// One process on a physical iOS device (`device info processes`).
class IosRunningProcess {
  const IosRunningProcess({required this.pid, required this.executable});

  final int pid;

  /// The executable's path or file URL on the device.
  final String executable;
}

// ---------------------------------------------------------------------------
// Parsing. devicectl's JSON is versioned (`info.jsonVersion`) and Apple does
// not promise its shape, so every reader here takes what it can and skips a
// row it cannot read rather than failing the whole listing.
// ---------------------------------------------------------------------------

Map<String, Object?>? _map(Object? value) =>
    value is Map ? value.cast<String, Object?>() : null;

Iterable<Map<String, Object?>> _maps(Object? value) sync* {
  if (value is! List) return;
  for (final item in value) {
    if (item is Map) yield item.cast<String, Object?>();
  }
}

String? _string(Object? value) {
  if (value is String && value.trim().isNotEmpty) return value.trim();
  return null;
}

Map<String, Object?>? _decode(String raw) {
  try {
    return _map(jsonDecode(raw));
  } on FormatException {
    return null;
  }
}

Map<String, Object?> _result(String raw) =>
    _map(_decode(raw)?['result']) ?? const {};

/// The physical iOS devices in `devicectl list devices --json-output`. Watches,
/// TVs, Vision Pros and anything virtual are left out: none of them is a
/// phone this app can put a build on.
List<IosPhysicalDevice> parseDevicectlDevices(String raw) => [
  for (final row in _maps(_result(raw)['devices'])) ?_deviceOf(row),
];

IosPhysicalDevice? _deviceOf(Map<String, Object?> row) {
  final hardware = _map(row['hardwareProperties']) ?? const {};
  final properties = _map(row['deviceProperties']) ?? const {};
  final connection = _map(row['connectionProperties']) ?? const {};
  final platform = _string(hardware['platform']);
  if (platform != null && platform != 'iOS' && platform != 'iPadOS') {
    return null;
  }
  final reality = _string(hardware['reality']);
  if (reality != null && reality != 'physical') return null;
  final identifier = _string(row['identifier']);
  final udid = _string(hardware['udid']) ?? identifier;
  if (udid == null) return null;
  return IosPhysicalDevice(
    udid: udid,
    identifier: identifier,
    name:
        _string(properties['name']) ??
        _string(hardware['marketingName']) ??
        udid,
    model:
        _string(hardware['marketingName']) ?? _string(hardware['productType']),
    osVersion: _string(properties['osVersionNumber']),
    connection: IosDeviceConnection.fromTransport(connection['transportType']),
    state: _stateOf(properties, connection),
  );
}

IosDeviceState _stateOf(
  Map<String, Object?> properties,
  Map<String, Object?> connection,
) {
  final pairing = _string(connection['pairingState']);
  if (pairing != null && pairing != 'paired') return IosDeviceState.unpaired;
  final tunnel = _string(connection['tunnelState']);
  if (tunnel == 'unavailable') return IosDeviceState.unavailable;
  if (_string(properties['developerModeStatus']) == 'disabled') {
    return IosDeviceState.developerModeOff;
  }
  if (tunnel == 'connected') return IosDeviceState.connected;
  // `disconnected` is "no tunnel yet": the next command opens one. A missing
  // tunnelState with a transport is the same; neither is a reachable device.
  if (tunnel == 'disconnected' || connection['transportType'] != null) {
    return IosDeviceState.available;
  }
  return IosDeviceState.unavailable;
}

/// The apps in `devicectl device info apps --json-output`.
List<IosInstalledApp> parseDevicectlApps(String raw) => [
  for (final row in _maps(_result(raw)['apps']))
    if (_string(row['bundleIdentifier']) case final bundleId?)
      IosInstalledApp(
        bundleId: bundleId,
        name: _string(row['name']),
        version: _string(row['version']),
        url: _string(row['url']),
        builtByDeveloper: row['builtByDeveloper'] == true,
      ),
];

/// The processes in `devicectl device info processes --json-output`.
List<IosRunningProcess> parseDevicectlProcesses(String raw) => [
  for (final row in _maps(_result(raw)['runningProcesses']))
    if ((row['processIdentifier'], _string(row['executable'])) case (
      final int pid,
      final String executable,
    ))
      IosRunningProcess(pid: pid, executable: executable),
];

/// The pid `devicectl device process launch --json-output` reported, or null.
int? parseDevicectlLaunchPid(String raw) {
  final result = _result(raw);
  final pid =
      _map(result['process'])?['processIdentifier'] ??
      result['processIdentifier'];
  return pid is int ? pid : null;
}

/// The bundle id `devicectl device install app --json-output` installed.
String? parseDevicectlInstalledBundleId(String raw) {
  for (final row in _maps(_result(raw)['installedApplications'])) {
    final id = _string(row['bundleID']) ?? _string(row['bundleIdentifier']);
    if (id != null) return id;
  }
  return null;
}

/// The words in a devicectl JSON `error` — its description, then why, then
/// what to do — or null when the file carries none. Each may be a plain
/// string or `{"string": …}`, depending on the version.
String? parseDevicectlError(String raw) {
  final error = _map(_decode(raw)?['error']);
  if (error == null) return null;
  final info = _map(error['userInfo']) ?? const {};
  String? text(Object? value) =>
      _string(value) ?? _string(_map(value)?['string']);
  final parts = <String>[
    ?text(info['NSLocalizedDescription']),
    ?text(info['NSLocalizedFailureReason']),
    ?text(info['NSLocalizedRecoverySuggestion']),
  ];
  // The useful sentence is often one level down ("The device is locked").
  final underlying = _map(_map(info['NSUnderlyingError'])?['error']);
  final inner = _map(underlying?['userInfo']);
  if (inner != null) {
    final words = text(inner['NSLocalizedDescription']);
    if (words != null && !parts.contains(words)) parts.add(words);
  }
  if (parts.isEmpty) {
    final domain = _string(error['domain']);
    final code = error['code'];
    if (domain == null && code == null) return null;
    return '${domain ?? 'devicectl'} error ${code ?? '?'}';
  }
  return parts.join(' ');
}

/// [raw] — devicectl's own words for a failure — with a sentence in front for
/// the states a person has to fix on the phone: locked, Developer Mode, trust.
String describeDevicectlFailure(String raw) {
  final lower = raw.toLowerCase();
  final advice = lower.contains('locked')
      ? 'The device is locked: unlock it and try again — iOS will not '
            'launch an app on a locked phone.'
      : lower.contains('developer mode')
      ? 'Developer Mode is off on the device: turn it on in Settings → '
            'Privacy & Security → Developer Mode.'
      : lower.contains('not paired') ||
            lower.contains('pairing') ||
            lower.contains('trust')
      ? 'The device does not trust this Mac: unlock it and accept "Trust '
            'This Computer".'
      : lower.contains('invalid code signature') ||
            lower.contains('provisioning profile') ||
            lower.contains('untrusted developer') ||
            lower.contains('not been explicitly trusted')
      ? 'The build is not signed for this device: build it for a device '
            '(flutter build ios, or flutter_run) with a team that has this '
            'device in its profile, and trust the developer in Settings → '
            'General → VPN & Device Management if iOS asks.'
      : null;
  return advice == null ? raw : '$advice ($raw)';
}

/// Every `xcrun devicectl` interaction with physical iPhones and iPads on one
/// Mac, routed through a [CommandRunner]. Each command writes its answer to a
/// `--json-output` file, which is what is read: devicectl's stdout is prose
/// for people and changes between Xcode releases.
class DevicectlService {
  DevicectlService({
    required this.runner,
    DevicectlOutputReader? readOutput,
    DevicectlOutputPath? outputPath,
    this.executable = 'xcrun',
  }) : _readOutput = readOutput ?? _readAndDelete,
       _outputPath = outputPath ?? _tempOutputPath;

  final CommandRunner runner;

  /// The launcher: `xcrun` finds devicectl in the active Xcode.
  final String executable;

  final DevicectlOutputReader _readOutput;
  final DevicectlOutputPath _outputPath;

  /// How long a listing or a launch may take before it is given up on. A
  /// network device that is asleep is the usual reason one stalls.
  static const Duration commandTimeout = Duration(seconds: 90);

  /// How long an install may take: a large build over the network is minutes.
  static const Duration installTimeout = Duration(minutes: 10);

  static var _counter = 0;

  static String _tempOutputPath() =>
      '${Directory.systemTemp.path}${Platform.pathSeparator}'
      'karmashala_devicectl_${pid}_${++_counter}.json';

  static Future<String?> _readAndDelete(String path) async {
    final file = File(path);
    try {
      if (!file.existsSync()) return null;
      return await file.readAsString();
    } on FileSystemException {
      return null;
    } finally {
      try {
        if (file.existsSync()) file.deleteSync();
      } on FileSystemException {
        // A temp file left behind is not worth failing a command over.
      }
    }
  }

  /// The argv for `devicectl` [arguments], answering into [output].
  List<String> commandLine(List<String> arguments, String output) => [
    'devicectl',
    ...arguments,
    '--json-output',
    output,
  ];

  /// Runs devicectl [arguments] and answers its JSON output, or throws
  /// [DeviceRefusal] in devicectl's own words, made readable.
  Future<String> _run(
    List<String> arguments, {
    required String what,
    Duration timeout = commandTimeout,
  }) async {
    final output = _outputPath();
    final CommandResult result;
    try {
      result = await runner.run(
        CommandRequest(
          executable: executable,
          arguments: commandLine(arguments, output),
          timeout: timeout,
        ),
      );
    } on CommandException catch (error) {
      await _readOutput(output);
      throw DeviceRefusal(
        '$what: devicectl could not be run (${error.message}). It ships with '
        'Xcode 15 or later; check xcrun devicectl --version on this Mac.',
      );
    }
    final json = await _readOutput(output);
    final failure = json == null ? null : parseDevicectlError(json);
    if (!result.ok || failure != null) {
      final stderr = result.stderr.trim();
      final words =
          failure ??
          (stderr.isNotEmpty
              ? stderr
              : result.stdout.trim().isNotEmpty
              ? result.stdout.trim()
              : 'exit ${result.exitCode}');
      throw DeviceRefusal('$what failed: ${describeDevicectlFailure(words)}');
    }
    return json ?? '{}';
  }

  /// Every physical iOS device this Mac knows of, paired or not, reachable or
  /// not. Empty rather than throwing: "devicectl is not here" and "there are
  /// none" both mean nothing to list.
  Future<List<IosPhysicalDevice>> listDevices() async {
    try {
      return parseDevicectlDevices(
        await _run(const ['list', 'devices'], what: 'Listing iOS devices'),
      );
    } on DeviceRefusal {
      return const [];
    }
  }

  /// Installs [path] — a device-built `.app` or an `.ipa` — and answers the
  /// bundle id devicectl reported, or null when it did not say.
  Future<String?> installApp(String udid, String path) async =>
      parseDevicectlInstalledBundleId(
        await _run(
          ['device', 'install', 'app', '--device', udid, path],
          what: 'Installing $path on $udid',
          timeout: installTimeout,
        ),
      );

  /// Launches [bundleId], answering its pid when devicectl reported one.
  /// [terminateExisting] makes it a cold start. [payloadUrl] hands the app a
  /// URL to open, which is how a link is opened on a physical device.
  Future<int?> launchApp(
    String udid,
    String bundleId, {
    bool terminateExisting = false,
    String? payloadUrl,
  }) async => parseDevicectlLaunchPid(
    await _run([
      'device',
      'process',
      'launch',
      '--device',
      udid,
      if (terminateExisting) '--terminate-existing',
      if (payloadUrl != null) ...['--payload-url', payloadUrl],
      bundleId,
    ], what: 'Launching $bundleId on $udid'),
  );

  Future<List<IosInstalledApp>> listApps(String udid) async =>
      parseDevicectlApps(
        await _run([
          'device',
          'info',
          'apps',
          '--device',
          udid,
        ], what: 'Listing the apps on $udid'),
      );

  Future<List<IosRunningProcess>> listProcesses(String udid) async =>
      parseDevicectlProcesses(
        await _run([
          'device',
          'info',
          'processes',
          '--device',
          udid,
        ], what: 'Listing the processes on $udid'),
      );

  /// Stops [bundleId] on [udid]: its bundle's location from the app list,
  /// the process running out of it, then `process terminate --pid`. Answers
  /// false when it was not running — asking for a state that already holds.
  Future<bool> terminateApp(String udid, String bundleId) async {
    final apps = await listApps(udid);
    final app = apps.where((a) => a.bundleId == bundleId).firstOrNull;
    if (app == null) {
      throw DeviceRefusal(
        '$bundleId is not installed on $udid, so there is nothing to stop.',
      );
    }
    final pids = runningPidsOf(app, await listProcesses(udid));
    for (final pid in pids) {
      await _run([
        'device',
        'process',
        'terminate',
        '--device',
        udid,
        '--pid',
        '$pid',
      ], what: 'Stopping $bundleId (pid $pid) on $udid');
    }
    return pids.isNotEmpty;
  }
}

/// The pids of [processes] running out of [app]'s bundle. Compared as paths
/// with the `file://` scheme and any `/private` prefix taken off: devicectl
/// spells the app's location one way and the executable the other.
List<int> runningPidsOf(
  IosInstalledApp app,
  List<IosRunningProcess> processes,
) {
  final url = app.url;
  if (url == null) return const [];
  String plain(String value) {
    var path = value.startsWith('file://')
        ? Uri.decodeFull(value.substring('file://'.length))
        : value;
    if (path.startsWith('/private/')) path = path.substring('/private'.length);
    return path.endsWith('/') ? path : '$path/';
  }

  final bundle = plain(url);
  return [
    for (final process in processes)
      if (plain(process.executable).startsWith(bundle)) process.pid,
  ];
}
