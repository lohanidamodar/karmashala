/// Remote devices through a peer (docs/design/remote-devices.md, P1): the
/// device tools of a Windows server with a Mac paired for its devices —
/// `list_devices` merging the peer's devices under prefixed ids, and every
/// other device tool with a prefixed id forwarded with the peer's own id.
library;

import 'dart:async';

import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_host/src/devices/peers/device_peers.dart';
import 'package:karmashala_host/src/mcp/tools/device_tool_set.dart';
import 'package:test/test.dart';

import '../../devices/peers/support/fake_peers.dart';
import '../../devices/support/device_rig.dart';
import '../../support/fake_command_runner.dart';

void main() {
  late DeviceRig rig;
  late DeviceToolSet tools;
  late DevicePeers peers;
  late FakePeerSession mac;

  /// A Windows server: no simulators, no Android SDK here, so every local
  /// answer is a note.
  Future<void> start({
    Duration listTimeout = const Duration(seconds: 5),
  }) async {
    rig = DeviceRig(
      runner: FakeCommandRunner(),
      androidSdk: false,
      simulators: false,
    );
    addTearDown(rig.dispose);
    mac = FakePeerSession(echoPeer(macInventory()));
    final store = tempPeerStore();
    await store.add(fakePairing(), name: 'Studio Mac');
    final slow = Completer<HostDeviceInventory>();
    addTearDown(() {
      if (!slow.isCompleted) slow.complete(macInventory());
    });
    await store.add(fakePairing(hostByte: '2'), name: 'slow');
    await store.add(fakePairing(hostByte: '3'), name: 'away');
    peers = DevicePeers(
      store: store,
      listTimeout: listTimeout,
      connect: (peer, _) async => switch (peer.id) {
        'studio-mac' => mac,
        'slow' => FakePeerSession(
          (request) => request is HostDevicesList
              ? slow.future
              : throw StateError('unexpected'),
        ),
        _ => throw StateError('nothing answered at 10.0.0.9:47820'),
      },
    )..start();
    addTearDown(peers.close);
    for (final id in ['studio-mac', 'slow', 'away']) {
      await peers.link(id)!.firstOutcome;
    }
    tools = DeviceToolSet(rig.devices, peers: peers);
  }

  Future<Object?> call(String tool, [Map<String, dynamic> args = const {}]) =>
      tools.call(tool, {...args}, 's1')!;

  test('list_devices merges a connected peer\'s devices under prefixed '
      'ids, and a peer that is down or slow is a note', () async {
    await start(listTimeout: const Duration(milliseconds: 200));
    final result = await call('list_devices') as Map<String, Object?>;

    final devices = (result['devices']! as List).cast<Map>();
    expect(devices.single['serial'], 'studio-mac/emulator-5554');
    expect(devices.single['host'], 'studio-mac');
    expect(devices.single['hostName'], 'Studio Mac');
    expect(devices.single['name'], 'Pixel 8');
    final simulators = (result['simulators']! as List).cast<Map>();
    expect(simulators.single['udid'], 'studio-mac/6F3A-UDID');
    expect(simulators.single['host'], 'studio-mac');
    final avds = (result['avds']! as List).cast<Map>();
    expect(avds.single['name'], 'studio-mac/Pixel_8');
    // A physical iPhone on the Mac (P4) is prefixed and tagged the same way.
    final phones = (result['iosDevices']! as List).cast<Map>();
    expect(phones.single['udid'], 'studio-mac/00008130-PHONE');
    expect(phones.single['host'], 'studio-mac');
    expect(phones.single['hostName'], 'Studio Mac');
    expect(phones.single['ready'], isTrue);
    expect(phones.single['connection'], 'usb');

    final peerRows = (result['peers']! as List).cast<Map>();
    expect(
      {for (final row in peerRows) row['id']: row['state']},
      {'studio-mac': 'connected', 'slow': 'connected', 'away': 'offline'},
    );
    final notes = (result['peerNotes']! as List).cast<String>();
    expect(notes, contains(contains('slow (slow) did not list its devices')));
    expect(notes, contains(contains('away (away) is offline')));
    expect(result['iosNote'], contains('Studio Mac'));
    expect(result['iosNote'], contains('studio-mac/<udid>'));
    // This machine's own note is untouched.
    expect(result['androidNote'], contains('ANDROID_HOME'));
  });

  test('local rows carry no host', () async {
    await start();
    final local =
        await tools.callLocal('list_devices', {}, 's1') as Map<String, Object?>;
    expect(local.containsKey('peers'), isFalse);
    expect(local['iosNote'], contains('this host is not one'));
  });

  test('a prefixed tap or screenshot reaches the peer with its own id, and '
      'its answer comes back unchanged', () async {
    await start();
    final tap = await call('device_tap', {
      'serial': 'studio-mac/6F3A-UDID',
      'x': 10,
      'y': 20,
    });
    expect(tap, {
      'tool': 'device_tap',
      'arguments': {'serial': '6F3A-UDID', 'x': 10, 'y': 20},
    });
    final shot = await call('device_screenshot', {
      'udid': 'studio-mac/6F3A-UDID',
    });
    expect((shot! as Map)['arguments'], {'udid': '6F3A-UDID'});
    final boot = await call('device_boot', {'name': 'studio-mac/Pixel_8'});
    expect((boot! as Map)['arguments'], {'name': 'Pixel_8'});
    final launch = await call('device_launch_app', {
      'udid': 'studio-mac/00008130-PHONE',
      'appId': 'com.example.app',
    });
    expect((launch! as Map)['arguments'], {
      'udid': '00008130-PHONE',
      'appId': 'com.example.app',
    });

    final forwarded = [
      for (final request in mac.requests)
        if (request is HostDeviceCall) request.tool,
    ];
    expect(forwarded, [
      'device_tap',
      'device_screenshot',
      'device_boot',
      'device_launch_app',
    ]);
  });

  test('an unknown peer is refused, naming the ones there are', () async {
    await start();
    await expectLater(
      call('device_tap', {'serial': 'nowhere/X', 'x': 1, 'y': 1}),
      throwsA(
        predicate(
          (e) =>
              '$e'.contains('no machine "nowhere"') &&
              '$e'.contains('studio-mac'),
        ),
      ),
    );
  });

  test('an offline peer is refused, naming it', () async {
    await start();
    await expectLater(
      call('device_screenshot', {'serial': 'away/emulator-5554'}),
      throwsA(
        predicate(
          (e) =>
              '$e'.contains('away (away)') && '$e'.contains('nothing answered'),
        ),
      ),
    );
  });

  test('a bare id stays on this machine and never reaches a peer', () async {
    await start();
    await expectLater(
      call('device_tap', {'serial': 'emulator-5554', 'x': 1, 'y': 1}),
      throwsA(anything),
    );
    expect(mac.requests.whereType<HostDeviceCall>(), isEmpty);
  });

  test('ids on two machines in one call are refused', () async {
    await start();
    await expectLater(
      call('device_tap', {'serial': 'studio-mac/A', 'udid': 'away/B'}),
      throwsA(predicate((e) => '$e'.contains('one call drives one device'))),
    );
  });
}
