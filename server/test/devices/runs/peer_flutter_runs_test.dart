import 'dart:async';
import 'dart:typed_data';

import 'package:agent_cli/process.dart' show EnvironmentPath;
import 'package:karmashala_automations/store.dart' show CheckoutRows;
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_flutter_apps/flutter_apps.dart';
import 'package:karmashala_host/src/data/data_streams.dart';
import 'package:karmashala_host/src/devices/peers/device_peer_store.dart';
import 'package:karmashala_host/src/devices/peers/peer_checkout_sync.dart';
import 'package:karmashala_host/src/devices/peers/peer_link.dart';
import 'package:karmashala_host/src/devices/runs/peer_flutter_runs.dart';
import 'package:karmashala_host/src/devices/runs/run_streams.dart';
import 'package:karmashala_host/src/mcp/tools/flutter_tool_set.dart';
import 'package:test/test.dart';

import '../../flutter/flutter_fixture.dart';
import '../peers/support/fake_peers.dart';

/// Windows' side of a run on a paired Mac (remote devices P3): a run on a
/// `mac/` device syncs the checkout and forwards with the Mac's own id and
/// Windows' resolved flags; the Mac's answers come back with ids prefixed.
void main() {
  const record = DevicePeerRecord(id: 'mac', name: 'Studio Mac', hostId: 'h');
  const appId = '127.0.0.1:53119/AbCd=';
  late FakePeerSession session;
  late PeerLink link;
  late _FakeSync sync;
  late PeerFlutterRuns runs;
  late StreamController<DataStreamItems> upstream;

  Map<String, Object?> runAnswer(String device) => {
    'preflight': {'ok': true},
    'run': {
      'paneId': 'hosted-r9',
      'kind': 'run',
      'deviceId': device,
      'appId': appId,
      'vmServiceUri': 'ws://$appId/ws',
    },
    'summary':
        'flutter run is running on the Karmashala server in session '
        'hosted-r9. Ask again with action "status" and paneId "hosted-r9".',
  };

  setUp(() async {
    upstream = StreamController<DataStreamItems>();
    session = FakePeerSession(
      (request) => switch (request) {
        HostRunsFlutterRun(:final deviceId) => runAnswer(deviceId),
        HostRunsCall(tool: 'flutter_apps') => {
          'summary': '1 Flutter app this machine runs for yours.',
          'apps': [
            {
              'id': appId,
              'label': 'demo',
              'vmServiceUri': 'ws://$appId/ws',
              'discoveredBy': 'uriFile',
              'reachability': 'attached',
              'observedAt': '2026-12-11T10:00:00.000Z',
              'widgetLocations': 'tracked',
              'canHotReload': true,
            },
          ],
        },
        HostRunsCall(:final tool, :final arguments) => {
          'tool': tool,
          ...arguments,
        },
        _ => throw const DataRefused.denied('unexpected'),
      },
      stream: (_, _) => upstream.stream,
    );
    link = PeerLink(
      peer: record,
      connect: (_, _) async => session,
      pairing: () async => fakePairing(),
    );
    addTearDown(link.close);
    link.start();
    await link.firstOutcome;
    sync = _FakeSync();
    runs = PeerFlutterRuns(
      link: (id) => id == 'mac' ? link : null,
      links: () => [link],
      sync: sync,
    );
  });

  group('through flutter_run', () {
    late FlutterFixture fixture;

    setUp(() => fixture = FlutterFixture());
    tearDown(() => fixture.close());

    FlutterToolSet tools() => FlutterToolSet(
      apps: fixture.work.apps,
      loop: fixture.work.loop,
      rows: CheckoutRows(fixture.database),
      configurations: fixture.work.configurations,
      peers: runs,
    );

    test('a run on mac/<udid> syncs, then forwards the Mac\'s own id with '
        'Windows\' resolved flags', () async {
      fixture.work.configurations.save(
        const FlutterRunConfiguration(
          id: '',
          projectId: 'p1',
          name: 'Dev',
          projectDirectory: 'mobile',
          flavor: 'dev',
          target: 'lib/main_dev.dart',
        ),
      );
      final answer =
          await tools().call('flutter_run', {
                'action': 'run',
                'checkoutId': 'r1',
                'configuration': 'Dev',
                'deviceId': 'mac/6F3A-UDID',
                'arguments': ['--verbose'],
              }, 's1')
              as Map<String, Object?>;

      expect(sync.calls, [('mac', '/home/me/app', 'r1')]);
      final sent = session.requests.whereType<HostRunsFlutterRun>().single;
      expect(sent.deviceId, '6F3A-UDID');
      expect(sent.project, 'r1');
      expect(sent.directory, 'mobile');
      expect(sent.arguments, containsAllInOrder(['--flavor', 'dev']));
      expect(sent.arguments, contains('--verbose'));
      expect(
        fixture.pty.started,
        isEmpty,
        reason: 'nothing runs on this machine',
      );

      final run = answer['run']! as Map;
      expect(run['paneId'], 'mac/hosted-r9');
      expect(run['appId'], 'mac/$appId');
      expect(run['deviceId'], 'mac/6F3A-UDID');
      expect(run['vmServiceUri'], 'ws://$appId/ws', reason: 'not an id');
      expect(answer['summary'], contains('paneId "mac/hosted-r9"'));
      expect(answer['host'], 'mac');
      expect(answer['hostName'], 'Studio Mac');
      expect(answer['configuration'], 'Dev');
    });

    test('no sync wired refuses in words, and nothing is asked of the '
        'Mac', () async {
      runs.sync = null;
      await expectLater(
        tools().call('flutter_run', {
          'action': 'run',
          'checkoutId': 'r1',
          'deviceId': 'mac/6F3A-UDID',
        }, 's1'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('cannot copy a checkout'),
          ),
        ),
      );
      expect(session.requests.whereType<HostRunsRequest<Object?>>(), isEmpty);
    });

    test('an unpaired machine is named', () async {
      await expectLater(
        tools().call('flutter_run', {
          'action': 'run',
          'checkoutId': 'r1',
          'deviceId': 'pc/emulator-5554',
        }, 's1'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('no machine "pc"'),
          ),
        ),
      );
      expect(sync.calls, isEmpty);
    });

    test('reload on mac/<appId with a slash> forwards <appId with a '
        'slash>', () async {
      final answer = await tools().call('flutter_reload', {
        'appId': 'mac/$appId',
        'fullRestart': true,
      }, 's1');
      final sent = session.requests.whereType<HostRunsCall>().single;
      expect(sent.tool, 'flutter_reload');
      expect(sent.arguments, {'appId': appId, 'fullRestart': true});
      expect((answer! as Map)['appId'], 'mac/$appId');
    });

    test('a local app id, slash and all, stays on this machine', () async {
      await expectLater(
        tools().call('flutter_reload', {'appId': appId}, 's1'),
        throwsA(anything),
      );
      expect(session.requests.whereType<HostRunsRequest<Object?>>(), isEmpty);
    });

    test('stop and status on mac/<pane> forward the Mac\'s pane', () async {
      await tools().call('flutter_run', {
        'action': 'stop',
        'paneId': 'mac/hosted-r9',
      }, 's1');
      final sent = session.requests.whereType<HostRunsCall>().single;
      expect(sent.tool, 'flutter_run');
      expect(sent.arguments, {'action': 'stop', 'paneId': 'hosted-r9'});
    });

    test('the app\'s Run button, reload and apps on the data API', () async {
      fixture.work.peers = runs;
      final said = await fixture.work.handle(
        const FlutterRunStart('r1', deviceId: 'mac/6F3A-UDID'),
      );
      expect(said, contains('in session mac/hosted-r9'));
      expect(sync.calls.single.$1, 'mac');
      expect(
        session.requests.whereType<HostRunsFlutterRun>().single.deviceId,
        '6F3A-UDID',
      );

      await fixture.work.handle(FlutterReload('mac/$appId', full: true));
      // The Flutter work now also reads the Mac's runs and apps on its own.
      expect(
        session.requests
            .whereType<HostRunsCall>()
            .lastWhere((call) => call.tool == 'flutter_reload')
            .arguments,
        {'appId': appId, 'fullRestart': true},
      );

      final registry =
          await fixture.work.handle(const FlutterApps()) as FlutterAppRegistry;
      expect(registry.byId('mac/$appId'), isNotNull);
    });

    test('flutter_apps merges the Mac\'s apps under prefixed ids', () async {
      final answer =
          await tools().call('flutter_apps', const {}, 's1')
              as Map<String, Object?>;
      final apps = answer['apps']! as List;
      final remote = apps.cast<Map>().singleWhere((a) => a['host'] == 'mac');
      expect(remote['id'], 'mac/$appId');
      expect(remote['hostName'], 'Studio Mac');
    });
  });

  test('the app\'s flutter.apps lists them as attached apps', () async {
    final apps = await runs.attachedApps();
    expect(apps.single.id, 'mac/$appId');
    expect(apps.single.isAttached, isTrue);
    expect(apps.single.canHotReload, isTrue);
    expect(apps.single.label, 'demo on Studio Mac');
  });

  test('a peer that is down is a note in the listing, not an error', () async {
    session.drop();
    await Future<void>.delayed(Duration.zero);
    final listed = await runs.apps();
    expect(listed.single.rows, isEmpty);
    expect(listed.single.note, contains('Studio Mac'));
  });

  test('a relative project folder inside the checkout', () {
    EnvironmentPath at(String path) =>
        EnvironmentPath(environmentId: 'windows', path: path);
    expect(
      relativeProjectDirectory(
        at('C:\\src\\app'),
        at('C:\\src\\app\\mobile\\'),
      ),
      'mobile',
    );
    expect(
      relativeProjectDirectory(at('/home/me/app'), at('/home/me/app/a/b')),
      'a/b',
    );
    expect(
      relativeProjectDirectory(at('/home/me/app'), at('/home/me/app')),
      isNull,
    );
    expect(
      () => relativeProjectDirectory(at('/home/me/app'), at('/home/me/apps')),
      throwsA(isA<DataRefused>()),
    );
  });

  group('streams', () {
    test('flutter.logs for mac/<appId> relays the Mac\'s own stream of '
        '<appId>; a local id stays local', () async {
      final local = _Local();
      final source = PeerRelayedSource(
        local: local,
        source: kFlutterLogsStream,
        peer: (id) => id == 'mac' ? link : null,
      );
      final items = <Object?>[];
      String? ended;
      source
          .open('mac/$appId')
          .live
          .listen(items.add, onError: (Object e) => ended = '$e');
      await Future<void>.delayed(Duration.zero);
      expect(session.opened, [(kFlutterLogsStream, appId)]);
      upstream.add(
        const DataStreamItems(1, [
          {'message': 'hello'},
        ]),
      );
      upstream.add(const DataStreamItems(1, [], ended: 'the app stopped'));
      await Future<void>.delayed(Duration.zero);
      expect(items, [
        {'message': 'hello'},
      ]);
      expect(ended, 'Studio Mac: the app stopped');

      source.open(appId);
      expect(local.keys, [appId]);
    });

    test('run.output for mac/<pane> relays; a local pane reads its '
        'bytes', () async {
      final source = RunOutputSource(
        outputOf: (pane) => pane == 'hosted-1'
            ? (
                recent: Uint8List.fromList([104, 105]),
                live: Stream.value(Uint8List.fromList([33])),
              )
            : null,
        peer: (id) => id == 'mac' ? link : null,
      );
      final here = source.open('hosted-1');
      expect(here.backlog, [
        {'b': 'aGk='},
      ]);
      expect(await here.live.toList(), [
        {'b': 'IQ=='},
      ]);
      expect(() => source.open('hosted-2'), throwsA(isA<DataRefused>()));

      source.open('mac/hosted-r9').live.listen((_) {}, onError: (_) {});
      await Future<void>.delayed(Duration.zero);
      expect(session.opened, [(kRunOutputStream, 'hosted-r9')]);
    });
  });
}

class _FakeSync implements PeerCheckoutSync {
  final calls = <(String, String, String)>[];

  @override
  Future<HostMirror> sync({
    required String peerId,
    required String checkoutPath,
    required String project,
  }) async {
    calls.add((peerId, checkoutPath, project));
    return HostMirror(path: '/Users/me/mirrors/$project', head: 'abc');
  }
}

class _Local implements DataStreamSource {
  final keys = <String>[];

  @override
  DataStreamFeed open(String key) {
    keys.add(key);
    return const DataStreamFeed([], Stream.empty());
  }
}
