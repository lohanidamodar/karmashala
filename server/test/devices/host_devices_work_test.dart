import 'package:agent_cli/process.dart';
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_host/src/devices/device_screens.dart';
import 'package:karmashala_host/src/devices/host_devices_work.dart';
import 'package:karmashala_host/src/devices/server_device_claims.dart';
import 'package:karmashala_host/src/mcp/tools/server_tool_set.dart';
import 'package:test/test.dart';

import '../support/fake_command_runner.dart';
import 'support/device_rig.dart';

/// This machine's devices served to another machine's server
/// (`hostDevices.*`, docs/design/remote-devices.md), over a fake adb: the
/// list names the machine, a call runs the device tool here, and a peer may
/// run device tools on this machine's own ids only.
void main() {
  late DeviceRig rig;
  late ServerHostDevicesWork work;
  late int xcodeReads;

  setUp(() {
    xcodeReads = 0;
    final adb = FakeCommandRunner(
      environmentId: 'localPosix',
      responder: (request) {
        final args = request.arguments;
        if (args.contains('devices')) {
          return const CommandResult(
            exitCode: 0,
            stdout:
                'List of devices attached\n'
                'emulator-5554  device product:sdk model:Pixel transport_id:7\n',
            stderr: '',
          );
        }
        if (args.contains('wm')) {
          return const CommandResult(
            exitCode: 0,
            stdout: 'Physical size: 1080x2400',
            stderr: '',
          );
        }
        return const CommandResult(exitCode: 0, stdout: '', stderr: '');
      },
    );
    rig = DeviceRig(runner: adb, simulators: false);
    work = ServerHostDevicesWork(
      tools: rig.tools,
      hostName: 'mac-mini',
      os: 'macos',
      version: '1.34.28',
      protocol: 31,
      xcodeVersion: () async {
        xcodeReads++;
        return 'Xcode 16.2';
      },
    );
  });

  tearDown(() => rig.dispose());

  Matcher refused(DataRefusalCode code, String words) => throwsA(
    isA<DataRefused>()
        .having((r) => r.code, 'code', code)
        .having((r) => r.message, 'message', contains(words)),
  );

  test('the list names this machine and carries list_devices\' answer, the '
      'Xcode read once', () async {
    final inventory =
        await work.handle(const HostDevicesList(), device: 'win-box')
            as HostDeviceInventory;
    expect(inventory.host.name, 'mac-mini');
    expect(inventory.host.os, 'macos');
    expect(inventory.host.version, '1.34.28');
    expect(inventory.host.protocol, 31);
    expect(inventory.host.xcode, 'Xcode 16.2');
    final devices = inventory.listing['devices']! as List;
    expect((devices.single as Map)['serial'], 'emulator-5554');
    expect(inventory.listing, contains('avds'));
    expect(inventory.listing, contains('simulators'));
    // On the wire: the listing's keys and `host` side by side.
    final json = HostDevicesList().resultToJson(inventory)! as Map;
    expect(json['host'], isA<Map>());
    expect(json['devices'], isA<List>());

    await work.handle(const HostDevicesList());
    expect(xcodeReads, 1);
  });

  test('a call runs the device tool here, and a peer holds the device as '
      'peer:<device>', () async {
    final result = await work.handle(
      const HostDeviceCall(tool: 'device_tap', arguments: {'x': 540, 'y': 780}),
      device: 'win-box',
    );
    expect(result, isNotNull);
    final held = rig.claims.registry.held.single;
    expect(held.deviceId, 'emulator-5554');
    expect(held.holderSessionId, '${kPeerDeviceHolderPrefix}win-box');
    expect(held.holderTitle, kPeerDeviceHolderTitle);

    // A session here is told who is driving it.
    final second = await rig.call('device_tap', {'x': 1, 'y': 1}, 's1');
    expect(rigError(second), contains(kPeerDeviceHolderTitle));
  });

  test('list_devices by call is answered as JSON', () async {
    final result =
        await work.handle(
              const HostDeviceCall(tool: 'list_devices', arguments: {}),
              device: 'win-box',
            )
            as Map;
    expect(
      ((result['devices'] as List).single as Map)['serial'],
      'emulator-5554',
    );
  });

  test('a touch with no live screen is unavailable; a peer\'s touch on '
      'another machine\'s device is refused', () async {
    const touches = [
      DeviceTouch(kind: DeviceTouchKind.down, pointer: 0, fx: .5, fy: .5),
    ];
    await expectLater(
      work.handle(
        const HostDeviceTouch(deviceId: 'emulator-5554', touches: touches),
        device: 'win-box',
      ),
      refused(DataRefusalCode.unavailable, 'no live screen of emulator-5554'),
    );
    final screens = DeviceScreens(start: (_) async => throw StateError('no'));
    addTearDown(screens.close);
    final withScreens = ServerHostDevicesWork(
      tools: rig.tools,
      hostName: 'mac-mini',
      os: 'macos',
      version: '1.34.28',
      protocol: 31,
      xcodeVersion: () async => null,
      screens: screens,
    );
    await expectLater(
      withScreens.handle(
        const HostDeviceTouch(deviceId: 'emulator-5554', touches: touches),
        device: 'win-box',
      ),
      refused(DataRefusalCode.unavailable, 'no live screen of emulator-5554'),
    );
    await expectLater(
      withScreens.handle(
        const HostDeviceTouch(deviceId: 'pc/emulator-5554', touches: touches),
        device: 'win-box',
      ),
      refused(DataRefusalCode.denied, 'another machine'),
    );
  });

  test('a tool outside the device family is refused', () async {
    for (final tool in ['list_sessions', 'session_send', 'flutter_run', '']) {
      await expectLater(
        work.handle(
          HostDeviceCall(tool: tool, arguments: const {}),
          device: 'win-box',
        ),
        refused(DataRefusalCode.denied, 'not a device tool'),
        reason: tool,
      );
    }
  });

  test(
    'a peer naming a device on another machine is refused: no chaining',
    () async {
      for (final arguments in [
        {'serial': 'mac/emulator-5554'},
        {'udid': 'mac/6F3A-1'},
        {'device': 'mac/emulator-5554'},
        {'name': 'mac/Pixel_8'},
      ]) {
        await expectLater(
          work.handle(
            HostDeviceCall(tool: 'device_screenshot', arguments: arguments),
            device: 'win-box',
          ),
          refused(DataRefusalCode.denied, 'another machine'),
          reason: '$arguments',
        );
      }
      expect(rig.claims.registry.held, isEmpty);
    },
  );

  test('the local socket is not refused a prefixed id here: the tool '
      'answers it', () async {
    await expectLater(
      work.handle(
        const HostDeviceCall(
          tool: 'device_tap',
          arguments: {'serial': 'mac/emulator-5554', 'x': 1, 'y': 1},
        ),
      ),
      throwsA(
        isA<DataRefused>().having(
          (r) => r.code,
          'code',
          DataRefusalCode.failed,
        ),
      ),
    );
  });

  test(
    'a tool\'s failure is refused with the words an agent would read',
    () async {
      await expectLater(
        work.handle(
          const HostDeviceCall(
            tool: 'device_tap',
            arguments: {'serial': 'emulator-9999', 'x': 1, 'y': 1},
          ),
          device: 'win-box',
        ),
        refused(DataRefusalCode.failed, 'emulator-9999'),
      );
    },
  );

  test('rows a peer of this machine lent it are not this machine\'s to '
      'offer', () async {
    final merged = ServerHostDevicesWork(
      tools: _Listing({
        'devices': [
          {'serial': 'emulator-5554'},
          {'serial': 'far/emulator-5556', 'host': 'far', 'hostName': 'Far'},
        ],
        'avds': [
          {'name': 'Pixel_8'},
          {'name': 'far/Pixel_9', 'host': 'far'},
        ],
        'simulators': <Object?>[],
        'iosDevices': [
          {'udid': '00008130-MINE', 'ready': true},
          {'udid': 'far/00008130-FAR', 'host': 'far', 'hostName': 'Far'},
        ],
        'iosNote': 'no Xcode',
        'peers': [
          {'id': 'far', 'name': 'Far', 'state': 'connected'},
        ],
      }),
      hostName: 'pc',
      os: 'windows',
      version: '1',
      protocol: 31,
      xcodeVersion: () async => null,
    );
    final inventory =
        await merged.handle(const HostDevicesList(), device: 'mac')
            as HostDeviceInventory;
    expect(inventory.listing, {
      'devices': [
        {'serial': 'emulator-5554'},
      ],
      'avds': [
        {'name': 'Pixel_8'},
      ],
      'simulators': <Object?>[],
      // A physical iPhone a peer lent this machine is not offered onward.
      'iosDevices': [
        {'udid': '00008130-MINE', 'ready': true},
      ],
      'iosNote': 'no Xcode',
    });
    expect(inventory.host.xcode, isNull);
    final called =
        await merged.handle(
              const HostDeviceCall(tool: 'list_devices', arguments: {}),
              device: 'mac',
            )
            as Map;
    expect(called.containsKey('peers'), isFalse);
    // The app on this machine reads the merged list whole.
    final local =
        await merged.handle(
              const HostDeviceCall(tool: 'list_devices', arguments: {}),
            )
            as Map;
    expect(local['peers'], hasLength(1));
    expect(local['devices'], hasLength(2));
  });

  test('a peer is served by this machine'
      's own tools, the app by the '
      'peer-aware ones', () async {
    final routed = _Listing({'from': 'peers'});
    final local = _Listing({'from': 'local'});
    final split = ServerHostDevicesWork(
      tools: routed,
      localTools: local,
      hostName: 'pc',
      os: 'windows',
      version: '1',
      protocol: 31,
      xcodeVersion: () async => null,
    );
    const tap = HostDeviceCall(
      tool: 'device_tap',
      arguments: {'serial': 'emulator-5554', 'x': 1, 'y': 1},
    );
    expect(await split.handle(tap, device: 'mac'), {'from': 'local'});
    expect(await split.handle(tap), {'from': 'peers'});
  });
}

class _Listing extends ServerToolSet {
  _Listing(this.listing);

  final Map<String, Object?> listing;

  @override
  List<Map<String, Object?>> get schemas => const [];

  @override
  Future<Object?>? call(
    String tool,
    Map<String, dynamic> arguments,
    String? callerSessionId,
  ) => Future.value(listing);
}
