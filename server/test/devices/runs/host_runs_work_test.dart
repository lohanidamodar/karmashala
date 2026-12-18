import 'dart:async';
import 'dart:io';

import 'package:agent_cli/process.dart' show EnvironmentPath;
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_flutter_apps/flutter_apps.dart';
import 'package:karmashala_host/src/devices/peers/peer_checkout_sync.dart';
import 'package:karmashala_host/src/devices/runs/host_runs_work.dart';
import 'package:karmashala_host/src/devices/runs/host_tunnels.dart';
import 'package:karmashala_host/src/flutter/flutter_loop.dart'
    show FlutterLoopOutcome;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../flutter/flutter_fixture.dart';

/// The Mac's side of a run for a paired Windows server (remote devices P3):
/// runs only in a synced mirror, resolves its packages first, claims the
/// device as `peer:<device>`, and drives only the runs that peer started.
void main() {
  late Directory data;
  late _FakeFlutter flutter;
  late ServerHostRunsWork work;

  setUp(() {
    data = Directory.systemTemp.createTempSync('host_runs_');
    addTearDown(() => data.deleteSync(recursive: true));
    flutter = _FakeFlutter();
    work = ServerHostRunsWork(dataDirectory: data.path, flutter: flutter);
  });

  String mirror(String device, String project) {
    final path = hostMirrorPath(data.path, device, project);
    Directory(path).createSync(recursive: true);
    return path;
  }

  void resolved(String folder) {
    final file = File(p.join(folder, '.dart_tool', 'package_config.json'));
    file.parent.createSync(recursive: true);
    file.writeAsStringSync('{}');
  }

  Future<Object?> run(
    String device, {
    String project = 'r1',
    String deviceId = '6F3A-UDID',
    String? directory,
  }) => work.handle(
    HostRunsFlutterRun(
      project: project,
      deviceId: deviceId,
      arguments: const ['--flavor', 'dev'],
      directory: directory,
    ),
    device: device,
  );

  Matcher refused(DataRefusalCode code, String words) => throwsA(
    isA<DataRefused>()
        .having((r) => r.code, 'code', code)
        .having((r) => r.message, 'message', contains(words)),
  );

  test('the loop answers a pub get\'s end, and its output as bytes', () async {
    final fixture = FlutterFixture();
    addTearDown(fixture.close);
    final loop = fixture.work.loop;
    expect(await loop.whenEnded('never'), isNull);
    final outcome = await loop.pubGet(wslProject);
    final pane = outcome.run!.paneId;
    expect(loop.outputBytesOf(pane), isNotNull);
    final ended = loop.whenEnded(pane);
    fixture.lastProcess.finish(3);
    final run = await ended.timeout(const Duration(seconds: 5));
    expect(run!.exitCode, 3);
    expect((await loop.whenEnded(pane))!.exitCode, 3);
  });

  test('a run with no mirror is refused: sync first', () async {
    await expectLater(
      run('win-box'),
      refused(DataRefusalCode.notFound, 'sync it first'),
    );
    expect(flutter.launched, isEmpty);
  });

  test('a fresh mirror runs pub get to its end before the run, and the '
      'claim is held as peer:<device>', () async {
    final folder = p.join(mirror('win-box', 'r1'), 'app');
    Directory(folder).createSync();
    final answer = await run('win-box', directory: 'app') as Map;

    expect(flutter.pubGets.single.path, folder);
    expect(flutter.waited, ['hosted-pub']);
    final launched = flutter.launched.single;
    expect(launched.project.path, folder);
    expect(launched.project.environmentId, 'windows');
    expect(launched.deviceId, '6F3A-UDID');
    expect(launched.sessionId, 'peer:win-box');
    expect(launched.arguments, ['--flavor', 'dev']);
    expect((answer['run'] as Map)['paneId'], 'hosted-1');
    expect(work.panesOf('win-box'), ['hosted-1']);
  });

  test('a resolved mirror runs at once; a failed pub get refuses with its '
      'tail', () async {
    resolved(mirror('win-box', 'r1'));
    await run('win-box');
    expect(flutter.pubGets, isEmpty);

    mirror('win-box', 'r2');
    flutter.pubGetExit = 1;
    await expectLater(
      run('win-box', project: 'r2'),
      refused(DataRefusalCode.failed, 'Because demo depends on'),
    );
    expect(flutter.launched, hasLength(1));
  });

  test(
    'a prefixed device, a climbing folder and a bad key are refused',
    () async {
      resolved(mirror('win-box', 'r1'));
      await expectLater(
        run('win-box', deviceId: 'pc/emulator-5554'),
        refused(DataRefusalCode.denied, 'another machine'),
      );
      await expectLater(
        run('win-box', directory: '../other'),
        refused(DataRefusalCode.invalid, 'relative folder'),
      );
      await expectLater(
        run('win-box', project: '../r1'),
        refused(DataRefusalCode.invalid, 'project key'),
      );
      expect(flutter.launched, isEmpty);
    },
  );

  test('the local socket may not ask hostRuns.*', () async {
    await expectLater(
      work.handle(const HostRunsCall(tool: 'flutter_apps', arguments: {})),
      refused(DataRefusalCode.denied, 'device_runs'),
    );
  });

  test('sync requests go to the mirrors, refused until they exist', () async {
    const begin = HostRunsSyncBegin(project: 'r1', snapshot: 'abc', size: 3);
    await expectLater(
      work.handle(begin, device: 'win-box'),
      refused(DataRefusalCode.unavailable, 'no mirrors'),
    );
    final asked = <(Object, String)>[];
    work.sync = (request, device) async {
      asked.add((request, device));
      return const HostSyncStart(uploadId: 'u1');
    };
    final start = await work.handle(begin, device: 'win-box');
    expect((start! as HostSyncStart).uploadId, 'u1');
    expect(asked.single.$2, 'win-box');
  });

  group('calls', () {
    setUp(() async {
      resolved(mirror('win-box', 'r1'));
      await run('win-box');
      flutter.apps['hosted-1'] = '127.0.0.1:5/a=';
      flutter.others.add('127.0.0.1:9/mine=');
    });

    Future<Object?> call(
      String tool,
      Map<String, Object?> arguments, {
      String device = 'win-box',
    }) => work.handle(
      HostRunsCall(tool: tool, arguments: arguments),
      device: device,
    );

    test(
      'only the allowlisted tools, and flutter_run only to stop or read',
      () async {
        await expectLater(
          call('device_tap', {}),
          refused(DataRefusalCode.denied, 'not one hostRuns.call runs'),
        );
        await expectLater(
          call('flutter_run', {'action': 'pubGet'}),
          refused(DataRefusalCode.denied, 'stop" or "status'),
        );
        await call('flutter_reload', {'appId': '127.0.0.1:5/a='});
        final (tool, arguments, holder) = flutter.calls.last;
        expect(tool, 'flutter_reload');
        expect(arguments, {'appId': '127.0.0.1:5/a='});
        expect(holder, 'peer:win-box');
      },
    );

    test('a peer cannot touch an app or run it did not start', () async {
      await expectLater(
        call('flutter_reload', {'appId': '127.0.0.1:9/mine='}),
        refused(DataRefusalCode.denied, 'not an app this machine runs'),
      );
      await expectLater(
        call('flutter_logs', {'appId': '127.0.0.1:5/a='}, device: 'other-box'),
        refused(DataRefusalCode.denied, 'not an app this machine runs'),
      );
      await expectLater(
        call('flutter_run', {
          'action': 'stop',
          'paneId': 'hosted-1',
        }, device: 'other-box'),
        refused(DataRefusalCode.denied, 'no run "hosted-1"'),
      );
      await expectLater(
        call('flutter_run', {'action': 'stop', 'paneId': 'mac/hosted-1'}),
        refused(DataRefusalCode.denied, 'another machine'),
      );
      expect(flutter.calls, isEmpty);
    });

    test('no appId means its one app; stop with no pane its one run', () async {
      await call('flutter_logs', {});
      expect(flutter.calls.last.$2, {'appId': '127.0.0.1:5/a='});
      await call('flutter_run', {'action': 'stop'});
      expect(flutter.calls.last.$2, {'action': 'stop', 'paneId': 'hosted-1'});
    });

    test(
      'flutter_apps lists only its own apps; status only its runs',
      () async {
        final apps = await call('flutter_apps', {}) as Map;
        expect(
          [for (final a in apps['apps'] as List) (a as Map)['id']],
          ['127.0.0.1:5/a='],
        );
        final status = await call('flutter_run', {'action': 'status'}) as Map;
        expect(status['runs'], [
          {'paneId': 'hosted-1'},
        ]);
      },
    );

    test('streams: only its own pane and app', () {
      expect(
        work.followRefusal('win-box', kRunOutputStream, 'hosted-1'),
        isNull,
      );
      expect(
        work.followRefusal('win-box', kFlutterLogsStream, '127.0.0.1:5/a='),
        isNull,
      );
      expect(
        work.followRefusal('other-box', kRunOutputStream, 'hosted-1'),
        isNotNull,
      );
      expect(
        work.followRefusal('win-box', kFlutterLogsStream, '127.0.0.1:9/mine='),
        isNotNull,
      );
      expect(
        work.followRefusal('win-box', kDeviceScreenStream, 'emu-1'),
        isNotNull,
      );
    });

    test('tunnels reach only its own apps\' VM services', () async {
      expect(
        work.vmServiceOf('win-box', '127.0.0.1:5/a='),
        Uri.parse('ws://127.0.0.1:5/a=/ws'),
      );
      expect(work.vmServiceOf('other-box', '127.0.0.1:5/a='), isNull);
      expect(work.vmServiceOf('win-box', '127.0.0.1:9/mine='), isNull);
      // Until serve gives it tunnels, every tunnel is refused in words.
      await expectLater(
        work.handle(
          const HostRunsTunnelOpen('127.0.0.1:5/a='),
          device: 'win-box',
        ),
        refused(DataRefusalCode.unavailable, 'no tunnels'),
      );
      expect(
        work.followRefusal('win-box', kTunnelBytesStream, 't1'),
        isNotNull,
      );
      work.tunnels = HostTunnels(target: work.vmServiceOf);
      // Dispatched to them, which refuse an app this peer did not start.
      await expectLater(
        work.handle(
          const HostRunsTunnelOpen('127.0.0.1:9/mine='),
          device: 'win-box',
        ),
        refused(DataRefusalCode.denied, 'not an app this machine runs'),
      );
      expect(
        work.followRefusal('win-box', kTunnelBytesStream, 't1'),
        contains('no tunnel'),
      );
    });
  });
}

