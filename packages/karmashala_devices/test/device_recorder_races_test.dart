import 'dart:async';
import 'dart:io';

import 'package:agent_cli/process.dart';
import 'package:karmashala_core/util.dart';
import 'package:karmashala_devices/karmashala_devices.dart';
import 'package:test/test.dart';

import 'support/fake_command_runner.dart';

/// Starting a recording awaits a folder and a process, so a second press, a
/// teardown, or an old process's exit can land in between.
void main() {
  late Directory directory;
  late Completer<String> folder;
  late List<FakeProcessHandle> processes;
  late AdbService adb;
  late DeviceRecorder recorder;

  final target = AndroidTarget(
    const AndroidDevice(
      serial: 'S1',
      environmentId: 'local',
      state: DeviceConnectionState.device,
    ),
  );

  setUp(() {
    directory = Directory.systemTemp.createTempSync('recorder_races_');
    folder = Completer<String>();
    processes = [];
    final runner = FakeCommandRunner(
      processFactory: (_) {
        final process = FakeProcessHandle();
        processes.add(process);
        return process;
      },
      responder: (request) {
        // The device's screenrecord exits when it is interrupted.
        if (request.arguments.contains('pkill')) processes.last.complete(0);
        return const CommandResult(exitCode: 0, stdout: '', stderr: '');
      },
    );
    adb = AdbService(
      runner: runner,
      sdk: const AndroidSdk(
        root: EnvironmentPath(environmentId: 'local', path: '/sdk'),
        adb: EnvironmentPath(environmentId: 'local', path: '/sdk/adb'),
      ),
    );
    recorder = DeviceRecorder(
      clock: const SystemClock(),
      recordingDirectory: () => folder.future,
      simctl: () => null,
    );
  });

  tearDown(() => directory.deleteSync(recursive: true));

  test('a second start while the first is still opening is ignored', () async {
    final first = recorder.startScreenRecord(target, adb);
    final second = recorder.startScreenRecord(target, adb);
    folder.complete(directory.path);
    await Future.wait([first, second]);

    expect(processes, hasLength(1));
    expect(recorder.state, isA<DeviceRecordingActive>());
  });

  test('a start that failed does not refuse the next one', () async {
    folder.completeError(StateError('no folder'));
    await recorder.startScreenRecord(target, adb);
    expect(recorder.state, isA<DeviceRecordingIdle>());

    folder = Completer<String>()..complete(directory.path);
    await recorder.startScreenRecord(target, adb);
    expect(recorder.state, isA<DeviceRecordingActive>());
  });

  test('abandoned while starting, it leaves nothing recording', () async {
    final states = <DeviceRecordingState>[];
    recorder.onChanged = states.add;
    final starting = recorder.startScreenRecord(target, adb);
    await recorder.abandon();
    folder.complete(directory.path);
    await starting;

    for (final process in processes) {
      expect(process.exitCode, completes);
    }
    expect(states, isEmpty);
  });

  test('a recording whose process cannot be interrupted still ends', () async {
    folder.complete(directory.path);
    final simctl = SimctlService(
      runner: FakeCommandRunner(processFactory: (_) => _StubbornProcess()),
    );
    recorder = DeviceRecorder(
      clock: const SystemClock(),
      recordingDirectory: () => folder.future,
      simctl: () => simctl,
    );
    await recorder.startSimulatorRecording(
      SimulatorTarget(
        IosSimulator(
          udid: 'U1',
          name: 'iPhone',
          state: SimulatorState.booted,
          runtime: 'com.apple.CoreSimulator.SimRuntime.iOS-26-0',
          deviceTypeIdentifier:
              'com.apple.CoreSimulator.SimDeviceType.iPhone-17',
          isAvailable: true,
        ),
      ),
    );
    await recorder.stop();
    expect(recorder.state, isA<DeviceRecordingIdle>());
  });
}

class _StubbornProcess extends FakeProcessHandle {
  @override
  Future<void> interrupt() async => throw StateError('no such process');
}
