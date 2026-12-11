import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:agent_cli/process.dart' show CommandRunner;
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_devices/karmashala_devices.dart';
import 'package:path/path.dart' as p;

import 'device_screens.dart';
import 'server_devices.dart';

/// Names the scrcpy server jar this server pushes to an Android device for
/// its live screen, overriding where the bundle keeps it.
const String kScrcpyServerVariable = 'KARMASHALA_SCRCPY_SERVER';

/// A remote viewer's Android picture: capped so it crosses a LAN or the
/// relay without queueing. The size is the local pane's.
const int kRemoteScreenBitRate = 2000000;
const int kRemoteScreenFps = 30;
const int kRemoteScreenMaxSize = 1024;

/// A remote viewer's simulator picture: half scale, 15 fps.
const double kRemoteSimulatorScale = 0.5;
const int kRemoteSimulatorFps = 15;

/// Where this server's scrcpy server jar is: [kScrcpyServerVariable] when
/// set, else `lib/scrcpy-server` in the bundle the executable runs from
/// (`<bundle>/bin/karmashala_host` beside `<bundle>/lib`), where the release
/// builds copy it.
String scrcpyServerPath({
  Map<String, String>? environment,
  String? executable,
}) {
  final named = (environment ?? Platform.environment)[kScrcpyServerVariable];
  if (named != null && named.trim().isNotEmpty) return named.trim();
  final bin = p.dirname(executable ?? Platform.resolvedExecutable);
  return p.join(p.dirname(bin), 'lib', 'scrcpy-server');
}

/// The live pictures of this machine's own devices, for [DeviceScreens]: an
/// Android device through scrcpy (H.264), a simulator through
/// WebDriverAgent's MJPEG (JPEG). WebDriverAgent serves one picture per
/// machine on fixed ports, so a second simulator is refused while one shows.
class ServerLiveScreens {
  ServerLiveScreens({
    required Future<DeviceTarget?> Function(String id) find,
    required Future<AdbService?> Function() adb,
    required CommandRunner runner,
    required SimulatorBackend? backend,
    required String scrcpyServer,
    Stream<Uint8List> Function(Uri url)? jpegs,
    Stopwatch? clock,
  }) : _find = find,
       _adb = adb,
       _runner = runner,
       _backend = backend,
       _scrcpyServer = scrcpyServer,
       _jpegs = jpegs ?? MjpegStream.connect,
       _clock = clock ?? (Stopwatch()..start());

  /// The producers for [devices]' machine.
  factory ServerLiveScreens.of(
    ServerDevices devices, {
    required String scrcpyServer,
  }) => ServerLiveScreens(
    find: (id) async => (await devices.fleet()).find(id),
    adb: devices.adb,
    runner: devices.runners.forEnvironment(devices.environment),
    backend: devices.backend,
    scrcpyServer: scrcpyServer,
  );

  final Future<DeviceTarget?> Function(String id) _find;
  final Future<AdbService?> Function() _adb;
  final CommandRunner _runner;
  final SimulatorBackend? _backend;
  final String _scrcpyServer;
  final Stream<Uint8List> Function(Uri url) _jpegs;
  final Stopwatch _clock;

  /// The simulator whose picture WebDriverAgent is serving, or starting.
  String? _simulator;

  /// A [LiveScreenStarter].
  Future<LiveScreen> start(String id) async {
    final target = await _find(id);
    if (target == null) {
      throw LiveScreenRefused('No device is called "$id" on this machine.');
    }
    final notReady = target.notReadyReason;
    if (notReady != null) throw LiveScreenRefused(notReady);
    return switch (target) {
      AndroidTarget() => _android(target.id),
      SimulatorTarget() => _simulatorScreen(target.id),
      IosDeviceTarget() => throw LiveScreenRefused(
        '${target.label} is a physical iPhone, and this machine cannot show '
        'its screen: devicectl has no screen capture. Use an iOS Simulator, '
        'or run the app on it with flutter_run.',
      ),
    };
  }

  Future<LiveScreen> _android(String serial) async {
    final adb = await _adb();
    if (adb == null) {
      throw const LiveScreenRefused(
        'This machine has no Android SDK, so it cannot show an Android screen.',
      );
    }
    final jar = File(_scrcpyServer);
    if (!jar.existsSync()) {
      throw LiveScreenRefused(
        'This server has no scrcpy-server to show Android screens with (looked '
        'for ${jar.path}). Reinstall the server, or set $kScrcpyServerVariable '
        'to the scrcpy-server file.',
      );
    }
    final service = DeviceStreamService(
      adb: adb,
      runner: _runner,
      serverBytes: jar.readAsBytes,
    );
    final session = await service.start(
      serial,
      maxSize: kRemoteScreenMaxSize,
      // An emulator's software encoder keeps its own lower rate: asking it
      // for more queues frames and adds lag.
      maxFps: DeviceStreamService.isEmulatorSerial(serial)
          ? null
          : kRemoteScreenFps,
      videoBitRate: kRemoteScreenBitRate,
    );
    session.setWatched(true);
    DeviceGestureSink? inner;
    final control = session.control;
    if (control != null) {
      inner = ScrcpyGestureSink(
        connection: control,
        videoSize: () => session.videoSize,
      );
    } else {
      final size = await adb.screenSize(serial);
      if (size != null) {
        inner = AdbGestureSink(adb: adb, serial: serial, screen: size);
      }
    }
    return _AndroidScreen(
      session,
      inner == null
          ? null
          : ObservedGestureSink(inner, onInput: session.noteInput),
    );
  }

