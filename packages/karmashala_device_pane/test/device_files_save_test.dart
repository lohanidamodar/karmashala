import 'dart:convert';
import 'dart:io';

import 'package:agent_cli/process.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala_device_pane/dialogs.dart';
import 'package:karmashala_device_pane/providers.dart';
import 'package:path/path.dart' as p;

import 'support/fake_command_runner.dart';

const _device = AndroidDevice(
  serial: 'emulator-5554',
  environmentId: 'windows',
  state: DeviceConnectionState.device,
);

/// Saves the device's one file, [name], into [directory], and answers the
/// host path adb was told to write.
Future<String> _save(
  WidgetTester tester,
  String name,
  Directory directory,
) async {
  final runner = FakeCommandRunner(
    responder: (request) {
      final argv = request.arguments;
      if (argv.contains('pull')) {
        return const CommandResult(
          exitCode: 0,
          stdout: '',
          stderr: '1 file pulled, 0 skipped. 12 bytes in 0.001s',
        );
      }
      final listing = argv.last.startsWith("ls -la '/sdcard/'")
          ? 'total 8\n-rw-rw---- 1 u0_a1 media_rw 12 2026-09-07 10:00 $name\n'
          : argv.last.contains("ls -lad '/sdcard'")
          ? 'drwxrwx--- 2 u0_a1 media_rw 4096 2026-09-07 10:00 /sdcard'
          : argv.last.contains("ls -lad '/sdcard/$name'")
          ? '-rw-rw---- 1 u0_a1 media_rw 12 2026-09-07 10:00 /sdcard/$name'
          : '';
      return CommandResult(
        exitCode: 0,
        stdout: base64.encode(utf8.encode(listing)),
        stderr: '',
      );
    },
  );
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        deviceFleetProvider.overrideWithValue(
          () async => DeviceFleet(
            adb: AdbService(
              runner: runner,
              sdk: const AndroidSdk(
                root: EnvironmentPath(
                  environmentId: 'windows',
                  path: r'C:\sdk',
                ),
                adb: EnvironmentPath(
                  environmentId: 'windows',
                  path: r'C:\sdk\platform-tools\adb.exe',
                ),
              ),
              hostFileExists: (_) async => false,
            ),
            simctl: null,
            backend: null,
            bootSimulator: (_) async {},
            simulatorIsBusy: (_) => false,
            refreshAndroid: () {},
            refreshSimulators: () {},
          ),
        ),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: DeviceFilesDialog(
            device: _device,
            pickDirectory:
                ({
                  required what,
                  context,
                  startNear,
                  confirmButtonText,
                }) async => directory.path,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.byTooltip('Save to this computer'));
  await tester.pumpAndSettle();
  return runner.requests
      .firstWhere((request) => request.arguments.contains('pull'))
      .arguments
      .last;
}

void main() {
  late Directory directory;
  setUp(() => directory = Directory.systemTemp.createTempSync('save-to-'));
  tearDown(() => directory.deleteSync(recursive: true));

  testWidgets('a file already there is kept, and the copy named beside it', (
    tester,
  ) async {
    File(p.join(directory.path, 'a.txt')).writeAsStringSync('mine');
    final saved = await _save(tester, 'a.txt', directory);
    expect(saved, p.join(directory.path, 'a-2.txt'));
  });

  testWidgets('a name Windows refuses is saved under one it takes', (
    tester,
  ) async {
    final saved = await _save(tester, 'log 10:30.txt', directory);
    expect(
      p.basename(saved),
      Platform.isWindows ? 'log 10-30.txt' : 'log 10:30.txt',
    );
  });
}
