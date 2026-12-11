import 'dart:async';
import 'dart:typed_data';

import 'package:agent_cli/process.dart';
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_devices/karmashala_devices.dart';
import 'package:karmashala_host/src/devices/device_screens.dart';
import 'package:karmashala_host/src/devices/live_screens.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/fake_command_runner.dart';

/// The producers behind a live screen (remote devices P2): a simulator's
/// MJPEG as JPEG items, one simulator per machine; an Android device needing
/// the scrcpy jar the bundle carries; and the words for each refusal.
void main() {
  const udid = '6F3A0000-0000-0000-0000-000000000001';
  const other = '6F3A0000-0000-0000-0000-000000000002';

  SimulatorTarget simulator(String id, {SimulatorState? state}) =>
      SimulatorTarget(
        IosSimulator(
          udid: id,
          name: 'iPhone 17 Pro',
          state: state ?? SimulatorState.booted,
          runtime: 'com.apple.CoreSimulator.SimRuntime.iOS-26-1',
          deviceTypeIdentifier: 'iPhone-17-Pro',
          isAvailable: true,
        ),
      );

  const android = AndroidTarget(
    AndroidDevice(
      serial: 'emulator-5554',
      environmentId: 'localPosix',
      state: DeviceConnectionState.device,
    ),
  );

  late _FakeBackend backend;
  late Map<String, StreamController<Uint8List>> pictures;

  ServerLiveScreens producers({
    Map<String, DeviceTarget> targets = const {},
    AdbService? adb,
    String scrcpyServer = '/nowhere/scrcpy-server',
  }) => ServerLiveScreens(
    find: (id) async => targets[id],
    adb: () async => adb,
    runner: FakeCommandRunner(environmentId: 'localPosix'),
    backend: backend,
    scrcpyServer: scrcpyServer,
    jpegs: (url) =>
        (pictures[url.toString()] = StreamController<Uint8List>()).stream,
  );

  setUp(() {
    backend = _FakeBackend();
    pictures = {};
  });

  test('a simulator\'s picture is JPEG frames, every one a keyframe, the '
      'format from the JPEG itself; touches go to WebDriverAgent', () async {
    final live = producers(targets: {udid: simulator(udid)});
    final screen = await live.start(udid);
    expect(backend.videos, [
      (udid, kRemoteSimulatorFps, kRemoteSimulatorScale),
    ]);
    final items = <DeviceScreenItem>[];
    final subscription = screen.items.listen(items.add);
    final feed = pictures.values.single;
    feed
      ..add(_jpeg(width: 590, height: 1278))
      ..add(_jpeg(width: 590, height: 1278))
      ..add(_jpeg(width: 1278, height: 590));
    await _settle();
    expect(items.map((i) => i.toJson()['t']), [
      'format',
      'frame',
      'frame',
      'format',
      'frame',
    ]);
    final first = items.first as DeviceScreenFormat;
    expect(
      (first.codec, first.width, first.height),
      (DeviceScreenCodec.jpeg, 590, 1278),
    );
    expect(items.whereType<DeviceScreenFrame>().every((f) => f.keyframe), true);

    // Points, not pixels: a tap in the middle lands in the middle.
    screen.gestures!
      ..pointerDown(0, .5, .5)
      ..pointerUp(0, .5, .5, const Duration(milliseconds: 40));
    await _settle();
    expect(backend.taps, [(udid, 201, 437)]);

    await subscription.cancel();
    await screen.stop();
    expect(backend.stops, 1);
  });

  test('one simulator at a time: a second is refused in words while the '
      'first shows, and may start once it stops', () async {
    final live = producers(
      targets: {udid: simulator(udid), other: simulator(other)},
    );
    final first = await live.start(udid);
    await expectLater(
      live.start(other),
      throwsA(
        isA<LiveScreenRefused>().having(
          (e) => e.message,
          'message',
          allOf(contains('one simulator live at a time'), contains(udid)),
        ),
      ),
    );
    await first.stop();
    final second = await live.start(other);
    await second.stop();
    expect(backend.videos.map((v) => v.$1), [udid, other]);
  });

  test('a device that is missing, not ready, or Android without the jar is '
      'refused in words', () async {
    final live = producers(
      targets: {
        udid: simulator(udid, state: SimulatorState.shutdown),
        'emulator-5554': android,
      },
      adb: AdbService(
        runner: FakeCommandRunner(environmentId: 'localPosix'),
        sdk: const AndroidSdk(
          root: EnvironmentPath(environmentId: 'localPosix', path: '/sdk'),
          adb: EnvironmentPath(
            environmentId: 'localPosix',
            path: '/sdk/platform-tools/adb',
          ),
        ),
      ),
    );
    Matcher refused(String words) => throwsA(
      isA<LiveScreenRefused>().having(
        (e) => e.message,
        'message',
        contains(words),
      ),
    );
    await expectLater(live.start('gone'), refused('No device is called'));
    await expectLater(live.start(udid), refused('shut down'));
    await expectLater(live.start('emulator-5554'), refused('no scrcpy-server'));
    await expectLater(
      live.start('emulator-5554'),
      refused(kScrcpyServerVariable),
    );
    await expectLater(
      producers(targets: {'emulator-5554': android}).start('emulator-5554'),
      refused('no Android SDK'),
    );
  });

  test('the jar is found beside the bundle, or where the variable says', () {
    final bundle = p.join(p.rootPrefix(p.current), 'opt', 'host');
    expect(
      scrcpyServerPath(
        environment: const {},
        executable: p.join(bundle, 'bin', 'karmashala_host'),
      ),
      p.join(bundle, 'lib', 'scrcpy-server'),
    );
    expect(
      scrcpyServerPath(
        environment: const {kScrcpyServerVariable: '/srv/scrcpy-server'},
        executable: p.join(bundle, 'bin', 'karmashala_host'),
      ),
      '/srv/scrcpy-server',
    );
  });

  test('a JPEG\'s size is read from its frame header, past other segments', () {
    expect(jpegSize(_jpeg(width: 1179, height: 2556)), (
      width: 1179,
      height: 2556,
    ));
    expect(jpegSize(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9])), isNull);
    expect(jpegSize(Uint8List.fromList([1, 2, 3, 4])), isNull);
  });
}

