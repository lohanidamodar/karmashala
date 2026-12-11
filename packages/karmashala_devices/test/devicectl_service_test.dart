import 'package:agent_cli/process.dart' show CommandException;
import 'package:karmashala_devices/devices.dart';
import 'package:test/test.dart';

import 'support/devicectl_fixtures.dart';

void main() {
  group('parseDevicectlDevices', () {
    test('reads a connected iPhone: udid, name, model, os, usb', () {
      final devices = parseDevicectlDevices(
        devicectlOk({
          'devices': [devicectlDevice()],
        }),
      );
      final phone = devices.single;
      expect(phone.udid, kPhoneUdid);
      expect(phone.identifier, kPhoneIdentifier);
      expect(phone.name, 'Test iPhone');
      expect(phone.model, 'iPhone 15 Pro');
      expect(phone.osVersion, '18.1');
      expect(phone.connection, IosDeviceConnection.usb);
      expect(phone.state, IosDeviceState.connected);
      expect(phone.isReady, isTrue);
      expect(phone.notReadyReason, isNull);
    });

    test('each state a person must fix becomes words, not a dead row', () {
      IosPhysicalDevice one(Map<String, Object?> row) => parseDevicectlDevices(
        devicectlOk({
          'devices': [row],
        }),
      ).single;

      final unpaired = one(devicectlDevice(pairing: 'unpaired'));
      expect(unpaired.state, IosDeviceState.unpaired);
      expect(unpaired.notReadyReason, contains('Trust This Computer'));

      final devMode = one(devicectlDevice(developerMode: 'disabled'));
      expect(devMode.state, IosDeviceState.developerModeOff);
      expect(devMode.notReadyReason, contains('Developer Mode'));

      final away = one(devicectlDevice(tunnel: 'unavailable', transport: null));
      expect(away.state, IosDeviceState.unavailable);
      expect(away.connection, isNull);
      expect(away.notReadyReason, contains('not reachable'));

      final network = one(
        devicectlDevice(tunnel: 'disconnected', transport: 'localNetwork'),
      );
      expect(network.state, IosDeviceState.available);
      expect(network.connection, IosDeviceConnection.network);
      expect(network.isReady, isTrue);
    });

    test('leaves out watches, virtual devices and rows with no id', () {
      final devices = parseDevicectlDevices(
        devicectlOk({
          'devices': [
            devicectlDevice(platform: 'watchOS', udid: 'watch'),
            devicectlDevice(reality: 'virtual', udid: 'virtual'),
            {'hardwareProperties': <String, Object?>{}},
            'not a map',
            devicectlDevice(platform: 'iPadOS', udid: 'ipad'),
          ],
        }),
      );
      expect([for (final d in devices) d.udid], ['ipad']);
    });

    test('malformed or empty JSON is no devices, not a throw', () {
      expect(parseDevicectlDevices('not json'), isEmpty);
      expect(parseDevicectlDevices('{}'), isEmpty);
      expect(parseDevicectlDevices('{"result": {"devices": 3}}'), isEmpty);
    });
  });

  group('the other readers', () {
    test('apps, processes, launch pid and installed bundle id', () {
      final apps = parseDevicectlApps(devicectlApps());
      expect(apps.single.bundleId, 'com.example.app');
      expect(apps.single.builtByDeveloper, isTrue);
      expect(parseDevicectlProcesses(devicectlProcesses()), hasLength(2));
      expect(
        parseDevicectlLaunchPid(
          devicectlOk({
            'process': {'processIdentifier': 812},
          }),
        ),
        812,
      );
      expect(parseDevicectlLaunchPid(devicectlOk({})), isNull);
      expect(
        parseDevicectlInstalledBundleId(
          devicectlOk({
            'installedApplications': [
              {'bundleID': 'com.example.app', 'installationURL': kAppUrl},
            ],
          }),
        ),
        'com.example.app',
      );
    });

    test('an error carries its description and the one under it', () {
      final words = parseDevicectlError(
        devicectlFailed(
          'The operation couldn’t be completed.',
          underlying: 'The device is locked.',
        ),
      );
      expect(words, contains('couldn’t be completed'));
      expect(words, contains('The device is locked.'));
      expect(parseDevicectlError(devicectlOk({})), isNull);
    });

    test('a locked phone, Developer Mode and signing get advice first', () {
      expect(
        describeDevicectlFailure('The device is locked.'),
        startsWith('The device is locked: unlock it'),
      );
      expect(
        describeDevicectlFailure('Developer Mode is disabled'),
        contains('Settings → Privacy & Security'),
      );
      expect(
        describeDevicectlFailure('No provisioning profile matched'),
        contains('not signed for this device'),
      );
      expect(describeDevicectlFailure('something else'), 'something else');
    });

    test('a running app is matched to its bundle across /private', () {
      final app = parseDevicectlApps(devicectlApps()).single;
      expect(
        runningPidsOf(app, parseDevicectlProcesses(devicectlProcesses())),
        [812],
      );
      expect(
        runningPidsOf(
          app,
          parseDevicectlProcesses(devicectlProcesses(running: false)),
        ),
        isEmpty,
      );
    });
  });

  group('DevicectlService', () {
    test('lists through xcrun devicectl with --json-output', () async {
      final rig = devicectlRig(
        (_) => devicectlOk({
          'devices': [devicectlDevice()],
        }),
      );
      final devices = await rig.service.listDevices();
      expect(devices.single.udid, kPhoneUdid);
      final request = rig.runner.requests.single;
      expect(request.executable, 'xcrun');
      expect(request.arguments, [
        'devicectl',
        'list',
        'devices',
        '--json-output',
        '/tmp/out-0.json',
      ]);
    });

    test('a failed listing is an empty one', () async {
      final rig = devicectlRig((_) => null, exitCode: 1, stderr: 'no Xcode');
      expect(await rig.service.listDevices(), isEmpty);
      final missing = devicectlRig((_) => null)
        ..runner.throwError = CommandException('xcrun not found');
      expect(await missing.service.listDevices(), isEmpty);
    });

    test('install, launch and open-url command lines', () async {
      final rig = devicectlRig(
        (argv) => switch (argv[2]) {
          'install' => devicectlOk({
            'installedApplications': [
              {'bundleID': 'com.example.app'},
            ],
          }),
          _ => devicectlOk({
            'process': {'processIdentifier': 99},
          }),
        },
      );
      expect(
        await rig.service.installApp(kPhoneUdid, '/b/Runner.app'),
        'com.example.app',
      );
      expect(
        await rig.service.launchApp(
          kPhoneUdid,
          'com.example.app',
          terminateExisting: true,
        ),
        99,
      );
      await rig.service.launchApp(
        kPhoneUdid,
        'com.apple.mobilesafari',
        payloadUrl: 'https://example.com',
      );
      List<String> argv(int i) {
        final args = rig.runner.requests[i].arguments;
        return args.sublist(0, args.indexOf('--json-output'));
      }

      expect(argv(0), [
        'devicectl',
        'device',
        'install',
        'app',
        '--device',
        kPhoneUdid,
        '/b/Runner.app',
      ]);
      expect(rig.runner.requests[0].timeout, DevicectlService.installTimeout);
      expect(argv(1), [
        'devicectl',
        'device',
        'process',
        'launch',
        '--device',
        kPhoneUdid,
        '--terminate-existing',
        'com.example.app',
      ]);
      expect(argv(2), [
        'devicectl',
        'device',
        'process',
        'launch',
        '--device',
        kPhoneUdid,
        '--payload-url',
        'https://example.com',
        'com.apple.mobilesafari',
      ]);
    });

    test('a failure is refused in devicectl\'s words, with advice', () async {
      final rig = devicectlRig(
        (_) => devicectlFailed(
          'Failed to launch.',
          underlying: 'The device is locked.',
        ),
        exitCode: 1,
      );
      await expectLater(
        rig.service.launchApp(kPhoneUdid, 'com.example.app'),
        throwsA(
          isA<DeviceRefusal>().having(
            (e) => e.message,
            'message',
            allOf(contains('unlock it'), contains('Failed to launch.')),
          ),
        ),
      );
    });

    test('terminate finds the pid from the app list and the processes, then '
        'terminates it', () async {
      final rig = devicectlRig(
        (argv) => switch (argv) {
          [_, 'device', 'info', 'apps', ...] => devicectlApps(),
          [_, 'device', 'info', 'processes', ...] => devicectlProcesses(),
          _ => devicectlOk({}),
        },
      );
      expect(
        await rig.service.terminateApp(kPhoneUdid, 'com.example.app'),
        isTrue,
      );
      final last = rig.runner.requests.last.arguments;
      expect(last.sublist(0, last.indexOf('--json-output')), [
        'devicectl',
        'device',
        'process',
        'terminate',
        '--device',
        kPhoneUdid,
        '--pid',
        '812',
      ]);
    });

    test('terminating an app that is not running sends no terminate', () async {
      final rig = devicectlRig(
        (argv) => switch (argv) {
          [_, 'device', 'info', 'apps', ...] => devicectlApps(),
          [_, 'device', 'info', 'processes', ...] => devicectlProcesses(
            running: false,
          ),
          _ => devicectlOk({}),
        },
      );
      expect(
        await rig.service.terminateApp(kPhoneUdid, 'com.example.app'),
        isFalse,
      );
      expect(rig.runner.requests, hasLength(2));
      await expectLater(
        rig.service.terminateApp(kPhoneUdid, 'com.nowhere'),
        throwsA(isA<DeviceRefusal>()),
      );
    });
  });
}
