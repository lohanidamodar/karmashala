import 'dart:convert';
import 'dart:io';

import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';

import '../data/runs_work.dart';
import '../mcp/tools/device_tool_set.dart' show deviceToolSchemas;
import '../mcp/tools/server_tool_set.dart';
import 'device_screens.dart';
import 'server_device_claims.dart' show kPeerDeviceHolderPrefix;

/// This machine's devices served to another machine's server
/// (docs/design/remote-devices.md): `hostDevices.list` is this machine and
/// `list_devices`' answer for it; `hostDevices.call` runs one `list_devices`
/// or `device_*` tool here, exactly as the MCP endpoint runs it for a local
/// agent. A peer (a paired [device]) names this machine's own ids only, and
/// its claims are held as `peer:<device>`; the local socket (null) may name
/// any id, since the routing of a peer's id is the device tools' own.
class ServerHostDevicesWork implements HostDevicesWork {
  ServerHostDevicesWork({
    required ServerToolSet tools,
    ServerToolSet? localTools,
    required this.hostName,
    required this.os,
    required this.version,
    required this.protocol,
    Future<String?> Function()? xcodeVersion,
    DeviceScreens? screens,
  }) : _tools = tools,
       _localTools = localTools ?? tools,
       _readXcode = xcodeVersion ?? readXcodeVersion,
       _screens = screens;

  final ServerToolSet _tools;

  /// The live screens `hostDevices.touch` drives; null refuses every touch.
  final DeviceScreens? _screens;

  /// The tools as they run on this machine alone, never through a peer of
  /// its own: what a peer is served, so no answer chains across machines.
  final ServerToolSet _localTools;
  final String hostName;

  /// `macos`, `windows` or `linux` ([Platform.operatingSystem]).
  final String os;
  final String version;
  final int protocol;

  final Future<String?> Function() _readXcode;
  Future<String?>? _xcode;

  /// The tools a peer may run: `list_devices` and the `device_*` family.
  static final Set<String> allowedTools = {
    for (final schema in deviceToolSchemas) schema['name']! as String,
  };

  /// The arguments that name a device: `serial`/`udid`/`device` everywhere
  /// (`deviceIdIn`), and `device_boot`'s `name`.
  static const List<String> _deviceArguments = [
    'serial',
    'udid',
    'device',
    'name',
  ];

  @override
  Future<Object?> handle(
    HostDevicesRequest<Object?> request, {
    String? device,
  }) => switch (request) {
    HostDevicesList() => _list(device),
    HostDeviceCall(:final tool, :final arguments) => _call(
      tool,
      arguments,
      device,
    ),
    HostDeviceTouch(:final deviceId, :final touches) => _touch(
      deviceId,
      touches,
      device,
    ),
  };

  /// [touches] to [deviceId]'s live screen here, or — from the local socket
  /// — to a peer's, by its `<peer>/` prefix.
  Future<DataAck> _touch(
    String deviceId,
    List<DeviceTouch> touches,
    String? device,
  ) async {
    final screens = _screens;
    if (screens == null) {
      throw DataRefused.unavailable('no live screen of $deviceId is open');
    }
    await screens.touch(deviceId, touches, fromPeer: device != null);
    return const DataAck();
  }

  Future<HostDeviceInventory> _list(String? device) async {
    final listing = await _run('list_devices', const {}, device);
    return HostDeviceInventory(
      host: HostMachine(
        name: hostName,
        os: os,
        version: version,
        protocol: protocol,
        xcode: await (_xcode ??= _readXcode()),
      ),
      listing: _thisMachineOnly(
        listing is Map ? listing.cast<String, Object?>() : const {},
      ),
    );
  }

  Future<Object?> _call(
    String tool,
    Map<String, Object?> arguments,
    String? device,
  ) async {
    if (!allowedTools.contains(tool)) {
      throw DataRefused.denied(
        '$tool is not a device tool: hostDevices.call runs list_devices and '
        'the device_* tools only',
      );
    }
    if (device != null) {
      for (final key in _deviceArguments) {
        final id = arguments[key];
        if (id is String && splitRemoteDeviceId(id) != null) {
          throw DataRefused.denied(
            '$id is a device on another machine: this machine drives its own '
            'devices only, so name them as its list_devices does',
          );
        }
      }
    }
    final result = await _run(tool, arguments, device);
    // A peer's list is this machine's: a row it reaches through a peer of
    // its own is not this machine's to offer.
    if (device != null && tool == 'list_devices' && result is Map) {
      return _thisMachineOnly(result.cast<String, Object?>());
    }
    return result;
  }

  /// [tool] run here as the MCP endpoint runs it, its answer as JSON: a
  /// failure is refused with the words the agent would have read.
  Future<Object?> _run(
    String tool,
    Map<String, Object?> arguments,
    String? device,
  ) async {
    final Object? result;
    try {
      result =
          await ((device == null ? _tools : _localTools).call(
                tool,
                Map<String, dynamic>.of(arguments),
                device == null ? null : '$kPeerDeviceHolderPrefix$device',
              ) ??
              (throw DataRefused.unavailable('this server cannot run $tool')));
    } on DataRefused {
      rethrow;
    } on Object catch (error) {
      throw DataRefused(DataRefusalCode.failed, '$error');
    }
    try {
      return jsonDecode(jsonEncode(result));
    } on JsonUnsupportedObjectError catch (error) {
      throw DataRefused(
        DataRefusalCode.failed,
        '$tool answered something that is not JSON: ${error.unsupportedObject}',
      );
    }
  }

  /// [listing] without the rows a peer of this machine lent it (`host`) or
  /// the peers themselves — in every array, `iosDevices` (P4) included, so a
  /// physical iPhone another machine lent this one is never offered onward.
  static Map<String, Object?> _thisMachineOnly(Map<String, Object?> listing) =>
      {
        for (final MapEntry(:key, :value) in listing.entries)
          if (key != 'peers')
            key: value is List
                ? [
                    for (final row in value)
                      if (row is! Map || !row.containsKey('host')) row,
                  ]
                : value,
      };
}

/// The first line of `xcodebuild -version` (`Xcode 16.2`) on a Mac, or null:
/// elsewhere, and on a Mac without Xcode.
Future<String?> readXcodeVersion() async {
  if (!Platform.isMacOS) return null;
  try {
    final result = await Process.run('xcodebuild', const ['-version']);
    if (result.exitCode != 0) return null;
    final first = '${result.stdout}'.split('\n').first.trim();
    return first.isEmpty ? null : first;
  } on ProcessException {
    return null;
  }
}