/// A JPEG's headers: SOI, an APP0 segment, a baseline SOF0 of the size, EOI.
Uint8List _jpeg({required int width, required int height}) =>
    Uint8List.fromList([
      0xFF, 0xD8, // SOI
      0xFF, 0xE0, 0x00, 0x06, 0x4A, 0x46, 0x49, 0x46, // APP0, 4 bytes
      0xFF, 0xC0, 0x00, 0x0B, 0x08, // SOF0, 8-bit
      height >> 8, height & 0xFF, width >> 8, width & 0xFF,
      0x01, 0x01, 0x11, 0x00, // one component
      0xFF, 0xD9, // EOI
    ]);

Future<void> _settle() async {
  for (var i = 0; i < 10; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

class _FakeBackend implements SimulatorBackend {
  final videos = <(String, int, double?)>[];
  final taps = <(String, int, int)>[];
  var stops = 0;

  @override
  String get id => 'fake';

  @override
  String get displayName => 'Fake';

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<void> attach(String udid) async {}

  @override
  Future<void> detach(String udid) async {}

  @override
  Future<SimulatorScreen?> screen(String udid) async =>
      const SimulatorScreen(points: DeviceScreenSize(width: 402, height: 874));

  @override
  Future<SimulatorVideoFeed> startVideo(
    String udid, {
    int fps = 30,
    double? scale,
  }) async {
    videos.add((udid, fps, scale));
    return SimulatorVideoFeed(
      url: Uri.parse('http://127.0.0.1:9100/${videos.length}'),
      stop: () async => stops++,
    );
  }

  @override
  Future<void> tap(String udid, int x, int y) async => taps.add((udid, x, y));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
