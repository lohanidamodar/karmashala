import 'dart:convert' show base64Encode;

import 'package:agent_cli/process.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/core/media/video_support_provider.dart';
import 'package:karmashala/src/core/process/command_runner_providers.dart';
import 'package:karmashala/src/features/devices/application/device_bindings.dart';
import 'package:karmashala/src/features/devices/application/remote_devices.dart';
import 'package:karmashala/src/features/devices/presentation/remote_device_view.dart';
import 'package:karmashala/src/features/remote/presentation/device_hosts_section.dart';
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_device_pane/pane.dart';
import 'package:karmashala_device_pane/providers.dart';
import 'package:karmashala_media/media.dart';

import '../../support/fake_command_runner.dart';
import '../../support/fake_data_server.dart';

const _mac = DevicePeer(
  id: 'mac',
  name: 'Studio Mac',
  state: DevicePeerState.connected,
  route: 'lan',
  host: HostMachine(
    name: 'studio',
    os: 'macos',
    version: '1.35.0',
    protocol: 3,
    xcode: '26.1',
  ),
);

const _lab = DevicePeer(
  id: 'lab',
  name: 'Lab box',
  state: DevicePeerState.offline,
  detail: 'not reachable at 10.0.0.9:47820',
);

const _old = DevicePeer(
  id: 'old',
  name: 'Old Mac',
  state: DevicePeerState.refused,
);

const Map<String, Object?> _listing = {
  'devices': [
    {
      'serial': 'mac/emulator-5554',
      'name': 'Pixel 8',
      'platform': 'android',
      'state': 'device',
      'ready': true,
      'emulator': true,
      'screenSize': '1080x2400',
      'coordinateSpace': 'device pixels',
      'host': 'mac',
      'hostName': 'Studio Mac',
    },
  ],
  'avds': [
    {'name': 'mac/Pixel_8', 'running': true, 'host': 'mac'},
    {'name': 'mac/Tablet', 'running': false, 'host': 'mac'},
  ],
  'simulators': [
    {
      'udid': 'mac/SIM-1',
      'name': 'iPhone 17',
      'platform': 'ios',
      'runtime': 'iOS 26.1',
      'state': 'Booted',
      'running': true,
      'screenSizePixels': '1206x2622',
      'coordinateSpace': 'points',
      'host': 'mac',
    },
    {
      'udid': 'mac/SIM-2',
      'name': 'iPad Air',
      'platform': 'ios',
      'runtime': 'iOS 26.1',
      'state': 'Shutdown',
      'running': false,
      'host': 'mac',
    },
  ],
  // A physical iPhone on the Mac (P4): a row with its state, no live view.
  'iosDevices': [
    {
      'udid': 'mac/00008130-A',
      'name': 'Desk iPhone',
      'platform': 'ios',
      'model': 'iPhone 15 Pro',
      'osVersion': '18.1',
      'connection': 'usb',
      'state': 'connected',
      'ready': true,
      'missingReason': 'A physical iPhone: no screenshot.',
      'host': 'mac',
    },
  ],
};

const _sizes = [
  ('phone', Size(390, 844)),
  ('narrow phone', Size(360, 740)),
  ('desktop', Size(1440, 900)),
];

void _size(WidgetTester tester, Size size, {double textScale = 1}) {
  tester.view
    ..physicalSize = size
    ..devicePixelRatio = 1;
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
}

Future<FakeDataServer> _server({
  List<DevicePeer> peers = const [_mac],
  Map<String, Object?> listing = _listing,
}) async {
  final server = FakeDataServer();
  server.remoteDevices.peers.addAll(peers);
  server.remoteDevices.listing = listing;
  return server;
}

