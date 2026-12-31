import 'dart:convert';
import 'dart:io';

import 'package:agent_cli/process.dart';
import 'package:karmashala_devices/src/data/simctl_service.dart';
import 'package:karmashala_devices/src/data/wda_backend.dart';
import 'package:karmashala_devices/src/data/wda_locator.dart';
import 'package:test/test.dart';

import 'support/fake_command_runner.dart';

class _Locator extends WdaLocator {
  @override
  WdaLocation? locate() =>
      const WdaLocation(appPath: '/wda.app', source: WdaSource.bundled);
}

void main() {
  late HttpServer server;
  late FakeCommandRunner runner;
  late WdaBackend backend;
  var ready = true;

  List<String> launched() => [
    for (final request in runner.requests)
      if (request.arguments.contains('launch'))
        request.arguments[request.arguments.length - 2],
  ];

  setUp(() async {
    ready = true;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) {
      request.response.write(
        jsonEncode({
          'value': {'ready': ready},
        }),
      );
      request.response.close();
    });
    runner = FakeCommandRunner();
    backend = WdaBackend(
      runner: runner,
      simctl: SimctlService(runner: runner),
      locator: _Locator(),
      httpPort: server.port,
    );
  });

  tearDown(() => server.close(force: true));

  test('two callers at once share one launch of the runner', () async {
    // `launch --terminate-running-process` twice: the second killed the first's
    // runner while that caller was using it.
    await Future.wait([backend.attach('A'), backend.attach('A')]);
    expect(launched(), ['A']);
  });

  test('a second simulator waits for the first to be attached', () async {
    await Future.wait([backend.attach('A'), backend.attach('B')]);
    expect(launched(), ['A', 'B']);
    expect(
      runner.requests.map((r) => r.arguments).toList(),
      anyElement(containsAllInOrder(['terminate', 'A'])),
      reason: 'both servers sit on the same host ports',
    );
  });

  test('a failed attach is tried again by the next caller', () async {
    runner.throwError = CommandException('no simctl');
    await expectLater(backend.attach('A'), throwsA(anything));
    runner.throwError = null;
    await backend.attach('A');
    expect(launched(), contains('A'));
  });
}