typedef _Launch = ({
  EnvironmentPath project,
  String deviceId,
  String sessionId,
  List<String> arguments,
});

class _FakeFlutter implements HostRunsFlutter {
  final pubGets = <EnvironmentPath>[];
  final waited = <String>[];
  final launched = <_Launch>[];
  final calls = <(String, Map<String, dynamic>, String)>[];
  final runs = <String, FlutterCommandRun>{};

  /// Pane → the app its run attached to.
  final apps = <String, String>{};

  /// Apps on this machine nobody's peer started.
  final others = <String>[];
  int pubGetExit = 0;

  FlutterCommandRun _run(String pane, FlutterCommandKind kind) =>
      FlutterCommandRun(
        paneId: pane,
        kind: kind,
        projectDirectory: '/m',
        environmentId: 'windows',
        command: const ['flutter'],
        startedAt: DateTime.utc(2026, 12, 11),
      );

  @override
  Future<FlutterLoopOutcome> pubGet(EnvironmentPath project) async {
    pubGets.add(project);
    final run = runs['hosted-pub'] = _run(
      'hosted-pub',
      FlutterCommandKind.pubGet,
    );
    return (preflight: const FlutterPreflight.clear(), run: run);
  }

  @override
  Future<FlutterCommandRun?> whenEnded(String paneId) async {
    waited.add(paneId);
    return runs[paneId]!.copyWith(
      endedAt: DateTime.utc(2026, 12, 11, 0, 1),
      exitCode: pubGetExit,
    );
  }

