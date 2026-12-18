import 'package:agent_cli/process.dart' show EnvironmentPath;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/app/shell/workbench_tabs.dart'
    show remoteRunOpenerProvider;
import 'package:karmashala/src/core/util/clock_provider.dart';
import 'package:karmashala/src/features/devices/application/remote_devices.dart';
import 'package:karmashala/src/features/explorer/application/checkout_picker.dart';
import 'package:karmashala/src/features/flutter_apps/application/attached_apps.dart';
import 'package:karmashala/src/features/flutter_apps/application/remote_runs.dart';
import 'package:karmashala/src/features/flutter_apps/presentation/flutter_app_pane.dart';
import 'package:karmashala/src/features/flutter_apps/presentation/flutter_run_bar.dart';
import 'package:karmashala/src/features/flutter_apps/presentation/remote_run_output_view.dart';
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_flutter_apps/flutter_apps.dart';
import 'package:karmashala_git/repositories.dart';
import 'package:xterm2/xterm.dart' show TerminalView;

import '../../support/fake_data_server.dart';
import '../../support/fakes.dart';
import 'flutter_apps_harness.dart';

/// Running on another machine's device from the app (remote devices P3):
/// the run bar's device picker, the remote run's output tab, and remote
/// apps in the Flutter pane.

const _mac = DevicePeer(
  id: 'mac',
  name: 'Studio Mac',
  state: DevicePeerState.connected,
  route: 'lan',
);

const _lab = DevicePeer(
  id: 'lab',
  name: 'Lab box',
  state: DevicePeerState.offline,
  detail: 'not reachable',
);

/// The server's merged `list_devices`: one device of its own, the Mac's
/// simulator and emulator.
const Map<String, Object?> _listing = {
  'devices': [
    {
      'serial': 'emulator-5554',
      'name': 'Pixel 7',
      'state': 'device',
      'ready': true,
      'emulator': true,
    },
    {
      'serial': 'mac/emulator-5556',
      'name': 'Pixel 8',
      'state': 'device',
      'ready': true,
      'emulator': true,
      'host': 'mac',
      'hostName': 'Studio Mac',
    },
  ],
  'avds': <Object?>[],
  'simulators': [
    {
      'udid': 'mac/SIM-1',
      'name': 'iPhone 17',
      'runtime': 'iOS 26.1',
      'state': 'Booted',
      'running': true,
      'host': 'mac',
    },
  ],
};

final _checkout = Repository(
  id: 'checkout-1',
  projectId: 'project-1',
  name: 'shop',
  path: const EnvironmentPath(environmentId: 'local', path: r'C:\src\shop'),
  createdAt: DateTime.utc(2026, 12),
);

const _onMac = FlutterRunConfiguration(
  id: 'config-mac',
  projectId: 'project-1',
  name: 'iOS dev',
  deviceId: 'mac/SIM-1',
);

const _typed = FlutterRunConfiguration(
  id: 'config-web',
  projectId: 'project-1',
  name: 'web',
  deviceId: 'chrome',
);

/// Takes the tree and its providers down inside the test: the device list
/// polls while it is shown, and a timer left at the end fails the test.
Future<void> _unmount(WidgetTester tester, ProviderContainer container) async {
  await tester.pumpWidget(const SizedBox.shrink());
  container.dispose();
}

