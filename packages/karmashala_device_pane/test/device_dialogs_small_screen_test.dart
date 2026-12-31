import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala_device_pane/providers.dart';
import 'package:karmashala_device_pane/src/presentation/android_slimming_dialog.dart';
import 'package:karmashala_device_pane/src/presentation/device_apps_dialog.dart';
import 'package:karmashala_device_pane/src/presentation/device_controls.dart';
import 'package:karmashala_device_pane/src/presentation/device_state_dialog.dart';
import 'package:karmashala_device_pane/src/presentation/simulator_slimming_dialog.dart';
import 'package:karmashala_devices/karmashala_devices.dart';
import 'package:karmashala_ui/theme.dart';

const _device = AndroidDevice(
  serial: 'emulator-5554',
  environmentId: 'windows',
  state: DeviceConnectionState.device,
);

/// Every device dialog on the smallest phone, at the largest text the app is
/// asked to carry.
void main() {
  final dialogs = <String, Future<void> Function(BuildContext)>{
    'device settings': (context) => showDeviceStateDialog(
      context,
      deviceLabel: 'Pixel 8 Pro (emulator-5554)',
      apply: (_) async => 'Set.',
    ),
    'open URL': askForDeviceUrl,
    'apps': (context) => DeviceAppsDialog.show(context, _device),
    'Android slimming': AndroidSlimmingDialog.show,
    'simulator slimming': SimulatorSlimmingDialog.show,
  };

  for (final MapEntry(key: name, value: show) in dialogs.entries) {
    testWidgets('$name fits 360px at 1.6x text', (tester) async {
      tester.view
        ..physicalSize = const Size(360, 640)
        ..devicePixelRatio = 1.0;
      tester.platformDispatcher.textScaleFactorTestValue = 1.6;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            slimmingOnStartProvider.overrideWithValue(true),
            slimmingKeptCategoriesProvider.overrideWithValue(const {}),
            androidSlimmingServiceProvider.overrideWithValue(null),
            simctlServiceProvider.overrideWithValue(null),
            simulatorBackendProvider.overrideWithValue(null),
            iosSimulatorsProvider.overrideWith((ref) async => const []),
            devicesProvider.overrideWith((ref) async => const [_device]),
            avdsProvider.overrideWith((ref) async => const []),
            androidSdkProvider.overrideWith((ref) async => null),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => show(context),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(tester.takeException(), isNull);
      for (final field in find.byType(TextField).evaluate()) {
        expect(field.size!.width, greaterThan(80));
      }
    });
  }
}