void main() {
  group('reading the contract', () {
    test('list_devices: remote rows grouped by host, peers in order', () {
      final listing = RemoteDeviceListing.fromToolResult({
        ..._listing,
        'devices': [
          ...(_listing['devices']! as List),
          // A local row: no host, not this listing's.
          {'serial': 'emulator-5556', 'ready': true},
        ],
        'peers': [_mac.toJson(), _lab.toJson()],
      });
      expect([for (final h in listing.hosts) h.peer.id], ['mac', 'lab']);
      final mac = listing.hosts.first;
      expect(
        [for (final d in mac.devices) d.id],
        [
          'mac/emulator-5554',
          'mac/SIM-1',
          'mac/SIM-2',
          'mac/00008130-A',
          'mac/Tablet',
        ],
      );
      expect(listing.device('mac/Tablet')!.kind, RemoteDeviceKind.avd);
      expect(listing.device('mac/Tablet')!.name, 'Tablet');
      expect(listing.device('mac/SIM-2')!.canBoot, isTrue);
      expect(listing.device('mac/emulator-5554')!.tapSize, (
        width: 1080,
        height: 2400,
      ));
      expect(listing.hosts.last.devices, isEmpty);
    });

    test('physical iPhones (iosDevices): udid-keyed, no screen, never '
        'bootable, with the host\'s reason', () {
      final listing = RemoteDeviceListing.fromToolResult({
        'iosDevices': [
          {
            'udid': 'mac/00008130-A',
            'name': 'Test iPhone',
            'model': 'iPhone 15 Pro',
            'osVersion': '18.1',
            'connection': 'usb',
            'state': 'connected',
            'ready': true,
            'missingReason': 'no screenshot',
            'host': 'mac',
            'hostName': 'Studio Mac',
          },
          {
            'udid': 'mac/00008130-B',
            'name': 'Old iPad',
            'state': 'developerModeOff',
            'ready': false,
            'missingReason': 'Developer Mode is off',
            'host': 'mac',
          },
          // The server's own Mac: this machine's, not a host group's.
          {'udid': '00008130-C', 'name': 'Desk iPhone', 'ready': true},
        ],
        'peers': [_mac.toJson()],
      });
      final phone = listing.device('mac/00008130-A')!;
      expect(phone.kind, RemoteDeviceKind.iosDevice);
      expect(phone.idKey, 'udid');
      expect(phone.hasScreen, isFalse);
      expect(phone.canBoot, isFalse);
      expect(phone.detail, 'iOS 18.1');
      expect(phone.about, 'iPhone 15 Pro · USB');
      expect(phone.missingReason, 'no screenshot');
      final ipad = listing.device('mac/00008130-B')!;
      expect(ipad.ready, isFalse);
      expect(ipad.canBoot, isFalse);
      expect(ipad.state, 'developerModeOff');
      expect(listing.thisMachine.single.id, '00008130-C');
      expect(listing.thisMachine.single.kind, RemoteDeviceKind.iosDevice);
    });

    test('a device whose host no peer names still gets a group', () {
      final listing = RemoteDeviceListing.fromToolResult({
        'devices': [
          {'serial': 'x/abc', 'ready': true, 'host': 'x', 'hostName': 'Ex'},
        ],
      });
      expect(listing.hosts.single.peer.name, 'Ex');
    });

    test('a screenshot is the image block, its size from the PNG', () {
      final shot = RemoteScreenshot.fromToolResult({
        '_mcpContent': [
          {'type': 'text', 'text': 'hello'},
          {
            'type': 'image',
            'data': _base64(fakePng(6, 4)),
            'mimeType': 'image/png',
          },
        ],
      }, DateTime(2026));
      expect((shot.width, shot.height), (6, 4));
      expect(
        () => RemoteScreenshot.fromToolResult({'_mcpContent': []}, DateTime(0)),
        throwsFormatException,
      );
    });

    test('a tap maps to device pixels on Android, points on a simulator', () {
      RemoteScreenshot shot(int w, int h) => RemoteScreenshot(
        bytes: fakePng(1, 1),
        width: w,
        height: h,
        at: DateTime(2026),
      );
      final listing = RemoteDeviceListing.fromToolResult({
        ..._listing,
        'peers': [_mac.toJson()],
      });
      // A picture drawn at 216 x 480, of a 1080 x 2400 Android screen.
      expect(
        mapTapToDevice(
          dx: 108,
          dy: 240,
          shownWidth: 216,
          shownHeight: 480,
          shot: shot(540, 1200),
          device: listing.device('mac/emulator-5554'),
        ),
        (x: 540, y: 1200),
      );
      // Turned on its side: the tap space turns with it.
      expect(
        mapTapToDevice(
          dx: 480,
          dy: 0,
          shownWidth: 480,
          shownHeight: 216,
          shot: shot(2400, 1080),
          device: listing.device('mac/emulator-5554'),
        ),
        (x: 2399, y: 0),
      );
      // A 3x simulator 1206 px across is 402 points across.
      expect(
        mapTapToDevice(
          dx: 100,
          dy: 200,
          shownWidth: 201,
          shownHeight: 437,
          shot: shot(1206, 2622),
          device: listing.device('mac/SIM-1'),
        ),
        (x: 200, y: 400),
      );
      expect(simulatorPointScale(750), 2);
      expect(simulatorPointScale(1179), 3);
      expect(simulatorPointScale(2048), 2);
    });

    test('the add form: a code, and host:port when given', () {
      expect(validatePairingCode('  '), isNotNull);
      expect(validatePairingCode('ABCD-1234'), isNull);
      expect(validateHostAddress(''), isNull);
      expect(validateHostAddress('192.168.1.20:47820'), isNull);
      expect(validateHostAddress('[fe80::1]:47820'), isNull);
      expect(validateHostAddress('192.168.1.20'), isNotNull);
      expect(validateHostAddress('host:99999'), isNotNull);
    });

    test('a peer\'s state line', () {
      expect(
        devicePeerStateLine(_mac),
        'connected over the local network · macOS · Karmashala 1.35.0 · '
        'Xcode 26.1',
      );
      expect(
        devicePeerStateLine(_lab),
        'offline · not reachable at 10.0.0.9:47820',
      );
      expect(
        devicePeerStateLine(
          const DevicePeer(
            id: 'n',
            name: 'n',
            state: DevicePeerState.needsUpdate,
          ),
        ),
        'needs an update',
      );
    });
  });

  for (final (name, size) in _sizes) {
    for (final scale in [1.0, 1.6]) {
      group('$name at ${scale}x', () {
        testWidgets('Settings → Device hosts: connected, offline, refused', (
          tester,
        ) async {
          _size(tester, size, textScale: scale);
          final server = await _server(peers: [_mac, _lab, _old]);
          await _pumpSettings(tester, await server.override());
          expect(find.text('DEVICE HOSTS'), findsOneWidget);
          expect(find.text('Studio Mac'), findsOneWidget);
          expect(
            find.textContaining('connected over the local network'),
            findsOneWidget,
          );
          expect(
            find.textContaining('offline · not reachable'),
            findsOneWidget,
          );
          expect(
            find.textContaining('pairing refused — pair it again'),
            findsOneWidget,
          );
          expect(find.byKey(const Key('device-host-add')), findsOneWidget);
          expect(tester.takeException(), isNull);
        });

        testWidgets('Devices: grouped by host, this computer first', (
          tester,
        ) async {
          _size(tester, size, textScale: scale);
          final server = await _server(peers: [_mac, _lab]);
          await _pumpPane(tester, await server.override());
          final here = find.text('This computer');
          final mac = find.text('Studio Mac');
          final lab = find.text('Lab box');
          expect(here, findsOneWidget);
          expect(mac, findsOneWidget);
          expect(lab, findsOneWidget);
          expect(
            tester.getTopLeft(here).dy,
            lessThan(tester.getTopLeft(mac).dy),
          );
          expect(
            tester.getTopLeft(mac).dy,
            lessThan(tester.getTopLeft(lab).dy),
          );
          // The offline host is a line, not an error.
          expect(
            find.textContaining('offline · not reachable'),
            findsOneWidget,
          );
          await tester.scrollUntilVisible(
            find.byKey(const Key('remote-boot-mac/SIM-2')),
            100,
            scrollable: find.byType(Scrollable).last,
          );
          expect(find.text('Pixel 8'), findsOneWidget);
          expect(find.text('iPhone 17'), findsOneWidget);
          expect(find.text('Tablet'), findsOneWidget);
          expect(
            find.byKey(const Key('remote-view-mac/SIM-1')),
            findsOneWidget,
          );
          // The physical iPhone: its state, and no live view to open.
          expect(
            find.byKey(const Key('remote-device-mac/00008130-A')),
            findsOneWidget,
          );
          expect(
            find.textContaining('iPhone 15 Pro · USB · apps and flutter run'),
            findsOneWidget,
          );
          expect(
            find.byKey(const Key('remote-view-mac/00008130-A')),
            findsNothing,
          );
          expect(tester.takeException(), isNull);
        });

        testWidgets('a remote device: slow live, a tap mapped to the device', (
          tester,
        ) async {
          _size(tester, size, textScale: scale);
          final server = await _server();
          server.remoteDevices.screens['mac/emulator-5554'] = fakePng(108, 240);
          await _pumpView(tester, await server.override());
          expect(find.text('Slow live · via Studio Mac'), findsOneWidget);
          final screen = find.byKey(const Key('remote-view-screen'));
          expect(screen, findsOneWidget);

          await tester.tap(screen);
          await tester.pump();
          await tester.pump();
          final tap = server.remoteDevices.calls.lastWhere(
            (call) => call.tool == 'device_tap',
          );
          expect(tap.arguments, {
            'serial': 'mac/emulator-5554',
            'x': 540,
            'y': 1200,
            'verify': false,
          });

          await tester.tap(find.byKey(const Key('remote-view-home')));
          await tester.pump();
          expect(
            server.remoteDevices.calls.last.arguments,
            containsPair('key', 'home'),
          );
          expect(tester.takeException(), isNull);
          await _unmount(tester);
        });
      });
    }
  }

  testWidgets('Device hosts: none yet is the add row alone', (tester) async {
    _size(tester, const Size(1440, 900));
    final server = await _server(peers: const []);
    await _pumpSettings(tester, await server.override());
    expect(find.byKey(const Key('device-host-add')), findsOneWidget);
    expect(find.textContaining('device-host-row'), findsNothing);
    expect(find.text('Remove'), findsNothing);
  });

  testWidgets('Device hosts: a server without them says so', (tester) async {
    _size(tester, const Size(1440, 900));
    final server = await _server()
      ..remoteDevices.available = false;
    await _pumpSettings(tester, await server.override());
    expect(
      find.textContaining('cannot use another machine\'s devices'),
      findsOneWidget,
    );
  });

  testWidgets('Add a device host: checked before it is sent, then added', (
    tester,
  ) async {
    _size(tester, const Size(390, 844));
    final server = await _server(peers: const []);
    await _pumpSettings(tester, await server.override());
    await tester.tap(find.byKey(const Key('device-host-add')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('device-host-pair')));
    await tester.pumpAndSettle();
    expect(
      find.text('Paste the code the other machine printed.'),
      findsOneWidget,
    );
    expect(server.remoteDevices.added, isEmpty);

    await tester.enterText(find.byKey(const Key('device-host-code')), 'AB12');
    await tester.enterText(
      find.byKey(const Key('device-host-address')),
      '192.168.1.20',
    );
    await tester.tap(find.byKey(const Key('device-host-pair')));
    await tester.pumpAndSettle();
    expect(find.textContaining('host:port'), findsWidgets);
    expect(server.remoteDevices.added, isEmpty);

    server.remoteDevices.refuseAdd = const DataRefused.denied(
      'that code has expired',
    );
    await tester.enterText(
      find.byKey(const Key('device-host-address')),
      '192.168.1.20:47820',
    );
    await tester.tap(find.byKey(const Key('device-host-pair')));
    await tester.pumpAndSettle();
    expect(find.text('that code has expired'), findsOneWidget);

    server.remoteDevices.refuseAdd = null;
    await tester.enterText(find.byKey(const Key('device-host-name')), 'Mac');
    await tester.tap(find.byKey(const Key('device-host-pair')));
    await tester.pumpAndSettle();
    final add = server.remoteDevices.added.last;
    expect(
      (add.code, add.address, add.label),
      ('AB12', '192.168.1.20:47820', 'Mac'),
    );
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('Mac'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Remove asks first, then forgets the host', (tester) async {
    _size(tester, const Size(1440, 900));
    final server = await _server();
    await _pumpSettings(tester, await server.override());
    await tester.tap(find.byKey(const Key('device-host-remove-mac')));
    await tester.pumpAndSettle();
    expect(find.text('Remove Studio Mac?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(server.remoteDevices.peers, isNotEmpty);

    await tester.tap(find.byKey(const Key('device-host-remove-mac')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove').last);
    await tester.pumpAndSettle();
    expect(server.remoteDevices.peers, isEmpty);
    expect(find.text('Studio Mac'), findsNothing);
  });

  testWidgets('no other machine: the pane is this machine\'s alone', (
    tester,
  ) async {
    _size(tester, const Size(1440, 900));
    final server = await _server(peers: const [], listing: const {});
    await _pumpPane(tester, await server.override());
    expect(find.text('This computer'), findsNothing);
    await _unmount(tester);
  });
}

String _base64(List<int> bytes) => base64Encode(bytes);

Future<void> _pumpSettings(WidgetTester tester, Override data) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [data],
      child: const MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: DeviceHostsSection()),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _pumpView(WidgetTester tester, Override data) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [data],
      child: const MaterialApp(
        home: Scaffold(body: RemoteDeviceView(deviceId: 'mac/emulator-5554')),
      ),
    ),
  );
  // The listing and the first picture, each a round trip to the fake.
  for (var i = 0; i < 5; i++) {
    await tester.pump(const Duration(milliseconds: 10));
  }
}

/// Takes the tree down, so the poll's timers go with it.
Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}

