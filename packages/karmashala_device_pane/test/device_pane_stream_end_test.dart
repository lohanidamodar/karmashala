import 'dart:async';

import 'package:agent_cli/process.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala_device_pane/pane.dart';
import 'package:karmashala_device_pane/providers.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

const _serial = 'F6IZLV6LMFT4U4ZT';

/// A live session that says only what the test has it say.
class _Session implements DeviceStreamSession {
  final reports = StreamController<DeviceStreamHealth>.broadcast();
  var stopped = false;

  @override
  String get serial => _serial;
  @override
  Uri get url => Uri.parse('http://127.0.0.1:9/');
  @override
  Stream<DeviceStreamHealth> get health => reports.stream;
  @override
  Stream<DeviceScreenSize> get videoSizeChanges => const Stream.empty();
  @override
  ScrcpyControlConnection? get control => null;
  @override
  void Function(bool) get setQuiet => (_) {};
  @override
  MediaStreamFactory get openTransportStream =>
      () => const Stream.empty();
  @override
  AccessUnitStreamFactory get openAccessUnits =>
      () => const Stream.empty();
  @override
  void setWatched(bool value) {}
  @override
  Future<void> stop() async => stopped = true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Service implements DeviceStreamService {
  final sessions = <_Session>[];

  @override
  Future<DeviceStreamSession> start(
    String serial, {
    int? maxSize,
    int? maxFps,
    bool useControlSocket = true,
    int? videoBitRate,
  }) async {
    sessions.add(_Session());
    return sessions.last;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Player implements Player {
  var disposed = false;

  @override
  PlayerState get state => const PlayerState();
  @override
  PlayerStream get stream => const _Streams();
  @override
  PlatformPlayer? get platform => null;
  @override
  Future<void> dispose() async => disposed = true;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Streams implements PlayerStream {
  const _Streams();

  @override
  Stream<bool> get playing => const Stream.empty();
  @override
  Stream<int?> get width => const Stream.empty();
  @override
  Stream<int?> get height => const Stream.empty();
  @override
  Stream<List<String>> get subtitle => const Stream.empty();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Controller implements VideoController {
  _Controller(this.player);

  @override
  final Player player;
  @override
  final notifier = ValueNotifier<PlatformVideoController?>(null);
  @override
  final id = ValueNotifier<int?>(null);
  @override
  final rect = ValueNotifier<Rect?>(null);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Player opens the test finishes by hand.
class _Players {
  final opens = <Completer<DeviceLivePlayer>>[];

  Future<DeviceLivePlayer> open(Uri url) {
    opens.add(Completer());
    return opens.last.future;
  }

  void finish() {
    final player = _Player();
    opens.last.complete((player: player, controller: _Controller(player)));
  }
}

DeviceStreamHealth _report(DeviceStreamState state) =>
    DeviceStreamHealth(state: state, detail: state.name);

/// With a real turn a frame: a cancelled subscription's future belongs to the
/// root zone, which a widget test's fake clock never runs.
Future<void> _frames(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 16));
  }
}

/// `ended` is said once: a live view that is busy when it comes has to answer
/// it afterwards, or the last frame stays up over a dead stream.
void main() {
  late _Service service;
  late _Players players;

  Future<void> startLiveView(WidgetTester tester) async {
    tester.view
      ..physicalSize = const Size(1440, 900)
      ..devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    service = _Service();
    players = _Players();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          androidSdkProvider.overrideWith(
            (ref) async => const AndroidSdk(
              root: EnvironmentPath(environmentId: 'windows', path: r'C:\sdk'),
              adb: EnvironmentPath(
                environmentId: 'windows',
                path: r'C:\sdk\platform-tools\adb.exe',
              ),
            ),
          ),
          androidEmulatorArgumentsProvider.overrideWithValue(const []),
          androidSlimmingServiceProvider.overrideWithValue(null),
          slimmingOnStartProvider.overrideWithValue(false),
          slimmingKeptCategoriesProvider.overrideWithValue(const {}),
          adbServiceProvider.overrideWithValue(null),
          devicesProvider.overrideWith(
            (ref) async => const [
              AndroidDevice(
                serial: _serial,
                environmentId: 'windows',
                state: DeviceConnectionState.device,
                model: 'CPH1989',
              ),
            ],
          ),
          avdsProvider.overrideWith((ref) async => const []),
          deviceScreenSizeProvider.overrideWith((ref, serial) async => null),
          hostCanRunSimulatorsProvider.overrideWithValue(false),
          iosSimulatorsProvider.overrideWith((ref) async => const []),
          simulatorBackendProvider.overrideWithValue(null),
          deviceStreamServiceProvider.overrideWithValue(service),
        ],
        child: MaterialApp(
          home: Scaffold(body: DevicePane(openPlayer: players.open)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Live view'));
    await _frames(tester);
    expect(players.opens, hasLength(1));
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 20));
  }

  testWidgets('a stream that ends while its player opens is restarted', (
    tester,
  ) async {
    await startLiveView(tester);
    service.sessions.single.reports.add(_report(DeviceStreamState.ended));
    await _frames(tester);
    players.finish();
    await _frames(tester);
    await tester.pump(const Duration(seconds: 1));
    await _frames(tester);

    expect(service.sessions, hasLength(2));
    expect(service.sessions.first.stopped, isTrue);
    await unmount(tester);
  });

  testWidgets('a stream that ends while its player re-attaches is restarted', (
    tester,
  ) async {
    await startLiveView(tester);
    players.finish();
    await _frames(tester);
    final session = service.sessions.single;
    session.reports.add(_report(DeviceStreamState.stalled));
    await _frames(tester);
    expect(players.opens, hasLength(2), reason: 're-attaching');

    session.reports.add(_report(DeviceStreamState.ended));
    await _frames(tester);
    players.finish();
    await _frames(tester);
    await tester.pump(const Duration(seconds: 1));
    await _frames(tester);

    expect(service.sessions, hasLength(2));
    await unmount(tester);
  });

  testWidgets('a restarted stream that ends at once is restarted again', (
    tester,
  ) async {
    await startLiveView(tester);
    players.finish();
    await _frames(tester);
    service.sessions.last.reports.add(_report(DeviceStreamState.ended));
    await _frames(tester);
    await tester.pump(const Duration(seconds: 1));
    await _frames(tester);
    expect(service.sessions, hasLength(2));

    service.sessions.last.reports.add(_report(DeviceStreamState.ended));
    await _frames(tester);
    players.finish();
    await _frames(tester);
    await tester.pump(const Duration(seconds: 2));
    await _frames(tester);
    expect(service.sessions, hasLength(3));
    await unmount(tester);
  });

  testWidgets('one that is well when the player opens is left alone', (
    tester,
  ) async {
    await startLiveView(tester);
    service.sessions.single.reports
      ..add(_report(DeviceStreamState.stalled))
      ..add(_report(DeviceStreamState.live));
    await _frames(tester);
    players.finish();
    await _frames(tester);
    await tester.pump(const Duration(seconds: 3));

    expect(service.sessions, hasLength(1));
    expect(players.opens, hasLength(1));
    await unmount(tester);
  });
}
