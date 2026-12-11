/// Physical iPhones on a Mac server (remote devices P4): `list_devices`'
/// `iosDevices`, and every device tool resolving their udids to the devicectl
/// driver — which does what devicectl can and refuses the rest in words.
///
/// The devicectl JSON here is **constructed** from Apple's documented shape,
/// not captured from a device.
library;

import 'dart:convert';

import 'package:agent_cli/process.dart';
import 'package:karmashala_devices/karmashala_devices.dart';
import 'package:test/test.dart';

import '../../devices/support/device_rig.dart';
import '../../support/fake_command_runner.dart';

const _udid = '00008130-001A2B3C4D5E6F70';

Map<String, Object?> _phone({
  String udid = _udid,
  String name = 'Test iPhone',
  String developerMode = 'enabled',
}) => {
  'connectionProperties': {
    'pairingState': 'paired',
    'transportType': 'wired',
    'tunnelState': 'connected',
  },
  'deviceProperties': {
    'name': name,
    'osVersionNumber': '18.1',
    'developerModeStatus': developerMode,
  },
  'hardwareProperties': {
    'marketingName': 'iPhone 15 Pro',
    'platform': 'iOS',
    'reality': 'physical',
    'udid': udid,
  },
  'identifier': 'CORE-$udid',
};

String _ok(Map<String, Object?> result) => jsonEncode({
  'info': {'outcome': 'success', 'jsonVersion': 2},
  'result': result,
});

void main() {
  late DeviceRig rig;
  late FakeCommandRunner devicectlRunner;

  setUp(() {
    final files = <String, String>{};
    var next = 0;
    devicectlRunner = FakeCommandRunner(
      responder: (request) {
        final args = request.arguments;
        final at = args.indexOf('--json-output');
        files[args[at + 1]] = switch (args.sublist(1, at)) {
          ['list', 'devices'] => _ok({
            'devices': [
              _phone(),
              _phone(
                udid: 'OFF-UDID',
                name: 'Old iPad',
                developerMode: 'disabled',
              ),
            ],
          }),
          ['device', 'process', 'launch', ...] => _ok({
            'process': {'processIdentifier': 4242},
          }),
          _ => _ok({}),
        };
        return const CommandResult(exitCode: 0, stdout: '', stderr: '');
      },
    );
    rig = DeviceRig(
      runner: FakeCommandRunner(),
      androidSdk: false,
      simulators: true,
      devicectl: DevicectlService(
        runner: devicectlRunner,
        outputPath: () => '/tmp/devicectl-${next++}.json',
        readOutput: (path) async => files.remove(path),
      ),
    );
    addTearDown(rig.dispose);
  });

  test('list_devices lists physical iPhones under iosDevices, ready or with '
      'the reason they are not', () async {
    final listing = rigOk(await rig.call('list_devices', const {}, 's1'));
    final phones = (listing['iosDevices'] as List).cast<Map>();
    expect(phones, hasLength(2));
    final ready = phones.firstWhere((p) => p['udid'] == _udid);
    expect(ready, {
      'udid': _udid,
      'name': 'Test iPhone',
      'platform': 'ios',
      'model': 'iPhone 15 Pro',
      'osVersion': '18.1',
      'connection': 'usb',
      'state': 'connected',
      'ready': true,
      'missingReason': kIosDeviceLimits,
    });
    final off = phones.firstWhere((p) => p['udid'] == 'OFF-UDID');
    expect(off['ready'], isFalse);
    expect(off['state'], 'developerModeOff');
    expect(off['missingReason'], contains('Developer Mode'));
    // The other arrays keep their shapes.
    expect(listing['devices'], isEmpty);
    expect(listing['simulators'], isA<List>());
  });

  test('device tools resolve a phone\'s udid to devicectl', () async {
    final launched = rigOk(
      await rig.call('device_launch_app', {
        'udid': _udid,
        'appId': 'com.example.app',
        'relaunch': true,
      }, 's1'),
    );
    expect(launched['serial'], _udid);
    expect(launched['platform'], 'ios');
    expect(launched['pid'], 4242);
    final launch = devicectlRunner.requests.last.arguments;
    expect(
      launch,
      containsAllInOrder([
        'devicectl',
        'device',
        'process',
        'launch',
        '--device',
        _udid,
        '--terminate-existing',
        'com.example.app',
      ]),
    );
  });

  test(
    'what devicectl cannot do is refused naming what to use instead',
    () async {
      final shot = rigError(
        await rig.call('device_screenshot', {'udid': _udid}, 's1'),
      );
      expect(shot, contains('physical iPhone'));
      expect(shot, contains('flutter_run'));
      final logs = rigError(
        await rig.call('device_logcat', {'udid': _udid}, 's1'),
      );
      expect(logs, contains('flutter_logs'));
      final stop = rigError(
        await rig.call('device_stop_emulator', {'udid': _udid}, 's1'),
      );
      expect(stop, contains('physical device'));
      // Refused before it was claimed: nobody holds the phone now.
      expect(rig.claims.registry.standing(_udid), isNull);
    },
  );

  test('a phone that is not ready is refused with its reason', () async {
    final error = rigError(
      await rig.call('device_launch_app', {
        'udid': 'OFF-UDID',
        'appId': 'com.example.app',
      }, 's1'),
    );
    expect(error, contains('Developer Mode'));
  });
}
