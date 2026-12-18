part of '../data_request.dart';

// Remote devices (docs/design/remote-devices.md). Two families:
// `hostDevices.*` is what a peer asks of the machine whose devices it uses —
// served to a link holding `device_host` — and `devicePeers.*` is what a
// client asks of its own server about the machines it uses devices on.

DataRequest<Object?>? _remoteDevicesRequestFromJson(
  String kind,
  _Arguments args,
) => switch (kind) {
  HostDevicesList.name => const HostDevicesList(),
  HostDeviceCall.name => HostDeviceCall(
    tool: args.string('tool'),
    arguments: args.value('arguments', (json) => json),
  ),
  HostDeviceTouch.name => HostDeviceTouch(
    deviceId: args.string('deviceId'),
    touches: args.objects('touches', DeviceTouch.fromJson),
  ),
  DevicePeersList.name => const DevicePeersList(),
  DevicePeerAdd.name => DevicePeerAdd(
    code: args.string('code'),
    address: args.optionalString('address'),
    label: args.optionalString('name'),
  ),
  DevicePeerRemove.name => DevicePeerRemove(args.string('id')),
  _ => null,
};

/// What a peer asks of the machine whose devices it uses. Answered when the
/// work is done.
sealed class HostDevicesRequest<R> extends DataRequest<R> {
  const HostDevicesRequest();
}

/// This machine and every device it can drive: `list_devices`' own answer
/// under `devices`/`avds`/`simulators`/`iosNote`, plus `host`
/// ([HostDeviceInventory.host]).
final class HostDevicesList extends HostDevicesRequest<HostDeviceInventory> {
  const HostDevicesList();

  static const String name = 'hostDevices.list';

  @override
  String get kind => name;

  @override
  Map<String, Object?> argumentsToJson() => const {};

  @override
  Object? resultToJson(HostDeviceInventory result) => result.toJson();

  @override
  HostDeviceInventory resultFromJson(Object? json) =>
      _decode(kind, () => HostDeviceInventory.fromJson(_object(json, kind)));
}

/// One `device_*` tool run on this machine, with this machine's own device
/// ids in [arguments]. Answered with the tool's own result, as JSON: what the
/// MCP endpoint would have answered a local agent (text, or `_mcpContent`
/// blocks with images as base64).
final class HostDeviceCall extends HostDevicesRequest<Object?> {
  const HostDeviceCall({required this.tool, required this.arguments});

  static const String name = 'hostDevices.call';

  /// A `list_devices` or `device_*` tool name; anything else is refused.
  final String tool;
  final Map<String, Object?> arguments;

  @override
  String get kind => name;

  @override
  Map<String, Object?> argumentsToJson() => {
    'tool': tool,
    'arguments': arguments,
  };

  @override
  Object? resultToJson(Object? result) => result;

  @override
  Object? resultFromJson(Object? json) => json;
}

/// What a client asks of its own server about the machines it uses devices
/// on. Answered when the work is done.
sealed class DevicePeersRequest<R> extends DataRequest<R> {
  const DevicePeersRequest();
}

/// Every machine this server uses devices on, with how its link stands.
final class DevicePeersList extends DevicePeersRequest<List<DevicePeer>> {
  const DevicePeersList();

  static const String name = 'devicePeers.list';

  @override
  String get kind => name;

  @override
  Map<String, Object?> argumentsToJson() => const {};

  @override
  Object? resultToJson(List<DevicePeer> result) => [
    for (final peer in result) peer.toJson(),
  ];

  @override
  List<DevicePeer> resultFromJson(Object? json) => _decode(
    kind,
    () => [for (final item in _objects(json, kind)) DevicePeer.fromJson(item)],
  );
}

/// Pairs with another machine's server from the code its
/// `karmashala_host pair --grants device_host` printed, and starts using its
/// devices. [address] is `host:port` when the code names none. Answered with
/// the peer as it stands after the first dial.
final class DevicePeerAdd extends DevicePeersRequest<DevicePeer> {
  const DevicePeerAdd({required this.code, this.address, this.label});

  static const String name = 'devicePeers.add';

  final String code;
  final String? address;

  /// What to call it; the peer's own host name when null.
  final String? label;

  @override
  String get kind => name;

  @override
  Map<String, Object?> argumentsToJson() => {
    'code': code,
    'address': ?address,
    'name': ?label,
  };

  @override
  Object? resultToJson(DevicePeer result) => result.toJson();

  @override
  DevicePeer resultFromJson(Object? json) =>
      _decode(kind, () => DevicePeer.fromJson(_object(json, kind)));
}

/// Stops using a machine's devices and forgets its pairing.
final class DevicePeerRemove extends DevicePeersRequest<DataAck> {
  const DevicePeerRemove(this.id);

  static const String name = 'devicePeers.remove';

  final String id;

  @override
  String get kind => name;

  @override
  Map<String, Object?> argumentsToJson() => {'id': id};

  @override
  Object? resultToJson(DataAck result) => null;

  @override
  DataAck resultFromJson(Object? json) => const DataAck();
}

/// Touches on a device whose live screen ([kDeviceScreenStream]) this link
/// has open, in the order they happened: handed to that live view's own
/// input (scrcpy's control socket, WebDriverAgent). Refused `unavailable`
/// when no live screen of [deviceId] is open.
final class HostDeviceTouch extends HostDevicesRequest<DataAck> {
  const HostDeviceTouch({required this.deviceId, required this.touches});

  static const String name = 'hostDevices.touch';

  final String deviceId;
  final List<DeviceTouch> touches;

  @override
  String get kind => name;

  @override
  Map<String, Object?> argumentsToJson() => {
    'deviceId': deviceId,
    'touches': [for (final touch in touches) touch.toJson()],
  };

  @override
  Object? resultToJson(DataAck result) => null;

  @override
  DataAck resultFromJson(Object? json) => const DataAck();
}