Future<void> _pumpPane(WidgetTester tester, Override data) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        ...deviceBindings,
        data,
        commandRunnerFactoryProvider.overrideWithValue(
          FakeCommandRunnerFactory(fallback: FakeCommandRunner()),
        ),
        androidSdkProvider.overrideWith((ref) => Future.value(null)),
        devicesProvider.overrideWith((ref) async => const []),
        avdsProvider.overrideWith((ref) async => const []),
        hostCanRunSimulatorsProvider.overrideWithValue(false),
        iosSimulatorsProvider.overrideWith((ref) async => const []),
        simulatorBackendProvider.overrideWithValue(null),
        videoSupportProvider.overrideWithValue(
          const VideoSupport.available('pinned'),
        ),
        deviceEnvironmentProvider.overrideWithValue(
          windowsHostEnvironment(DateTime.utc(2026)),
        ),
      ],
      child: const MaterialApp(home: Scaffold(body: DevicePane())),
    ),
  );
  for (var i = 0; i < 5; i++) {
    await tester.pump(const Duration(milliseconds: 10));
  }
  await _settleWithoutPolls(tester);
}

/// Lets the pane's own work settle without running the remote poll's
/// [kRemoteListPoll] wait.
Future<void> _settleWithoutPolls(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 100));
  await tester.pump(const Duration(milliseconds: 100));
}
