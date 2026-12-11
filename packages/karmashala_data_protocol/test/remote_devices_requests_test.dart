import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:test/test.dart';

void main() {
  test('a remote device id splits into its peer and its own id', () {
    expect(remoteDeviceId('mac', 'ABC-123'), 'mac/ABC-123');
    final split = splitRemoteDeviceId('mac/emulator-5554')!;
    expect(split.peerId, 'mac');
    expect(split.localId, 'emulator-5554');
    expect(splitRemoteDeviceId('emulator-5554'), isNull);
    expect(splitRemoteDeviceId('/x'), isNull);
    expect(splitRemoteDeviceId('x/'), isNull);
  });

  test('hostDevices.call carries its tool and arguments', () {
    final request = DataRequest.fromJson('hostDevices.call', {
      'tool': 'device_screenshot',
      'arguments': {'udid': 'ABC'},
    });
    expect(request, isA<HostDeviceCall>());
    final call = request as HostDeviceCall;
    expect(call.tool, 'device_screenshot');
    expect(call.arguments, {'udid': 'ABC'});
    expect(call.argumentsToJson()['tool'], 'device_screenshot');
  });

  test('devicePeers.add keeps its code, address and name', () {
    final add =
        DataRequest.fromJson('devicePeers.add', {
              'code': 'CODE',
              'address': '10.0.0.2:47820',
              'name': 'Mac mini',
            })
            as DevicePeerAdd;
    expect(add.code, 'CODE');
    expect(add.address, '10.0.0.2:47820');
    expect(add.label, 'Mac mini');
  });

  test('a peer and an inventory round-trip through JSON', () {
    const host = HostMachine(
      name: 'mac-mini',
      os: 'macos',
      version: '1.34.28',
      protocol: 31,
      xcode: '26.1',
    );
    final peer = DevicePeer(
      id: 'mac',
      name: 'Mac mini',
      state: DevicePeerState.connected,
      route: 'lan',
      host: host,
      lastSeenAt: DateTime.utc(2026, 12, 11),
    );
    final back = DevicePeer.fromJson(peer.toJson());
    expect(back.toJson(), peer.toJson());
    expect(DevicePeerState.parse('nonsense'), DevicePeerState.offline);

    const inventory = HostDeviceInventory(
      host: host,
      listing: {'devices': <Object?>[], 'simulators': <Object?>[]},
    );
    final again = const HostDevicesList().resultFromJson(inventory.toJson());
    expect(again.host.xcode, '26.1');
    expect(again.listing.containsKey('host'), isFalse);
    expect(again.listing['simulators'], isEmpty);
  });
}
