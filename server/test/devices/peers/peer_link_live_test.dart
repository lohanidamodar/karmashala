/// A [PeerLink] over the real thing: the peer's companion as `serve` builds
/// it, its host server behind the sealed channel, dialled with the desktop
/// client's dialer over the LAN listener on 127.0.0.1, `hello`, then
/// `hostDevices.*` as data requests answered by the peer's
/// [HostDevicesWork]. No network beyond loopback.
///
/// The pairing also holds `desktop_client`: the attach tier for a
/// `device_host`-only grant is the serving side's, landing separately. The
/// link asks nothing of the tier, so it is the same path either way.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:karmashala_companion_server/karmashala_companion_server.dart';
import 'package:karmashala_companion_server/store.dart' show hostDeviceIdFor;
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_host/data.dart' show DataService;
import 'package:karmashala_host/karmashala_host.dart';
import 'package:karmashala_host/src/data/data_streams.dart';
import 'package:karmashala_host/src/data/runs_work.dart';
import 'package:karmashala_host/src/devices/peers/device_peer_store.dart';
import 'package:karmashala_host/src/devices/peers/peer_link.dart';
import 'package:karmashala_remote/client.dart';
import 'package:karmashala_remote/remote.dart' hide kProtocolVersion;
import 'package:karmashala_store/database.dart';
import 'package:karmashala_store/devices.dart';
import 'package:test/test.dart';

import 'support/fake_peers.dart';

class _MacDevices implements HostDevicesWork {
  final asked = <(String, String?)>[];

  @override
  Future<Object?> handle(
    HostDevicesRequest<Object?> request, {
    String? device,
  }) async {
    switch (request) {
      case HostDeviceTouch():
        asked.add(('touch', device));
        return const DataAck();
      case HostDevicesList():
        asked.add(('list', device));
        return macInventory();
      case HostDeviceCall(:final tool, :final arguments):
        asked.add((tool, device));
        if (arguments['serial'] == 'gone') {
          throw const DataRefused.notFound('No device "gone" is connected.');
        }
        return {
          '_mcpContent': [
            {'type': 'text', 'text': '$tool ${arguments['serial']}'},
            {'type': 'image', 'data': 'iVBORw0KGgo=', 'mimeType': 'image/png'},
          ],
        };
    }
  }
}

/// The Mac's live screens: one format item, then whatever the test adds.
class _MacScreens implements DataStreamSource {
  static const format = {
    't': 'format',
    'codec': 'h264',
    'width': 480,
    'height': 1024,
  };

  final keys = <String>[];
  final opened = Completer<void>();
  StreamController<Object?>? live;

  @override
  DataStreamFeed open(String key) {
    keys.add(key);
    final stream = live = StreamController<Object?>();
    if (!opened.isCompleted) opened.complete();
    return DataStreamFeed(const [format], stream.stream);
  }
}

