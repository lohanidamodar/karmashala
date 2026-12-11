import 'dart:async';

import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_host/src/devices/peers/device_peer_store.dart';
import 'package:karmashala_host/src/devices/peers/device_peers.dart';
import 'package:karmashala_host/src/devices/peers/peer_link.dart';
import 'package:karmashala_host_protocol/host_access.dart';
import 'package:karmashala_host_protocol/protocol.dart' show ProtocolErrorCode;
import 'package:karmashala_remote/client.dart';
import 'package:karmashala_remote/remote.dart' show Capability;
import 'package:test/test.dart';

import 'support/fake_peers.dart';

const _fast = [Duration(milliseconds: 10), Duration(milliseconds: 20)];
const _peer = DevicePeerRecord(id: 'mac', name: 'Studio Mac', hostId: 'h');

PeerLink _link(PeerConnector connect, {DateTime Function()? now}) {
  final link = PeerLink(
    peer: _peer,
    connect: connect,
    pairing: () async => fakePairing(),
    redialDelays: _fast,
    needsUpdateRedial: const Duration(hours: 1),
    now: now,
  );
  addTearDown(link.close);
  return link;
}

Future<void> _until(bool Function() done) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) fail('timed out');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  test(
    'a peer that never answers is refused in words, not waited on',
    () async {
      final session = FakePeerSession((_) => Completer<Object?>().future);
      final link = PeerLink(
        peer: _peer,
        connect: (_, _) async => session,
        pairing: () async => fakePairing(),
        redialDelays: _fast,
        needsUpdateRedial: const Duration(hours: 1),
        requestTimeout: (_) => const Duration(milliseconds: 50),
      )..start();
      addTearDown(link.close);
      await _until(() => link.isConnected);
      await expectLater(
        link.call('device_tap', {'serial': 'emulator-5554'}),
        throwsA(
          isA<DataRefused>().having(
            (e) => e.message,
            'message',
            contains('Studio Mac did not answer hostDevices.call'),
          ),
        ),
      );
      expect(
        peerRequestTimeout(
          const HostRunsFlutterRun(project: 'p', deviceId: 'd'),
        ),
        const Duration(minutes: 15),
      );
      expect(
        peerRequestTimeout(const HostDevicesList()),
        const Duration(seconds: 30),
      );
    },
  );

  test(
    'connected: the route is said, and a listing is reused for 5 s',
    () async {
      final session = FakePeerSession(echoPeer(macInventory()), route: 'relay');
      var now = DateTime.utc(2026, 12, 11, 9);
      final link = _link((_, _) async => session, now: () => now)..start();
      await link.firstOutcome;
      expect(link.state.state, DevicePeerState.connected);
      expect(link.state.route, 'relay');

      await _until(() => link.state.host != null);
      expect(link.state.host!.os, 'macos');
      final asked = session.requests.length;
      await link.list();
      expect(session.requests.length, asked, reason: 'served from the cache');
      now = now.add(const Duration(seconds: 6));
      await link.list();
      expect(session.requests.length, asked + 1);

      final answer = await link.call('device_tap', {'serial': 'X', 'x': 1});
      expect(answer, {
        'tool': 'device_tap',
        'arguments': {'serial': 'X', 'x': 1},
      });
    },
  );

  test('a link held for a resume is offline, and a call is refused at once '
      'rather than left waiting; resumed, it is connected again', () async {
    final session = FakePeerSession(echoPeer(macInventory()));
    final link = _link((_, _) async => session)..start();
    await link.firstOutcome;
    expect(link.state.state, DevicePeerState.connected);

    session.hold(true);
    expect(link.state.state, DevicePeerState.offline);
    expect(link.state.detail, contains('dropped; resuming it'));
    final asked = session.requests.length;
    await expectLater(
      link.call('device_tap', {'serial': 'X'}),
      throwsA(isA<PeerUnavailable>()),
    );
    expect(session.requests.length, asked, reason: 'nothing was sent');

    session.hold(false);
    expect(link.state.state, DevicePeerState.connected);
    expect(link.state.route, 'lan');
    await link.call('device_tap', {'serial': 'X'});
    expect(session.requests.length, asked + 1);
  });

  test('a refused pairing is refused, and never dialled again', () async {
    var dials = 0;
    final link = _link((_, _) async {
      dials++;
      throw const DesktopConnectException('not paired', refused: true);
    })..start();
    await link.firstOutcome;
    expect(link.state.state, DevicePeerState.refused);
    expect(link.state.detail, contains('device_host'));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(dials, 1);
  });

  test('a server of another protocol needs an update', () async {
    final link = _link((_, _) async {
      throw const HostLinkException(
        'The host speaks protocol 30; this app speaks 31.',
        code: ProtocolErrorCode.protocolMismatch,
      );
    })..start();
    await link.firstOutcome;
    expect(link.state.state, DevicePeerState.needsUpdate);
    expect(link.state.detail, contains('protocol 30'));
  });

  test('offline is retried with backoff until it answers, and a dropped '
      'link is dialled again', () async {
    var dials = 0;
    final sessions = <FakePeerSession>[];
    final link = _link((_, _) async {
      dials++;
      if (dials < 3) throw const DesktopConnectException('nothing answered');
      final session = FakePeerSession(echoPeer(macInventory()));
      sessions.add(session);
      return session;
    })..start();
    await link.firstOutcome;
    expect(link.state.state, DevicePeerState.offline);
    expect(link.state.detail, contains('nothing answered'));
    await _until(() => link.isConnected);
    expect(dials, 3);

    sessions.single.drop();
    await _until(() => !link.isConnected);
    await expectLater(
      link.call('device_tap', {}),
      throwsA(isA<PeerUnavailable>()),
    );
    await _until(() => link.isConnected);
    expect(dials, 4);
  });

  group('devicePeers.*', () {
    test('add pairs, saves and dials; list says how it stands; remove '
        'closes the link and forgets it', () async {
      final store = tempPeerStore();
      final session = FakePeerSession(echoPeer(macInventory()));
      final peers = DevicePeers(
        store: store,
        connect: (_, _) async => session,
        pair: ({required code, address}) async => fakePairing(),
      )..start();
      addTearDown(peers.close);

      final added =
          await peers.handle(const DevicePeerAdd(code: 'CODE')) as DevicePeer;
      expect(added.id, 'studio-mac');
      expect(added.name, 'Studio-Mac.local');
      expect(added.state, DevicePeerState.connected);
      expect(store.peers.single.id, 'studio-mac');

      final listed =
          await peers.handle(const DevicePeersList()) as List<DevicePeer>;
      expect(listed.single.state, DevicePeerState.connected);

      await peers.handle(const DevicePeerRemove('studio-mac'));
      expect(store.peers, isEmpty);
      expect(peers.link('studio-mac'), isNull);
      await session.done.timeout(const Duration(seconds: 1));
      await expectLater(
        peers.handle(const DevicePeerRemove('studio-mac')),
        throwsA(isA<DataRefused>()),
      );
    });

    test('a name given at add wins over the host name', () async {
      final peers = DevicePeers(
        store: tempPeerStore(),
        connect: (_, _) async => FakePeerSession(echoPeer(macInventory())),
        pair: ({required code, address}) async => fakePairing(),
      );
      addTearDown(peers.close);
      final added =
          await peers.handle(const DevicePeerAdd(code: 'C', label: 'mac'))
              as DevicePeer;
      expect((added.id, added.name), ('mac', 'mac'));
    });

    test(
      'a code without device_host is refused, and nothing is saved',
      () async {
        final store = tempPeerStore();
        final peers = DevicePeers(
          store: store,
          connect: (_, _) async => throw StateError('never dialled'),
          pair: ({required code, address}) async =>
              fakePairing(grants: const [Capability.desktopClient]),
        );
        addTearDown(peers.close);
        await expectLater(
          peers.handle(const DevicePeerAdd(code: 'C')),
          throwsA(
            isA<DataRefused>().having(
              (e) => e.message,
              'message',
              contains('--grants device_host'),
            ),
          ),
        );
        expect(store.peers, isEmpty);
      },
    );

    test('a code that does not pair is refused in its own words', () async {
      final peers = DevicePeers(
        store: tempPeerStore(),
        connect: (_, _) async => throw StateError('never dialled'),
      );
      addTearDown(peers.close);
      await expectLater(
        peers.handle(const DevicePeerAdd(code: 'not a code')),
        throwsA(
          isA<DataRefused>().having(
            (e) => e.message,
            'message',
            contains('--grants device_host'),
          ),
        ),
      );
    });

    test('stored peers are dialled at start', () async {
      final store = tempPeerStore();
      await store.add(fakePairing(), name: 'mac');
      final dialled = Completer<String>();
      final peers = DevicePeers(
        store: store,
        connect: (peer, pairing) async {
          dialled.complete('${peer.id} ${pairing.hostId.value}');
          return FakePeerSession(echoPeer(macInventory()));
        },
      )..start();
      addTearDown(peers.close);
      expect(await dialled.future, 'mac ${'1' * 32}');
    });
  });
}
