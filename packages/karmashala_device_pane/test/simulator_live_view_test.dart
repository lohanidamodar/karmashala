import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala_device_pane/providers.dart';
import 'package:karmashala_devices/karmashala_devices.dart';

/// Starts videos when told to: WebDriverAgent takes seventeen seconds, and
/// everything here is about what may happen in them.
class _Backend implements WdaBackend {
  final starts = <String, Completer<void>>{};
  final stopped = <String>[];
  late Uri url;

  @override
  Future<SimulatorVideoFeed> startVideo(
    String udid, {
    int fps = 30,
    double? scale,
  }) async {
    await (starts[udid] = Completer<void>()).future;
    return SimulatorVideoFeed(url: url, stop: () async => stopped.add(udid));
  }

  @override
  Future<SimulatorScreen?> screen(String udid) async => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late HttpServer server;
  late _Backend backend;
  late ProviderContainer container;
  final bodies = <HttpResponse>[];

  setUp(() async {
    bodies.clear();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) {
      request.response.bufferOutput = false;
      request.response.write('--frame\r\n');
      bodies.add(request.response);
    });
    backend = _Backend()..url = Uri.parse('http://127.0.0.1:${server.port}/');
    container = ProviderContainer(
      overrides: [simulatorBackendProvider.overrideWithValue(backend)],
    );
    container.listen(simulatorLiveViewProvider, (_, _) {});
  });

  tearDown(() async {
    container.dispose();
    await server.close(force: true);
  });

  SimulatorLiveViewController controller() =>
      container.read(simulatorLiveViewProvider.notifier);
  SimulatorLiveViewState state() => container.read(simulatorLiveViewProvider);

  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(done(), isTrue);
  }

  test('stopped while starting, it stays stopped', () async {
    final starting = controller().start('A');
    await until(() => backend.starts.containsKey('A'));
    await controller().stop();
    backend.starts['A']!.complete();
    await starting;

    expect(state(), isA<SimulatorLiveViewIdle>());
    expect(backend.stopped, ['A']);
  });

  test('starting another simulator meanwhile switches to it', () async {
    final first = controller().start('A');
    await until(() => backend.starts.containsKey('A'));
    final second = controller().start('B');
    await until(() => backend.starts.containsKey('B'));
    backend.starts['A']!.complete();
    backend.starts['B']!.complete();
    await Future.wait([first, second]);

    expect((state() as SimulatorLiveViewRunning).view.udid, 'B');
    expect(backend.stopped, ['A']);
  });

  test('disposed while starting, it touches nothing', () async {
    final starting = controller().start('A');
    await until(() => backend.starts.containsKey('A'));
    container.dispose();
    backend.starts['A']!.complete();
    await starting;
    expect(backend.stopped, ['A']);
  });

  test('a picture stream that ends is told, and torn down', () async {
    // It used to leave the last frame up as if it were live.
    final starting = controller().start('A');
    await until(() => backend.starts.containsKey('A'));
    backend.starts['A']!.complete();
    await starting;
    await until(() => bodies.isNotEmpty);
    await bodies.single.close();

    await until(() => state() is SimulatorLiveViewFailed);
    expect(backend.stopped, ['A']);
  });
}