void main() {
  final deviceId = DeviceId.parse('e' * 32);
  final deviceKey = Uint8List.fromList(List.generate(32, (i) => i + 9));

  late AppDatabase database;
  late SessionRegistry registry;
  late HostServer server;
  late DaemonCompanion companion;
  late StreamController<LifecycleEvent> events;
  late _MacDevices macDevices;
  late _MacScreens macScreens;

  setUp(() async {
    database = AppDatabase.memory();
    registry = SessionRegistry(launcher: FakePtyLauncher());
    events = StreamController<LifecycleEvent>.broadcast();
    macDevices = _MacDevices();
    macScreens = _MacScreens();
    server = HostServer(registry: registry, ptyLibrary: 'libc.so.6')
      ..data = (DataService(database)
        ..hostDevicesWork = macDevices
        ..streamSources[kDeviceScreenStream] = macScreens);
    companion = DaemonCompanion(
      database: database,
      registry: registry,
      hostName: 'studio-mac',
      lanPort: 0,
      config: const CompanionConfig(enabled: true),
      localRelayEnabled: false,
      transcriptPollInterval: Duration.zero,
    );
    companion.onHostLink = (link) {
      final connection = SealedHostConnection(link);
      unawaited(server.serveConnection(connection, trust: connection.trust));
    };
    await companion.start(sessionEvents: events.stream);
  });

  tearDown(() async {
    await companion.close();
    await events.close();
    await registry.shutdown();
    database.close();
  });

  Future<DevicePeerStore> paired(List<Capability> grants) async {
    PairedDeviceDao(database).insert(
      PairedDevice(
        id: deviceId.value,
        name: 'windows-pc',
        deviceKey: deviceKey,
        capabilities: CapabilitySet.of(grants),
        generation: 0,
        createdAt: DateTime.utc(2026, 12, 11),
        relayUrl: kLocalRelayMarker,
      ),
    );
    await companion.service!.reconcileDevices();
    final store = tempPeerStore();
    await store.add(
      CompanionPairing(
        hostId: hostDeviceIdFor(database),
        deviceId: deviceId,
        deviceKey: deviceKey,
        capabilities: CapabilitySet.of(grants),
        relay: Uri.parse('https://invalid.local'),
        generation: 0,
        hostName: 'studio-mac',
        directEndpoint: '127.0.0.1:${companion.service!.lanPortBound}',
      ),
      name: 'studio-mac',
    );
    return store;
  }

  PeerLink link(DevicePeerStore store) {
    final peer = store.peers.single;
    final link = PeerLink(
      peer: peer,
      connect: dialPeerWith(DesktopServerDialer(store: store)),
      pairing: () => store.pairingOf(peer),
    );
    addTearDown(link.close);
    return link..start();
  }

  test('dials, lists the peer\'s devices and forwards a call; the answer '
      'and its image come back unchanged', () async {
    final store = await paired([
      Capability.desktopClient,
      Capability.deviceHost,
    ]);
    final peer = link(store);
    await peer.firstOutcome.timeout(const Duration(seconds: 20));
    expect(
      peer.state.state,
      DevicePeerState.connected,
      reason: '${peer.state.detail}',
    );
    expect(peer.state.route, 'lan');

    final inventory = await peer.list();
    expect(inventory.host.os, 'macos');
    expect(
      (inventory.listing['simulators']! as List).single,
      containsPair('udid', '6F3A-UDID'),
    );

    final answer = await peer.call('device_screenshot', {'serial': 'X'});
    expect(answer, {
      '_mcpContent': [
        {'type': 'text', 'text': 'device_screenshot X'},
        {'type': 'image', 'data': 'iVBORw0KGgo=', 'mimeType': 'image/png'},
      ],
    });
    // The serving side heard it from the paired device, not the local socket.
    expect(macDevices.asked.last, ('device_screenshot', deviceId.value));

    await expectLater(
      peer.call('device_tap', {'serial': 'gone'}),
      throwsA(
        isA<DataRefused>().having(
          (e) => e.code,
          'code',
          DataRefusalCode.notFound,
        ),
      ),
    );

    // The dial moved the generation on in the peer store.
    final saved = await store.pairingOf(store.peers.single);
    expect(saved!.generation, greaterThan(0));
  });

  test('a device_host pairing follows a live screen there: its items come '
      'back unchanged, and the end in the peer\'s words', () async {
    final store = await paired([Capability.deviceHost]);
    final peer = link(store);
    await peer.firstOutcome.timeout(const Duration(seconds: 20));
    expect(
      peer.state.state,
      DevicePeerState.connected,
      reason: '${peer.state.detail}',
    );

    final items = <Object?>[];
    final ended = Completer<String>();
    final subscription = peer
        .openStream(kDeviceScreenStream, 'emulator-5554')
        .listen((batch) {
          items.addAll(batch.items);
          if (batch.ended != null) ended.complete(batch.ended);
        });
    addTearDown(subscription.cancel);
    final frame = DeviceScreenFrame(
      bytes: Uint8List.fromList([0, 0, 0, 1, 0x65, 9]),
      keyframe: true,
      ptsUs: 42,
    ).toJson();
    await macScreens.opened.future.timeout(const Duration(seconds: 10));
    expect(macScreens.keys, ['emulator-5554']);
    macScreens.live!
      ..add(frame)
      ..addError(const DataStreamEnded('the emulator stopped'));
    unawaited(macScreens.live!.close());
    expect(
      await ended.future.timeout(const Duration(seconds: 10)),
      'the emulator stopped',
    );
    expect(items, [_MacScreens.format, frame]);
  });

  test('a pairing the peer does not know is never connected', () async {
    final store = await paired([Capability.desktopClient]);
    PairedDeviceDao(database).delete(deviceId.value);
    await companion.service!.reconcileDevices();
    final peer = link(store);
    await peer.firstOutcome.timeout(const Duration(seconds: 20));
    expect(peer.state.state, isNot(DevicePeerState.connected));
  });
}
