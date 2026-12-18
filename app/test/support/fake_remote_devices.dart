part of 'fake_data_server.dart';

/// The server's remote devices, in memory (docs/design/remote-devices.md):
/// the device peers `devicePeers.*` keeps, and what `hostDevices.call`
/// answers each tool with. No machine is dialled. [available] false refuses
/// both families as `unavailable`, as a server without the feature does.
class FakeRemoteDevices {
  FakeRemoteDevices._();

  var available = true;

  /// The machines this server uses devices on.
  final peers = <DevicePeer>[];

  /// What `list_devices` answers: the merged listing, with `host` on every
  /// remote row. `peers` is added from [peers].
  Map<String, Object?> listing = const {
    'devices': <Object?>[],
    'avds': <Object?>[],
    'simulators': <Object?>[],
  };

  /// What `device_screenshot` answers for a device id: PNG bytes.
  final screens = <String, Uint8List>{};

  /// Every `hostDevices.call`, in order.
  final calls = <HostDeviceCall>[];

  /// What the next `devicePeers.add` is refused with, when set.
  DataRefused? refuseAdd;

  /// Each `devicePeers.add` asked for.
  final added = <DevicePeerAdd>[];

  Object? _handle(DataRequest<Object?> request) {
    if (!available) {
      throw const DataRefused.unavailable('no remote devices on this server');
    }
    return switch (request) {
      DevicePeersList() => [...peers],
      final DevicePeerAdd add => _add(add),
      DevicePeerRemove(:final id) => _remove(id),
      HostDevicesList() => throw const DataRefused.denied(
        'hostDevices.list is for a peer, not this client',
      ),
      final HostDeviceCall call => _call(call),
      final HostDeviceTouch touch => _touch(touch),
      _ => throw StateError('not a remote devices request: $request'),
    };
  }

  /// The devices whose `device.screen` stream opens; any other ends at once,
  /// before a frame, as a server with no live screen of it does.
  final liveScreens = <String>{};

  /// Every `hostDevices.touch` batch, in order.
  final touches = <HostDeviceTouch>[];

  /// What every `hostDevices.touch` is refused with, when set.
  DataRefused? refuseTouch;

  final _screenStreams = <String, StreamController<DataStreamItems>>{};
  final _screenBacklog = <String, List<DataStreamItems>>{};
  var _screenIds = 0;

  /// Whether a window has [deviceId]'s live screen open now.
  bool watchingScreen(String deviceId) => _screenStreams.containsKey(deviceId);

  /// Sends [items] on [deviceId]'s live screen as one batch — held until a
  /// window opens it. [dropped] counts what the server did not send.
  void screen(
    String deviceId,
    List<DeviceScreenItem> items, {
    int dropped = 0,
    String? ended,
  }) {
    final batch = DataStreamItems(
      0,
      [for (final item in items) item.toJson()],
      dropped: dropped,
      ended: ended,
    );
    final open = _screenStreams[deviceId];
    if (open == null) {
      (_screenBacklog[deviceId] ??= []).add(batch);
      return;
    }
    open.add(batch);
    if (ended != null) unawaited(open.close());
  }

  Stream<DataStreamItems> _openScreen(String key) {
    late final StreamController<DataStreamItems> controller;
    final id = ++_screenIds;
    controller = StreamController<DataStreamItems>(
      onListen: () {
        if (!available || !liveScreens.contains(key)) {
          controller
            ..add(DataStreamItems(id, const [], ended: 'no live screen'))
            ..close();
          return;
        }
        _screenStreams[key] = controller;
        for (final batch in _screenBacklog.remove(key) ?? const []) {
          controller.add(batch);
        }
      },
      onCancel: () => _screenStreams.remove(key),
    );
    return controller.stream;
  }

  DataAck _touch(HostDeviceTouch touch) {
    touches.add(touch);
    if (refuseTouch case final refusal?) throw refusal;
    return const DataAck();
  }

  DevicePeer _add(DevicePeerAdd add) {
    added.add(add);
    if (refuseAdd case final refusal?) throw refusal;
    final peer = DevicePeer(
      id: 'peer${peers.length + 1}',
      name: add.label ?? 'added-host',
      state: DevicePeerState.connected,
      route: 'lan',
    );
    peers.add(peer);
    return peer;
  }

  DataAck _remove(String id) {
    peers.removeWhere((peer) => peer.id == id);
    return const DataAck();
  }

  Object? _call(HostDeviceCall call) {
    calls.add(call);
    final id = (call.arguments['serial'] ?? call.arguments['udid']) as String?;
    switch (call.tool) {
      case 'list_devices':
        return {
          ...listing,
          'peers': [for (final peer in peers) peer.toJson()],
        };
      case 'device_screenshot':
        final bytes = screens[id];
        if (bytes == null) {
          throw DataRefused.notFound('no device $id');
        }
        return {
          '_mcpContent': [
            {
              'type': 'image',
              'data': base64Encode(bytes),
              'mimeType': 'image/png',
            },
            {'type': 'text', 'text': 'Screenshot of $id.'},
          ],
        };
      case 'device_tap':
      case 'device_key':
      case 'device_boot':
        return {'ok': true};
      default:
        throw DataRefused.invalid('${call.tool} is not a device tool');
    }
  }
}

/// A real, drawable grey PNG of [width] x [height] — what a screenshot is.
Uint8List fakePng(int width, int height) {
  Uint8List chunk(String type, List<int> data) {
    final body = [...type.codeUnits, ...data];
    final out = BytesBuilder()
      ..add(_u32(data.length))
      ..add(body)
      ..add(_u32(_crc32(body)));
    return out.toBytes();
  }

  final header = [..._u32(width), ..._u32(height), 8, 2, 0, 0, 0];
  final raw = BytesBuilder();
  final row = Uint8List(1 + width * 3)..fillRange(1, 1 + width * 3, 0x80);
  for (var y = 0; y < height; y++) {
    raw.add(row);
  }
  return (BytesBuilder()
        ..add(const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        ..add(chunk('IHDR', header))
        ..add(chunk('IDAT', ZLibEncoder().convert(raw.toBytes())))
        ..add(chunk('IEND', const [])))
      .toBytes();
}

List<int> _u32(int value) => [
  (value >> 24) & 0xFF,
  (value >> 16) & 0xFF,
  (value >> 8) & 0xFF,
  value & 0xFF,
];

int _crc32(List<int> bytes) {
  var crc = 0xFFFFFFFF;
  for (final byte in bytes) {
    crc ^= byte;
    for (var k = 0; k < 8; k++) {
      crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1;
    }
  }
  return crc ^ 0xFFFFFFFF;
}