void main() {
  group('ids and answers', () {
    test('an app id is remote only behind a peer id, never a port', () {
      expect(remoteAppPeerId('127.0.0.1:53119/AbCd=/'), isNull);
      expect(remoteAppPeerId('[::1]:53119/AbCd='), isNull);
      expect(remoteAppPeerId('mac/127.0.0.1:53119/AbCd='), 'mac');
      expect(remoteAppPeerId('plain'), isNull);
    });

    test('a run answer names a remote pane in words or in JSON', () {
      expect(
        remoteRunPaneIdIn(
          'flutter run (iOS dev) is starting on mac/SIM-1 in session '
          'mac/hosted-3.',
        ),
        'mac/hosted-3',
      );
      expect(remoteRunPaneIdIn('{"paneId":"mac/hosted-4"}'), 'mac/hosted-4');
      // A pane on the server's own machine is a local run.
      expect(remoteRunPaneIdIn('… in session hosted-1.'), isNull);
      expect(remoteRunPaneIdIn('Nothing ran.'), isNull);
    });

    test('the run devices are this computer first, then each machine', () {
      final listing = RemoteDeviceListing.fromToolResult({
        ..._listing,
        'peers': [_mac.toJson(), _lab.toJson()],
      });
      final groups = runDeviceGroups(listing);
      expect(
        [for (final g in groups) g.title],
        ['This computer', 'Studio Mac', 'Lab box'],
      );
      expect([for (final d in groups[0].devices) d.id], ['emulator-5554']);
      expect(
        [for (final d in groups[1].devices) d.id],
        ['mac/emulator-5556', 'mac/SIM-1'],
      );
      expect(
        groups[1].devices.last.detail,
        'iOS Simulator · iOS 26.1 · running',
      );
      expect(groups[2].devices, isEmpty);
      expect(groups[2].note, contains('offline'));
      // The host groups are as before: the server's own rows are not one.
      expect([for (final h in listing.hosts) h.peer.id], ['mac', 'lab']);
    });

    test('a physical iPhone on a machine is a run choice by its udid', () {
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
            'host': 'mac',
          },
        ],
        'peers': [_mac.toJson()],
      });
      final choice = runDeviceGroups(listing)[1].devices.single;
      expect(choice.id, 'mac/00008130-A');
      expect(choice.ready, isTrue);
      expect(
        choice.detail,
        'iOS device · iPhone 15 Pro · USB · iOS 18.1 · connected',
      );
    });
  });

  group('the run bar', () {
    late FakeDataServer server;
    late ProviderContainer container;
    late List<String> opened;

    Future<void> pump(
      WidgetTester tester, {
      Size size = const Size(1440, 900),
      double textScale = 1.0,
      List<FlutterRunConfiguration> configs = const [_onMac, _typed],
    }) async {
      tester.view
        ..physicalSize = size
        ..devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      server = FakeDataServer();
      server.remoteDevices.peers
        ..add(_mac)
        ..add(_lab);
      server.remoteDevices.listing = _listing;
      server.runs.runConfigs = [...configs];
      opened = [];
      container = ProviderContainer(
        overrides: [
          clockProvider.overrideWithValue(FixedClock(kAttachedAt)),
          await server.override(),
          selectedCheckoutProvider.overrideWithValue(_checkout),
          remoteRunOpenerProvider.overrideWithValue(
            (_, paneId) => opened.add(paneId),
          ),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            // Over the whole app, so the menu and the sheet scale too.
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: TextScaler.linear(textScale)),
              child: child!,
            ),
            home: const Scaffold(body: FlutterRunBar()),
          ),
        ),
      );
      await tester.runAsync(pumpEventQueue);
      await tester.pumpAndSettle();
    }

    Future<void> chooseConfig(
      WidgetTester tester,
      String name, {
      String from = 'No configuration',
    }) async {
      await tester.tap(find.text(from));
      await tester.pumpAndSettle();
      await tester.tap(find.text(name).last);
      await tester.pumpAndSettle();
    }

    Future<void> openPicker(WidgetTester tester) async {
      await tester.tap(find.byKey(const ValueKey('run-device-picker')));
      await tester.pumpAndSettle();
    }

    testWidgets('lists this computer and every machine, grouped', (
      tester,
    ) async {
      await pump(tester);
      expect(find.text('Choose a device'), findsOneWidget);
      await openPicker(tester);
      expect(find.text('THIS COMPUTER'), findsOneWidget);
      expect(find.text('STUDIO MAC'), findsOneWidget);
      expect(find.text('LAB BOX'), findsOneWidget);
      expect(find.text('Pixel 7'), findsOneWidget);
      expect(find.text('Pixel 8'), findsOneWidget);
      expect(find.text('iPhone 17'), findsOneWidget);
      expect(find.text('Other device id…'), findsOneWidget);
      await tester.tap(find.text('Pixel 8'));
      await tester.pumpAndSettle();
      expect(find.text('Pixel 8 · Studio Mac'), findsOneWidget);
      await _unmount(tester, container);
    });

    testWidgets('a configuration\'s device is preselected', (tester) async {
      await pump(tester);
      await chooseConfig(tester, 'iOS dev');
      expect(find.text('iPhone 17 · Studio Mac'), findsOneWidget);
      // One the lists do not show is named by its id, and offered first.
      await chooseConfig(tester, 'web', from: 'iOS dev');
      expect(find.text('chrome'), findsOneWidget);
      await openPicker(tester);
      expect(find.text('CHOSEN'), findsOneWidget);
      expect(find.text('Not listed now'), findsOneWidget);
      await _unmount(tester, container);
    });

    testWidgets('"Other…" takes a typed id', (tester) async {
      await pump(tester);
      await openPicker(tester);
      await tester.tap(find.text('Other device id…'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('run-device-other-id')),
        'windows',
      );
      await tester.tap(find.text('Use'));
      await tester.pumpAndSettle();
      expect(find.text('windows'), findsOneWidget);
      await tester.tap(find.text('Run'));
      await tester.runAsync(pumpEventQueue);
      await tester.pumpAndSettle();
      final start = server.runs.asked.whereType<FlutterRunStart>().single;
      expect(start.deviceId, 'windows');
      // A run here opens no remote output.
      expect(opened, isEmpty);
      await _unmount(tester, container);
    });

    testWidgets('a run on a remote device opens its output', (tester) async {
      await pump(tester);
      await chooseConfig(tester, 'iOS dev');
      await tester.tap(find.text('Run'));
      await tester.runAsync(pumpEventQueue);
      await tester.pumpAndSettle();
      final start = server.runs.asked.whereType<FlutterRunStart>().single;
      expect(start.checkoutId, 'checkout-1');
      expect(start.configurationId, 'config-mac');
      expect(start.deviceId, 'mac/SIM-1');
      expect(opened, ['mac/hosted-1']);
      await _unmount(tester, container);
    });

    for (final (name, size, scale) in [
      ('phone', const Size(390, 844), 1.0),
      ('small phone', const Size(360, 740), 1.0),
      ('phone at 1.6x', const Size(390, 844), 1.6),
      ('small phone at 1.6x', const Size(360, 740), 1.6),
      ('desktop at 1.6x', const Size(1440, 900), 1.6),
    ]) {
      testWidgets('fits a $name, closed and open', (tester) async {
        await pump(tester, size: size, textScale: scale);
        await chooseConfig(tester, 'iOS dev');
        expect(tester.takeException(), isNull);
        await openPicker(tester);
        expect(tester.takeException(), isNull);
        expect(find.text('iPhone 17'), findsWidgets);
        if (size.width < 600) {
          // Under a thumb the menu is a sheet of 48dp rows.
          expect(find.byType(BottomSheet), findsOneWidget);
        }
        await _unmount(tester, container);
      });
    }
  });

  group('the remote run output', () {
    late FakeDataServer server;
    late ProviderContainer container;

    Future<void> pump(
      WidgetTester tester, {
      Size size = const Size(1440, 900),
    }) async {
      tester.view
        ..physicalSize = size
        ..devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      server = FakeDataServer();
      server.remoteDevices.peers.add(_mac);
      container = ProviderContainer(overrides: [await server.override()]);
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: Scaffold(body: RemoteRunOutputView(paneId: 'mac/hosted-1')),
          ),
        ),
      );
      await tester.runAsync(pumpEventQueue);
      await tester.pumpAndSettle();
    }

    String shown(WidgetTester tester) => tester
        .widget<TerminalView>(find.byType(TerminalView))
        .terminal
        .buffer
        .getText();

    testWidgets('renders the output, then the words it ended with', (
      tester,
    ) async {
      await pump(tester);
      final early = server;
      expect(find.text('Run output · via Studio Mac'), findsOneWidget);
      expect(early.runs.followingRun('mac/hosted-1'), isTrue);
      early.runs.runOutput(
        'mac/hosted-1',
        text: 'Launching lib/main.dart on iPhone 17\r\n',
      );
      // A character split across two pieces joins up.
      early.runs.runOutput(
        'mac/hosted-1',
        chunks: const [
          [0x1b, 0x5b, 0x33, 0x32, 0x6d, 0xE2, 0x9C],
          [0x93, 0x1b, 0x5b, 0x30, 0x6d, 0x20, 0x42, 0x75, 0x69, 0x6c, 0x74],
        ],
      );
      await tester.pumpAndSettle();
      expect(shown(tester), contains('Launching lib/main.dart on iPhone 17'));
      expect(shown(tester), contains('✓ Built'));
      expect(find.byKey(const Key('remote-run-ended')), findsNothing);

      early.runs.runOutput('mac/hosted-1', ended: 'the run stopped');
      await tester.runAsync(pumpEventQueue);
      await tester.pumpAndSettle();
      expect(find.text('Stopped: the run stopped'), findsOneWidget);
      expect(shown(tester), contains('✓ Built'));
      await _unmount(tester, container);
    });

    testWidgets('fits a phone', (tester) async {
      await pump(tester, size: const Size(360, 740));
      server.runs.runOutput('mac/hosted-1', ended: 'Studio Mac went away');
      await tester.runAsync(pumpEventQueue);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('Stopped: Studio Mac went away'), findsOneWidget);
      await _unmount(tester, container);
    });
  });

  group('remote apps', () {
    testWidgets('say where they run, and reload with the prefixed id', (
      tester,
    ) async {
      tester.view
        ..physicalSize = const Size(900, 1100)
        ..devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      const id = 'mac/127.0.0.1:53119/AbCd=';
      final (container, server) = await flutterPaneContainer(
        apps: [
          attachedApp(id: id, label: 'shop', reloadMethod: 's0.reloadSources'),
          attachedApp(reachability: AppReachability.unchecked),
        ],
      );
      server.remoteDevices.peers.add(_mac);
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: Scaffold(body: FlutterAppPane())),
        ),
      );
      await tester.runAsync(pumpEventQueue);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('flutter-app-via')), findsOneWidget);
      expect(find.text('via Studio Mac'), findsOneWidget);
      // The picker's line says it too.
      expect(find.textContaining('via Studio Mac · '), findsOneWidget);

      await tester.tap(find.text('Hot reload'));
      await tester.runAsync(pumpEventQueue);
      await tester.pumpAndSettle();
      final reload = server.runs.asked.whereType<FlutterReload>().single;
      expect(reload.appId, id);
      expect(reload.full, isFalse);
      await _unmount(tester, container);
    });

    testWidgets('appear and go as the server says, without asking', (
      tester,
    ) async {
      tester.view
        ..physicalSize = const Size(900, 1100)
        ..devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      const id = 'mac/127.0.0.1:53119/AbCd=';
      final local = attachedApp();
      final (container, server) = await flutterPaneContainer(apps: [local]);
      server.remoteDevices.peers.add(_mac);
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: Scaffold(body: FlutterAppPane())),
        ),
      );
      await tester.runAsync(pumpEventQueue);
      await tester.pumpAndSettle();
      expect(find.textContaining('via Studio Mac'), findsNothing);
      final askedBefore = server.runs.asked.whereType<FlutterApps>().length;

      // The Mac's run attached: the server tells, nobody asked.
      server.runs.setApps(
        registryOf([
          local,
          attachedApp(id: id, label: 'shop', reloadMethod: 's0.reloadSources'),
        ]),
      );
      await tester.runAsync(pumpEventQueue);
      await tester.pumpAndSettle();
      expect(container.read(attachedAppsProvider).byId(id), isNotNull);
      // Picked, the pane says where it runs.
      await tester.tap(find.byKey(const ValueKey('flutter-app-picker')));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('shop').last);
      await tester.pumpAndSettle();
      expect(find.text('via Studio Mac'), findsOneWidget);

      // Its run stopped: gone again.
      server.runs.setApps(registryOf([local]));
      await tester.runAsync(pumpEventQueue);
      await tester.pumpAndSettle();
      expect(container.read(attachedAppsProvider).byId(id), isNull);
      expect(find.textContaining('via Studio Mac'), findsNothing);
      expect(
        server.runs.asked.whereType<FlutterApps>(),
        hasLength(askedBefore),
        reason: 'the list moved on the server\'s word alone',
      );
    });
  });
}
