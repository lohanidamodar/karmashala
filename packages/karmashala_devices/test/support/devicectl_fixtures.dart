// devicectl JSON for tests. **Constructed, not captured**: built from the
// shape Apple's `xcrun devicectl … --json-output` documents and prints
// (info / result / error), with made-up ids. No real device was asked.

import 'dart:convert';

import 'package:agent_cli/process.dart';
import 'package:karmashala_devices/src/data/devicectl_service.dart';

import 'fake_command_runner.dart';

const kPhoneUdid = '00008130-001A2B3C4D5E6F70';
const kPhoneIdentifier = '5B2F6A1E-0C3D-4E5F-8A9B-0C1D2E3F4A5B';

Map<String, Object?> devicectlDevice({
  String udid = kPhoneUdid,
  String identifier = kPhoneIdentifier,
  String name = 'Test iPhone',
  String marketingName = 'iPhone 15 Pro',
  String platform = 'iOS',
  String reality = 'physical',
  String osVersion = '18.1',
  String? transport = 'wired',
  String pairing = 'paired',
  String tunnel = 'connected',
  String developerMode = 'enabled',
}) => {
  'capabilities': <Object?>[],
  'connectionProperties': {
    'authenticationType': 'manualPairing',
    'isMobileDeviceOnly': false,
    'pairingState': pairing,
    'potentialHostnames': ['$udid.coredevice.local'],
    'transportType': ?transport,
    'tunnelState': tunnel,
  },
  'deviceProperties': {
    'bootedFromSnapshot': true,
    'ddiServicesAvailable': true,
    'developerModeStatus': developerMode,
    'name': name,
    'osBuildUpdate': '22B83',
    'osVersionNumber': osVersion,
  },
  'hardwareProperties': {
    'deviceType': 'iPhone',
    'hardwareModel': 'D83AP',
    'marketingName': marketingName,
    'platform': platform,
    'productType': 'iPhone16,1',
    'reality': reality,
    'udid': udid,
  },
  'identifier': identifier,
  'tags': <Object?>[],
  'visibilityClass': 'default',
};

String devicectlOk(Map<String, Object?> result) => jsonEncode({
  'info': {
    'arguments': <Object?>[],
    'commandType': 'devicectl',
    'jsonVersion': 2,
    'outcome': 'success',
    'version': '397.21',
  },
  'result': result,
});

String devicectlFailed(String description, {String? underlying}) => jsonEncode({
  'error': {
    'code': 1,
    'domain': 'com.apple.dt.CoreDeviceError',
    'userInfo': {
      'NSLocalizedDescription': {'string': description},
      if (underlying != null)
        'NSUnderlyingError': {
          'error': {
            'code': 2,
            'domain': 'com.apple.dt.CoreDeviceError',
            'userInfo': {
              'NSLocalizedDescription': {'string': underlying},
            },
          },
        },
    },
  },
  'info': {'jsonVersion': 2, 'outcome': 'failed'},
});

const kAppUrl =
    'file:///private/var/containers/Bundle/Application/AAAA-BBBB/Runner.app/';

String devicectlApps() => devicectlOk({
  'apps': [
    {
      'appClip': false,
      'builtByDeveloper': true,
      'bundleIdentifier': 'com.example.app',
      'bundleVersion': '7',
      'defaultApp': false,
      'hidden': false,
      'internalApp': false,
      'name': 'Example',
      'removable': true,
      'url': kAppUrl,
      'version': '1.2.0',
    },
    {'name': 'no bundle id'},
  ],
});

String devicectlProcesses({bool running = true}) => devicectlOk({
  'runningProcesses': [
    {'executable': 'file:///usr/libexec/backboardd', 'processIdentifier': 40},
    if (running)
      {
        'executable':
            'file:///var/containers/Bundle/Application/AAAA-BBBB/Runner.app/Runner',
        'processIdentifier': 812,
      },
  ],
});

/// A [DevicectlService] over [runner], whose `--json-output` files are
/// whatever [answer] gives for the command's argv (without the output flag);
/// null writes no file.
({DevicectlService service, FakeCommandRunner runner}) devicectlRig(
  String? Function(List<String> argv) answer, {
  int exitCode = 0,
  String stderr = '',
}) {
  final files = <String, String>{};
  var next = 0;
  final runner = FakeCommandRunner(
    responder: (request) {
      final args = request.arguments;
      final at = args.indexOf('--json-output');
      final argv = args.sublist(0, at);
      final written = answer(argv);
      if (written != null) files[args[at + 1]] = written;
      return CommandResult(exitCode: exitCode, stdout: '', stderr: stderr);
    },
  );
  final service = DevicectlService(
    runner: runner,
    outputPath: () => '/tmp/out-${next++}.json',
    readOutput: (path) async => files.remove(path),
  );
  return (service: service, runner: runner);
}
