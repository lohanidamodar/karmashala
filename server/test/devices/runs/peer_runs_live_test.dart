import 'dart:async';
import 'dart:io';

import 'package:agent_cli/process.dart' show EnvironmentPath;
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_flutter_apps/flutter_apps.dart';
import 'package:karmashala_host/src/devices/peers/device_peer_store.dart';
import 'package:karmashala_host/src/devices/peers/peer_checkout_sync.dart';
import 'package:karmashala_host/src/devices/peers/peer_link.dart';
import 'package:karmashala_host/src/devices/runs/host_runs_work.dart';
import 'package:karmashala_host/src/devices/runs/peer_flutter_runs.dart';
import 'package:karmashala_host/src/flutter/flutter_loop.dart'
    show FlutterLoopOutcome;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../flutter/flutter_fixture.dart';
import '../peers/support/fake_peers.dart';

/// Remote runs as the app sees them (remote devices P3-F): a peer's apps
/// reach the app on their own while its runs go, and a run its server's
/// restart ended is said to have ended so.
void main() {
  const appId = '127.0.0.1:53119/AbCd=';
  Map<String, Object?> appRow(String id) => {
    'id': id,
    'label': 'demo',
    'vmServiceUri': 'ws://$id/ws',
    'discoveredBy': 'uriFile',
    'reachability': 'attached',
    'observedAt': '2026-12-11T10:00:00.000Z',
    'canHotReload': true,
  };

  Future<PeerLink> linkOver(
    DevicePeerRecord record,
    FakePeerSession session,
  ) async {
    final link = PeerLink(
      peer: record,
      connect: (_, _) async => session,
      pairing: () async => fakePairing(),
    );
    addTearDown(link.close);
    link.start();
    await link.firstOutcome;
    return link;
  }

  group('a peer\'s apps, live', () {
    late _FakeTimers timers;
    late FakePeerSession mac;
    late FakePeerSession lab;
    late PeerFlutterRuns runs;

    /// What the Mac holds now.
    var macApps = <Map<String, Object?>>[];
    var macRuns = <Map<String, Object?>>[];

    setUp(() async {
      timers = _FakeTimers();
      macApps = [];
      macRuns = [];
      mac = FakePeerSession(
        (request) => switch (request) {
          HostRunsFlutterRun() => () {
            macRuns = [
              {'paneId': 'hosted-r9', 'liveness': 'running'},
            ];
            return {
              'preflight': {'ok': true},
              'run': {'paneId': 'hosted-r9'},
            };
          }(),
          HostRunsCall(tool: 'flutter_apps') => {'apps': macApps},
          HostRunsCall(tool: 'flutter_run', arguments: {'action': 'stop'}) =>
            () {
              macRuns = [
                {
                  'paneId': 'hosted-r9',
                  'liveness': 'finished',
                  'endedAt': '2026-12-11T10:05:00.000Z',
                },
              ];
              macApps = [];
              return {'stopped': true};
            }(),
          HostRunsCall(tool: 'flutter_run') => {'runs': macRuns},
          _ => throw const DataRefused.denied('unexpected'),
        },
      );
      lab = FakePeerSession((request) => {'apps': <Object?>[]});
      final macLink = await linkOver(
        const DevicePeerRecord(id: 'mac', name: 'Studio Mac', hostId: 'h'),
        mac,
      );
      final labLink = await linkOver(
        const DevicePeerRecord(id: 'lab', name: 'Lab box', hostId: 'h2'),
        lab,
      );
      runs = PeerFlutterRuns(
        link: (id) => switch (id) {
          'mac' => macLink,
          'lab' => labLink,
          _ => null,
        },
        links: () => [macLink, labLink],
        sync: _FakeSync(),
        periodic: timers.periodic,
      );
      addTearDown(runs.close);
    });

    Future<Map<String, Object?>> start() => runs.run(
      peerId: 'mac',
      localDeviceId: 'SIM-1',
      checkoutId: 'r1',
      checkoutPath: '/src/app',
    );

    Future<void> settle() async {
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(Duration.zero);
      }
    }

    test('a run starting, its app attaching and the run stopping each tell '
        'the listener, with the app under its prefixed id', () async {
      var told = 0;
      runs.onAppsChanged = () => told++;

      await start();
      await settle();
      expect(told, 0, reason: 'no app yet: nothing moved');
      expect(runs.isPolling('mac'), isTrue);
      expect(timers.started.single.every, kPeerRunsPoll);

      // The app attaches on the Mac; the next poll finds it.
      macApps = [appRow(appId)];
      timers.started.single.fire();
      await settle();
      expect(told, 1);
      final app = runs.cachedAttachedApps().single;
      expect(app.id, 'mac/$appId');
      expect(app.label, 'demo on Studio Mac');

      // Nothing moved: nobody is told again.
      timers.started.single.fire();
      await settle();
      expect(told, 1);

      await runs.call('mac', 'flutter_run', {
        'action': 'stop',
        'paneId': 'hosted-r9',
      });
      await settle();
      expect(told, 2);
      expect(runs.cachedAttachedApps(), isEmpty);
      expect(runs.isPolling('mac'), isFalse, reason: 'no run is going');
      expect(timers.started.single.cancelled, isTrue);
    });

    test('a peer with no runs is never asked of its own accord', () async {
      runs.onAppsChanged = () {};
      await start();
      await settle();
      for (var i = 0; i < 3; i++) {
        timers.started.single.fire();
        await settle();
      }
      // The link's own hello (hostDevices.list) aside, nothing is asked.
      expect(lab.requests.whereType<HostRunsRequest<Object?>>(), isEmpty);
      expect(mac.requests.whereType<HostRunsCall>(), isNotEmpty);
      expect(runs.isPolling('lab'), isFalse);
    });

    test('nobody listening: nothing is asked beyond the run', () async {
      await start();
      await settle();
      expect(timers.started, isEmpty);
      expect(mac.requests.whereType<HostRunsCall>(), isEmpty);
    });

    test('the server\'s Flutter work tells the app, merged with its own '
        'apps', () async {
      final fixture = FlutterFixture();
      addTearDown(fixture.close);
      fixture.work.peers = runs;

      await start();
      await settle();
      macApps = [appRow(appId)];
      timers.started.single.fire();
      await settle();
      final told = fixture.told.whereType<FlutterAppsChanged>().last;
      expect(told.registry.byId('mac/$appId'), isNotNull);
      expect(
        fixture.work
            .greeting()
            .whereType<FlutterAppsChanged>()
            .single
            .registry
            .byId('mac/$appId'),
        isNotNull,
        reason: 'a window that connects now sees it too',
      );

      await runs.call('mac', 'flutter_run', {
        'action': 'stop',
        'paneId': 'hosted-r9',
      });
      await settle();
      expect(
        fixture.told.whereType<FlutterAppsChanged>().last.registry.byId(
          'mac/$appId',
        ),
        isNull,
      );
    });
  });

  group('a Mac host restart', () {
    late Directory data;
    late _FakeHostFlutter flutter;
    late ServerHostRunsWork host;
    late PeerFlutterRuns runs;
    late PeerLink macLink;

    setUp(() async {
      data = Directory.systemTemp.createTempSync('host_restart_');
      addTearDown(() => data.deleteSync(recursive: true));
      final mirror = hostMirrorPath(data.path, 'win-box', 'r1');
      File(p.join(mirror, '.dart_tool', 'package_config.json'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('{}');
      flutter = _FakeHostFlutter();
      host = ServerHostRunsWork(dataDirectory: data.path, flutter: flutter);
      // The Mac's server, as Windows reaches it: whichever host is current.
      final session = FakePeerSession(
        (request) =>
            host.handle(request as HostRunsRequest<Object?>, device: 'win-box'),
      );
      final link = macLink = await linkOver(
        const DevicePeerRecord(id: 'mac', name: 'Studio Mac', hostId: 'h'),
        session,
      );
      runs = PeerFlutterRuns(
        link: (id) => id == 'mac' ? link : null,
        links: () => [link],
        sync: _FakeSync(),
        periodic: _FakeTimers().periodic,
      );
      addTearDown(runs.close);
    });

    test('the runs do not survive it, so nothing is kept: a new host over the '
        'same data folder knows none of them', () async {
      await runs.run(
        peerId: 'mac',
        localDeviceId: 'SIM-1',
        checkoutId: 'r1',
        checkoutPath: '/src/app',
      );
      expect(host.panesOf('win-box'), ['hosted-1']);

      // The Mac's server restarts: its sessions come back ended, and its
      // loop starts empty.
      host = ServerHostRunsWork(
        dataDirectory: data.path,
        flutter: _FakeHostFlutter(),
      );
      expect(host.panesOf('win-box'), isEmpty);
      expect(
        Directory(p.join(data.path, 'host-runs')).existsSync(),
        isFalse,
        reason: 'no owner record is written',
      );
    });

    test(
      'Windows says the run ended when the Mac\'s server restarted',
      () async {
        await runs.run(
          peerId: 'mac',
          localDeviceId: 'SIM-1',
          checkoutId: 'r1',
          checkoutPath: '/src/app',
        );
        host = ServerHostRunsWork(
          dataDirectory: data.path,
          flutter: _FakeHostFlutter(),
        );

        for (final action in ['status', 'stop']) {
          await expectLater(
            runs.call('mac', 'flutter_run', {
              'action': action,
              'paneId': 'hosted-1',
            }),
            throwsA(
              isA<DataRefused>().having(
                (e) => e.message,
                'message',
                allOf(
                  contains('mac/hosted-1'),
                  contains('Studio Mac ended when its server restarted'),
                ),
              ),
            ),
          );
        }

        // A pane it never started stays the Mac's own refusal.
        await expectLater(
          runs.call('mac', 'flutter_run', {
            'action': 'stop',
            'paneId': 'hosted-7',
          }),
          throwsA(
            isA<DataRefused>().having(
              (e) => e.message,
              'message',
              contains('no run "hosted-7"'),
            ),
          ),
        );
      },
    );

    test('a poll that finds the run gone says so once in the app '
        'listing', () async {
      final timers = _FakeTimers();
      // Rebuilt over the same link, with a clock to drive.
      final link = macLink;
      runs = PeerFlutterRuns(
        link: (id) => id == 'mac' ? link : null,
        links: () => [link],
        sync: _FakeSync(),
        periodic: timers.periodic,
      )..onAppsChanged = () {};
      addTearDown(runs.close);
      await runs.run(
        peerId: 'mac',
        localDeviceId: 'SIM-1',
        checkoutId: 'r1',
        checkoutPath: '/src/app',
      );
      await Future<void>.delayed(Duration.zero);
      expect(runs.isPolling('mac'), isTrue);

      host = ServerHostRunsWork(
        dataDirectory: data.path,
        flutter: _FakeHostFlutter(),
      );
      timers.started.single.fire();
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(runs.isPolling('mac'), isFalse);

      final listed = await runs.apps();
      expect(listed.single.note, contains('ended when its server restarted'));
      expect((await runs.apps()).single.note, isNull, reason: 'said once');
    });
  });
}

class _FakeTimer implements Timer {
  _FakeTimer(this.every, this._tick);

  final Duration every;
  final void Function(Timer timer) _tick;
  bool cancelled = false;
  int fired = 0;

  void fire() {
    if (cancelled) return;
    fired++;
    _tick(this);
  }

  @override
  void cancel() => cancelled = true;

  @override
  bool get isActive => !cancelled;

  @override
  int get tick => fired;
}

class _FakeTimers {
  final started = <_FakeTimer>[];

  Timer periodic(Duration every, void Function(Timer timer) tick) {
    final timer = _FakeTimer(every, tick);
    started.add(timer);
    return timer;
  }
}

class _FakeSync implements PeerCheckoutSync {
  @override
  Future<HostMirror> sync({
    required String peerId,
    required String checkoutPath,
    required String project,
  }) async => HostMirror(path: '/m/$project', head: 'abc');
}

/// The Mac's loop and tools: a launch is pane `hosted-<n>`; status names
/// only the panes this loop started.
class _FakeHostFlutter implements HostRunsFlutter {
  final runs = <String, FlutterCommandRun>{};

  @override
  Future<FlutterLoopOutcome> pubGet(EnvironmentPath project) =>
      throw UnimplementedError('the mirror is resolved');

  @override
  Future<FlutterCommandRun?> whenEnded(String paneId) async => runs[paneId];

  @override
  List<String> tailOf(String paneId) => const [];

  @override
  FlutterCommandRun? byPane(String paneId) => runs[paneId];

  @override
  Future<Map<String, Object?>> launch({
    required EnvironmentPath project,
    required String deviceId,
    required String sessionId,
    required List<String> arguments,
  }) async {
    final pane = 'hosted-${runs.length + 1}';
    runs[pane] = FlutterCommandRun(
      paneId: pane,
      kind: FlutterCommandKind.run,
      projectDirectory: project.path,
      environmentId: project.environmentId,
      command: const ['flutter', 'run'],
      startedAt: DateTime.utc(2026, 12, 11),
    );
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
    if (tool == 'flutter_apps') return {'apps': <Object?>[]};
    if (tool == 'flutter_run' && arguments['action'] == 'status') {
      final run = runs[arguments['paneId']];
      return run == null
          ? {'runs': <Object?>[]}
          : {
              'run': {...run.toJson(), 'liveness': 'running'},
            };
    }
    return {'tool': tool};
  }
}
