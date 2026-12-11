import 'package:karmashala_devices/karmashala_devices.dart';
import 'package:test/test.dart';

import 'support/devicectl_fixtures.dart';
import 'support/fake_command_runner.dart';

DeviceFleet _fleet(DevicectlService? devicectl) => DeviceFleet(
  adb: null,
  simctl: null,
  backend: null,
  devicectl: devicectl,
  bootSimulator: (_) async {},
  simulatorIsBusy: (_) => false,
  refreshAndroid: () {},
  refreshSimulators: () {},
);

void main() {
  late ({DevicectlService service, FakeCommandRunner runner}) rig;

  setUp(() {
    rig = devicectlRig(
      (argv) => switch (argv) {
        [_, 'list', 'devices'] => devicectlOk({
          'devices': [
            devicectlDevice(),
            devicectlDevice(
              udid: 'LOCKED-OUT',
              identifier: 'X',
              name: 'Old iPad',
              marketingName: 'iPad Air',
              developerMode: 'disabled',
            ),
          ],
        }),
        [_, 'device', 'process', 'launch', ...] => devicectlOk({
          'process': {'processIdentifier': 7},
        }),
        _ => devicectlOk({}),
      },
    );
  });

  group('DeviceFleet with devicectl', () {
    test('lists physical devices beside the rest and resolves their ids, '
        'CoreDevice identifiers and names to the devicectl driver', () async {
      final fleet = _fleet(rig.service);
      final all = await fleet.all();
      expect(all.whereType<IosDeviceTarget>(), hasLength(2));
      expect((await fleet.ready()).single.id, kPhoneUdid);

      for (final id in [
        kPhoneUdid,
        kPhoneIdentifier.toLowerCase(),
        'Test iPhone',
      ]) {
        final found = await fleet.find(id);
        expect(found, isA<IosDeviceTarget>(), reason: id);
        expect(found!.id, kPhoneUdid);
      }
      final driver = await fleet.driverFor(
        kPhoneUdid,
        verb: 'device_launch_app',
      );
      expect(driver, isA<PhysicalIosDeviceDriver>());
      expect(driver.target.platform, DevicePlatform.ios);
    });

    test('a device that is not ready is refused with its reason', () async {
      final fleet = _fleet(rig.service);
      await expectLater(
        fleet.driverFor('LOCKED-OUT', verb: 'device_launch_app'),
        throwsA(
          isA<DeviceRefusal>().having(
            (e) => e.message,
            'message',
            contains('Developer Mode'),
          ),
        ),
      );
    });

    test('booting a phone says what it is rather than pretending', () async {
      final booted = await _fleet(rig.service).boot(kPhoneUdid);
      expect(booted.booted, isTrue);
      expect(booted.note, contains('physical device'));
    });

    test('without devicectl there are none, and nothing is asked', () async {
      final fleet = _fleet(null);
      expect(await fleet.iosDeviceTargets(), isEmpty);
      expect(await fleet.find(kPhoneUdid), isNull);
    });
  });

  group('PhysicalIosDeviceDriver', () {
    Future<PhysicalIosDeviceDriver> driver() async =>
        await _fleet(rig.service).driverFor(kPhoneUdid, verb: 'test')
            as PhysicalIosDeviceDriver;

    test('can install, launch, stop and open links — nothing else', () async {
      final d = await driver();
      expect(d.capabilities, {
        DeviceCapability.installApp,
        DeviceCapability.appLifecycle,
        DeviceCapability.deviceState,
      });
      for (final missing in [
        DeviceCapability.screenshot,
        DeviceCapability.input,
        DeviceCapability.keys,
        DeviceCapability.uiTree,
      ]) {
        final reason = d.missingReason(missing)!;
        expect(reason, contains('physical iPhone'));
        expect(reason, contains('use an iOS Simulator'));
        expect(reason, contains('flutter_run'));
        expect(reason, contains('device_install_app'));
      }
      expect(d.missingReason(DeviceCapability.logs), contains('flutter_logs'));
      expect(
        d.missingReason(DeviceCapability.powerOff),
        contains('physical device'),
      );
      expect(
        d.missingReason(DeviceCapability.files),
        kIosFileAccessUnsupported,
      );
      expect(d.missingReason(DeviceCapability.installApp), isNull);
    });

    test('the screen verbs refuse in words', () async {
      final d = await driver();
      await expectLater(d.screenshot(), throwsA(isA<DeviceRefusal>()));
      await expectLater(d.tap(1, 1), throwsA(isA<DeviceRefusal>()));
      await expectLater(d.readLog(), throwsA(isA<DeviceRefusal>()));
      await expectLater(d.powerOff(), throwsA(isA<DeviceRefusal>()));
      await expectLater(d.fileRoots(), throwsA(isA<DeviceRefusal>()));
    });

    test('install refuses the wrong builds before asking devicectl', () async {
      final d = await driver();
      final before = rig.runner.requests.length;
      for (final path in [
        '/b/app-release.apk',
        '/b/build/ios/iphonesimulator/Runner.app',
        '/b/notes.txt',
        '/nowhere/build/ios/iphoneos/Runner.app',
      ]) {
        await expectLater(
          d.installApp(path),
          throwsA(isA<DeviceRefusal>()),
          reason: path,
        );
      }
      expect(rig.runner.requests.length, before);
    });

    test(
      'launch: relaunch is --terminate-existing; activity is refused',
      () async {
        final d = await driver();
        final launched = await d.launchApp('com.example.app', relaunch: true);
        expect(launched.pid, 7);
        expect(launched.note, contains('cold start'));
        final args = rig.runner.requests.last.arguments;
        expect(args, contains('--terminate-existing'));
        await expectLater(
          d.launchApp('com.example.app', activity: '.Main'),
          throwsA(isA<DeviceRefusal>()),
        );
      },
    );

    test('a link opens through an app; other state changes refuse', () async {
      final d = await driver();
      await expectLater(
        d.changeState(OpenUrlChange('https://example.com')),
        throwsA(
          isA<DeviceRefusal>().having((e) => e.message, 'm', contains('appId')),
        ),
      );
      final done = await d.changeState(
        OpenUrlChange('https://example.com', appId: 'com.apple.mobilesafari'),
      );
      expect(done, contains('com.apple.mobilesafari'));
      final args = rig.runner.requests.last.arguments;
      expect(
        args,
        containsAllInOrder(['--payload-url', 'https://example.com']),
      );
      await expectLater(
        d.changeState(const AppearanceChange(dark: true)),
        throwsA(isA<DeviceRefusal>()),
      );
    });
  });
}
