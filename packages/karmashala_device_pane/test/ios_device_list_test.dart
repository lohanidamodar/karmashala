import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala_device_pane/providers.dart';
import 'package:karmashala_device_pane/widgets.dart';
import 'package:karmashala_ui/theme.dart';

/// The physical iPhones on this Mac (remote devices P4): a row each with its
/// state, no actions — devicectl cannot show or touch a phone's screen.

const _phone = IosPhysicalDevice(
  udid: '00008130-A',
  name: 'A rather long iPhone name that has to fit somewhere',
  model: 'iPhone 15 Pro',
  osVersion: '18.1',
  connection: IosDeviceConnection.usb,
  state: IosDeviceState.connected,
);

const _ipad = IosPhysicalDevice(
  udid: '00008130-B',
  name: 'Old iPad',
  state: IosDeviceState.developerModeOff,
);

Future<void> _pump(
  WidgetTester tester, {
  required bool mac,
  double width = 460,
  double textScale = 1.0,
}) async {
  tester.view
    ..physicalSize = Size(width, 600)
    ..devicePixelRatio = 1.0;
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        hostCanRunSimulatorsProvider.overrideWithValue(mac),
        physicalIosDevicesProvider.overrideWith((ref) async => [_phone, _ipad]),
      ],
      child: MaterialApp(
        theme: AppTheme.light(),
        home: const Scaffold(
          body: SingleChildScrollView(child: IosDeviceList()),
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('each phone with its state, and nothing to press', (
    tester,
  ) async {
    await _pump(tester, mac: true);
    expect(find.text('IPHONES AND IPADS'), findsOneWidget);
    expect(find.byKey(const Key('ios-device-00008130-A')), findsOneWidget);
    expect(
      find.textContaining('connected by USB · apps and flutter run, no screen'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Developer Mode is off on the phone'),
      findsOneWidget,
    );
    expect(find.byType(IconButton), findsNothing);
  });

  testWidgets('off macOS the section is not there', (tester) async {
    await _pump(tester, mac: false);
    expect(find.text('IPHONES AND IPADS'), findsNothing);
  });

  for (final (width, scale) in [(360.0, 1.0), (360.0, 1.6), (1200.0, 1.6)]) {
    testWidgets('fits at ${width.toInt()} px, text ${scale}x', (tester) async {
      await _pump(tester, mac: true, width: width, textScale: scale);
      expect(find.byKey(const Key('ios-device-00008130-B')), findsOneWidget);
    });
  }

  test('state lines for every state', () {
    for (final state in IosDeviceState.values) {
      final line = iosDeviceStateLine(
        IosPhysicalDevice(udid: 'u', name: 'n', state: state),
      );
      expect(line, isNotEmpty, reason: state.name);
    }
  });
}
