import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_host/src/devices/peers/device_peer_store.dart';
import 'package:karmashala_host/src/devices/peers/peer_link.dart';
import 'package:karmashala_remote/client.dart';
import 'package:karmashala_remote/remote.dart';
import 'package:test/test.dart';

/// A pairing record as `devicePeers.add` saves one, for host [hostByte]
/// (`'1'` → `1111…`).
CompanionPairing fakePairing({
  String hostByte = '1',
  String hostName = 'Studio-Mac.local',
  List<Capability> grants = const [Capability.deviceHost],
}) => CompanionPairing(
  hostId: DeviceId.parse(hostByte * 32),
  deviceId: DeviceId.parse('a' * 32),
  deviceKey: Uint8List.fromList(List.generate(32, (i) => i + 1)),
  capabilities: CapabilitySet.of(grants),
  relay: Uri.parse('https://invalid.local'),
  generation: 0,
  hostName: hostName,
  directEndpoint: '192.168.1.20:47820',
);

/// A store in a fresh temporary directory, deleted after the test.
DevicePeerStore tempPeerStore() {
  final dir = Directory.systemTemp.createTempSync('device_peers_');
  addTearDown(() {
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException {
      // A write still landing; the OS cleans temp.
    }
  });
  return DevicePeerStore(
    '${dir.path}${Platform.pathSeparator}'
    '$kDevicePeersFileName',
  );
}

/// A peer's server as its link would answer: [answer] decides each request,
/// and every request is kept in [requests].
class FakePeerSession implements PeerSession {
  FakePeerSession(this.answer, {this.route = 'lan', this.stream});

  final FutureOr<Object?> Function(DataRequest<Object?> request) answer;

  /// What a `dataStreamOpen` follows; null opens nothing (an empty stream).
  final Stream<DataStreamItems> Function(String source, String key)? stream;

  @override
  final String? route;

  final requests = <DataRequest<Object?>>[];

  /// Every stream opened, as `(source, key)`.
  final opened = <(String, String)>[];

  @override
  Stream<DataStreamItems> openStream(String source, String key) {
    opened.add((source, key));
    return stream?.call(source, key) ?? const Stream.empty();
  }

  final _done = Completer<void>();

  /// The link dropping, from the far side.
  void drop() {
    if (!_done.isCompleted) _done.complete();
  }

  @override
  Future<R> send<R>(DataRequest<R> request) async {
    requests.add(request);
    return await answer(request) as R;
  }

  @override
  Future<void> get done => _done.future;

  final _held = StreamController<bool>.broadcast(sync: true);

  @override
  Stream<bool> get held => _held.stream;

  /// The link held for a resume ([on]), or resumed.
  void hold(bool on) => _held.add(on);

  @override
  Future<void> close() async => drop();
}

/// A Mac's answer to `hostDevices.list`: one booted simulator, one
/// emulator, one AVD.
HostDeviceInventory macInventory({String name = 'Studio-Mac'}) =>
    HostDeviceInventory(
      host: HostMachine(
        name: name,
        os: 'macos',
        version: '1.34.28',
        protocol: 31,
        xcode: '26.1',
      ),
      listing: {
        'devices': [
          {
            'serial': 'emulator-5554',
            'name': 'Pixel 8',
            'platform': 'android',
            'ready': true,
          },
        ],
        'avds': [
          {'name': 'Pixel_8', 'running': true},
        ],
        'simulators': [
          {
            'udid': '6F3A-UDID',
            'name': 'iPhone 17 Pro',
            'platform': 'ios',
            'running': true,
          },
        ],
        // A physical iPhone on the Mac (P4, devicectl).
        'iosDevices': [
          {
            'udid': '00008130-PHONE',
            'name': 'Test iPhone',
            'platform': 'ios',
            'model': 'iPhone 15 Pro',
            'osVersion': '18.1',
            'connection': 'usb',
            'state': 'connected',
            'ready': true,
            'missingReason': 'A physical iPhone: no screenshot…',
          },
        ],
      },
    );

/// Answers every `hostDevices.list` with [inventory] and every
/// `hostDevices.call` with `{tool, arguments}` echoed back.
FutureOr<Object?> Function(DataRequest<Object?>) echoPeer(
  HostDeviceInventory inventory,
) =>
    (request) => switch (request) {
      HostDevicesList() => inventory,
      HostDeviceCall(:final tool, :final arguments) => {
        'tool': tool,
        'arguments': arguments,
      },
      _ => throw const DataRefused.denied('only hostDevices.*'),
    };
