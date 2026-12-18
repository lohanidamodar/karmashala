import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala_device_pane/pane.dart';
import 'package:karmashala_device_pane/ports.dart';
import 'package:karmashala_device_pane/providers.dart';

/// Records what the pane asks of the live view instead of starting
/// WebDriverAgent: a start is "starting", a stop is idle.
class _FakeLiveView extends SimulatorLiveViewController {
  _FakeLiveView(this._initial);

  final SimulatorLiveViewState _initial;
  final starts = <String>[];
  int stops = 0;

  @override
  SimulatorLiveViewState build() => _initial;

  @override
  Future<void> start(String udid) async {
    starts.add(udid);
    state = SimulatorLiveViewStarting(udid);
  }

  @override
  Future<void> stop() async {
    stops++;
    state = const SimulatorLiveViewIdle();
  }
}

class _StubBackend implements WdaBackend {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('the fake live view never reaches WDA');
}

const _udid = 'SIM-1';

final _simulator = IosSimulator(
  udid: _udid,
  name: 'iPhone 18 Pro',
  state: SimulatorState.booted,
  runtime: 'com.apple.CoreSimulator.SimRuntime.iOS-27-2',
  deviceTypeIdentifier: 'com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro',
  isAvailable: true,
);

void main() {
  late _FakeLiveView live;
  late List<String> opened;
  late bool tabOpen;
  late ValueNotifier<bool> shown;

  Future<void> pump(
    WidgetTester tester,
    Widget body, {
    SimulatorLiveViewState initial = const SimulatorLiveViewIdle(),
  }) async {
    tester.view
      ..physicalSize = const Size(1440, 900)
      ..devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    live = _FakeLiveView(initial);
    opened = [];
    tabOpen = true;
    shown = ValueNotifier(true);
    addTearDown(shown.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          androidSdkProvider.overrideWith((ref) async => null),
          devicesProvider.overrideWith((ref) async => const []),
          avdsProvider.overrideWith((ref) async => const []),
          androidEmulatorArgumentsProvider.overrideWithValue(const []),
          androidSlimmingServiceProvider.overrideWithValue(null),
          slimmingOnStartProvider.overrideWithValue(false),
          slimmingKeptCategoriesProvider.overrideWithValue(const {}),
          hostCanRunSimulatorsProvider.overrideWithValue(true),
          iosSimulatorsProvider.overrideWith((ref) async => [_simulator]),
          simulatorBackendProvider.overrideWithValue(_StubBackend()),
          simulatorLiveViewProvider.overrideWith(() => live),
          // A host with tabs, as the app is.
          devicePreviewOpenerProvider.overrideWithValue((ref, device) {}),
          simulatorPreviewOpenerProvider.overrideWithValue(
            (ref, udid) => opened.add(udid),
          ),
          devicePreviewTabOpenProvider.overrideWithValue((id) => tabOpen),
        ],
        child: MaterialApp(
          home: Scaffold(
            // The workbench's region: it drops a tab's widget once the tab is
            // out of sight or closed, and the container lives on.
            body: ValueListenableBuilder<bool>(
              valueListenable: shown,
              builder: (context, on, _) => on ? body : const SizedBox(),
            ),
          ),
        ),
      ),
    );
    // Not settle: a starting live view spins for as long as it starts.
    await tester.pump();
    await tester.pump();
  }

  Widget tab() => DevicePane.preview(serial: simulatorPreviewId(_udid));

  testWidgets('the row opens a tab and starts the live view there', (
    tester,
  ) async {
    await pump(tester, const DevicePane());

    await tester.tap(find.byKey(const Key('live-view-$_udid')));
    await tester.pump();

    expect(live.starts, [_udid]);
    expect(opened, [_udid]);
    expect(
      find.textContaining('Starting the live view'),
      findsNothing,
      reason: 'the picture is the tab\'s, not drawn over the list',
    );
  });

  testWidgets('a row whose simulator is live only brings its tab forward', (
    tester,
  ) async {
    await pump(
      tester,
      const DevicePane(),
      initial: const SimulatorLiveViewStarting(_udid),
    );

    await tester.tap(find.byKey(const Key('live-view-$_udid')));
    await tester.pump();

    expect(live.starts, isEmpty);
    expect(opened, [_udid]);
  });

  testWidgets('the tab offers Start when its live view is off', (tester) async {
    await pump(tester, tab());

    expect(find.text('The live view of iPhone 18 Pro is off.'), findsOneWidget);
    await tester.tap(find.text('Start live view'));
    await tester.pump();
    expect(live.starts, [_udid]);
  });

  testWidgets('the tab stops a live view from its toolbar', (tester) async {
    // Failed counts as on: the toolbar is how it is put away.
    await pump(
      tester,
      tab(),
      initial: const SimulatorLiveViewFailed(_udid, 'gone'),
    );

    await tester.tap(find.text('Stop'));
    await tester.pump();
    expect(live.stops, 1);
    expect(find.text('The live view of iPhone 18 Pro is off.'), findsOneWidget);
  });

  testWidgets('closing the tab stops its live view', (tester) async {
    await pump(
      tester,
      tab(),
      initial: const SimulatorLiveViewFailed(_udid, 'gone'),
    );

    tabOpen = false;
    shown.value = false;
    await tester.pump();
    await tester.pump();
    expect(live.stops, 1);
  });

  testWidgets('putting the tab out of sight leaves the live view running', (
    tester,
  ) async {
    await pump(
      tester,
      tab(),
      initial: const SimulatorLiveViewFailed(_udid, 'gone'),
    );

    // Still in the workbench, only not shown.
    shown.value = false;
    await tester.pump();
    await tester.pump();
    expect(live.stops, 0);
  });
}