  @override
  List<String> tailOf(String paneId) => const [
    'Because demo depends on nothing that exists, version solving failed.',
  ];

  @override
  FlutterCommandRun? byPane(String paneId) {
    final run = runs[paneId];
    final app = apps[paneId];
    return app == null
        ? run
        : run?.copyWith(appId: app, vmServiceUri: 'ws://$app/ws');
  }

  @override
  Future<Map<String, Object?>> launch({
    required EnvironmentPath project,
    required String deviceId,
    required String sessionId,
    required List<String> arguments,
  }) async {
    launched.add((
      project: project,
      deviceId: deviceId,
      sessionId: sessionId,
      arguments: arguments,
    ));
    final pane = 'hosted-${launched.length}';
    runs[pane] = _run(pane, FlutterCommandKind.run);
    return {
      'preflight': {'ok': true},
      'run': {'paneId': pane},
    };
  }

  @override
  Future<Object?> call(
    String tool,
    Map<String, dynamic> arguments,
    String sessionId,
  ) async {
    calls.add((tool, arguments, sessionId));
    if (tool == 'flutter_apps') {
      return {
        'apps': [
          for (final id in [...apps.values, ...others]) {'id': id},
        ],
        'howToMakeOneVisible': 'run it',
      };
    }
    if (tool == 'flutter_run' && arguments['action'] == 'status') {
      return {
        'run': {'paneId': arguments['paneId']},
      };
    }
    return {'tool': tool};
  }
}