  Future<LiveScreen> _simulatorScreen(String udid) async {
    final backend = _backend;
    if (backend == null) {
      throw const LiveScreenRefused(
        'This machine has no WebDriverAgent, so it cannot show a simulator '
        'live.',
      );
    }
    final holder = _simulator;
    if (holder != null && holder != udid) {
      throw LiveScreenRefused(
        'This Mac shows one simulator live at a time, and $holder is showing '
        'now. Close that live view first.',
      );
    }
    _simulator = udid;
    try {
      final screen = await backend.screen(udid);
      final feed = await backend.startVideo(
        udid,
        fps: kRemoteSimulatorFps,
        scale: kRemoteSimulatorScale,
      );
      return _SimulatorScreen(
        jpegs: _jpegs(feed.url),
        clock: _clock,
        gestures: screen == null
            ? null
            : SimulatorGestureSink(
                backend: backend,
                udid: udid,
                screen: screen.points,
              ),
        onStop: () async {
          if (_simulator == udid) _simulator = null;
          await feed.stop();
        },
      );
    } on Object {
      if (_simulator == udid) _simulator = null;
      rethrow;
    }
  }
}

class _AndroidScreen implements LiveScreen {
  _AndroidScreen(this._session, this.gestures);

  final DeviceStreamSession _session;

  @override
  final DeviceGestureSink? gestures;

  @override
  Stream<DeviceScreenItem> get items {
    late final StreamController<DeviceScreenItem> out;
    StreamSubscription<DeviceAccessUnit>? units;
    StreamSubscription<DeviceStreamHealth>? health;
    String? endedWith;
    ({int width, int height})? size;

    void finish() {
      if (out.isClosed) return;
      final words = endedWith;
      if (words != null) out.addError(LiveScreenRefused(words));
      unawaited(out.close());
    }

    out = StreamController<DeviceScreenItem>(
      onListen: () {
        health = _session.health.listen((report) {
          if (report.state != DeviceStreamState.ended) return;
          endedWith = report.detail;
          finish();
        });
        units = _session.openAccessUnits().listen(
          (unit) {
            if (unit.width > 0 &&
                unit.height > 0 &&
                (unit.width, unit.height) != (size?.width, size?.height)) {
              size = (width: unit.width, height: unit.height);
              out.add(
                DeviceScreenFormat(
                  codec: DeviceScreenCodec.h264,
                  width: unit.width,
                  height: unit.height,
                ),
              );
            }
            out.add(
              DeviceScreenFrame(
                bytes: unit.bytes,
                keyframe: unit.keyframe,
                ptsUs: unit.ptsUs,
              ),
            );
          },
          onError: (Object error) {
            endedWith ??= '$error';
            finish();
          },
          onDone: finish,
        );
      },
      onCancel: () async {
        // Not awaited: the access units are an `async*` that finishes
        // cancelling only at its next frame, which an idle device may never
        // send — stopping the session ends it.
        unawaited(units?.cancel());
        await health?.cancel();
      },
    );
    return out.stream;
  }

  @override
  Future<void> stop() => _session.stop();
}

class _SimulatorScreen implements LiveScreen {
  _SimulatorScreen({
    required Stream<Uint8List> jpegs,
    required Stopwatch clock,
    required this.gestures,
    required Future<void> Function() onStop,
  }) : _jpegs = jpegs,
       _clock = clock,
       _onStop = onStop;

  final Stream<Uint8List> _jpegs;
  final Stopwatch _clock;
  final Future<void> Function() _onStop;
  var _stopped = false;

  @override
  final DeviceGestureSink? gestures;

  /// Not an `async*` over the pictures: one of those cancelled while it
  /// waits for a picture that never comes (an idle simulator) never
  /// finishes cancelling.
  @override
  Stream<DeviceScreenItem> get items {
    ({int width, int height})? size;
    StreamSubscription<Uint8List>? pictures;
    late final StreamController<DeviceScreenItem> out;
    out = StreamController<DeviceScreenItem>(
      onListen: () {
        pictures = _jpegs.listen(
          (jpeg) {
            final read = jpegSize(jpeg);
            if (read == null) return;
            if (read != size) {
              size = read;
              out.add(
                DeviceScreenFormat(
                  codec: DeviceScreenCodec.jpeg,
                  width: read.width,
                  height: read.height,
                ),
              );
            }
            out.add(
              DeviceScreenFrame(
                bytes: jpeg,
                keyframe: true,
                ptsUs: _clock.elapsedMicroseconds,
              ),
            );
          },
          onError: out.addError,
          onDone: () => unawaited(out.close()),
        );
      },
      onCancel: () => pictures?.cancel(),
    );
    return out.stream;
  }

  @override
  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    await _onStop();
  }
}

/// A JPEG's size from its start-of-frame header, or null when [bytes] holds
/// none.
({int width, int height})? jpegSize(Uint8List bytes) {
  if (bytes.length < 4 || bytes[0] != 0xFF || bytes[1] != 0xD8) return null;
  var at = 2;
  while (at + 3 < bytes.length) {
    if (bytes[at] != 0xFF) {
      at += 1;
      continue;
    }
    final marker = bytes[at + 1];
    // Fill bytes, and the markers that carry no length.
    if (marker == 0xFF) {
      at += 1;
      continue;
    }
    if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD8)) {
      at += 2;
      continue;
    }
    final isFrameStart =
        marker >= 0xC0 &&
        marker <= 0xCF &&
        marker != 0xC4 &&
        marker != 0xC8 &&
        marker != 0xCC;
    if (isFrameStart) {
      if (at + 8 >= bytes.length) return null;
      final height = (bytes[at + 5] << 8) | bytes[at + 6];
      final width = (bytes[at + 7] << 8) | bytes[at + 8];
      if (width == 0 || height == 0) return null;
      return (width: width, height: height);
    }
    final length = (bytes[at + 2] << 8) | bytes[at + 3];
    if (length < 2) return null;
    at += 2 + length;
  }
  return null;
}
