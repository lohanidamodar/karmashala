/// A phone whose network changed under it: its old socket is dead, but the
/// relay has not noticed, so the rendezvous still holds two sockets and a
/// third is refused. The client must move on to a fresh generation, where the
/// server already waits, rather than ask at the taken one until the relay
/// finds out. End to end over an in-process relay on 127.0.0.1.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:karmashala_companion_server/karmashala_companion_server.dart';
import 'package:karmashala_relay/karmashala_relay.dart';
import 'package:karmashala_remote/client.dart';
import 'package:karmashala_remote/pairing.dart';
import 'package:karmashala_remote/remote.dart';
import 'package:karmashala_store/database.dart';
import 'package:karmashala_store/devices.dart';
import 'package:test/test.dart';

import 'fake_bindings.dart';
import 'transport_harness.dart';

final _hostId = DeviceId.parse('11111111222222223333333344444444');
final _deviceId = DeviceId.parse('aaaaaaaabbbbbbbbccccccccdddddddd');
final _secret = Uint8List.fromList(List<int>.generate(32, (i) => 0x71 + i));

void main() {
  late AppDatabase db;
  late RelayServer relay;
  late Uri relayUri;
  late _FreezingProxy phoneNetwork;
  late Uint8List key;
  late CompanionStore store;
  late DesktopServerDialer dialer;
  final logs = <String>[];

  setUp(() async {
    logs.clear();
    addTearDown(() => printOnFailure('log:\n${logs.join('\n')}'));
    db = AppDatabase.memory();
    addTearDown(db.close);
    final dao = PairedDeviceDao(db);
    relay = await RelayServer.bind(address: '127.0.0.1', port: 0);
    addTearDown(relay.close);
    relayUri = Uri.parse('http://127.0.0.1:${relay.port}');
    phoneNetwork = await _FreezingProxy.to(relay.port);
    addTearDown(phoneNetwork.close);
    key = Uint8List.fromList(
      (await deriveDeviceKey(
        pairingSecret: _secret,
        hostId: _hostId,
        deviceId: _deviceId,
      )).bytes,
    );
    dao.insert(
      PairedDevice(
        id: _deviceId.value,
        name: 'oppo',
        deviceKey: key,
        capabilities: CapabilitySet.of([Capability.desktopClient]),
        generation: kFirstSessionGeneration,
        createdAt: DateTime.utc(2026, 10, 8),
        relayUrl: relayUri.toString(),
      ),
    );
    final host = RemoteHostService(
      devices: dao,
      hostId: _hostId,
      bindings: FakeRemoteBindings().bindings,
      relay: relayUri,
      lanPort: 0,
      advertise: false,
      transcriptPollInterval: Duration.zero,
      relayFactory: (relay, rendezvous) => RelayTransport(
        endpoint: RelayTransport.endpointFor(relay, rendezvous),
        backoff: fastBackoff(),
      )..start(),
      onLog: (line) => logs.add('server: $line'),
      onHostLink: (link) => link.incoming.listen(link.add),
    );
    addTearDown(host.stop);
    await host.start();

    store = InMemoryCompanionStore();
    await CompanionPairing(
      hostId: _hostId,
      deviceId: _deviceId,
      deviceKey: key,
      capabilities: CapabilitySet.of([Capability.desktopClient]),
      relay: relayUri,
      candidates: [RelayCandidate(url: relayUri)],
      generation: kFirstSessionGeneration,
      hostName: 'desk',
    ).save(store);
    dialer = DesktopServerDialer(
      store: store,
      timeout: const Duration(seconds: 4),
      relayFactory: (_, rendezvous) => RelayTransport(
        endpoint: RelayTransport.endpointFor(
          Uri.parse('http://127.0.0.1:${phoneNetwork.port}'),
          rendezvous,
        ),
        backoff: fastBackoff(),
        heartbeat: const Duration(milliseconds: 500),
      )..start(),
      onLog: (line) => logs.add('phone: $line'),
    );
    addTearDown(dialer.close);
  });

  Future<List<int>> echo(SealedHostLink link, List<int> bytes) async {
    final got = <int>[];
    final done = Completer<void>();
    final sub = link.incoming.listen((chunk) {
      got.addAll(chunk);
      if (got.length >= bytes.length && !done.isCompleted) done.complete();
    });
    link.add(Uint8List.fromList(bytes));
    await done.future.timeout(const Duration(seconds: 10));
    await sub.cancel();
    return got;
  }

  test(
    'a resume the relay refuses because it still holds the dead socket '
    'gives way to a redial in seconds, not at the end of the grace',
    () async {
      final link = await dialer.dial(
        (await CompanionPairing.load(store))!,
        resumeOffered: () => true,
      );

      phoneNetwork.freeze();
      await link.done.timeout(const Duration(seconds: 15));

      final again = await dialer.dial((await CompanionPairing.load(store))!);
      addTearDown(again.close);
      expect(await echo(again, [1, 2, 3]), [1, 2, 3]);
    },
  );

  test('a dial that finds its rendezvous taken goes to the next one at once, '
      'and holds nothing against the relay', () async {
    final rendezvous = await rendezvousFor(
      SecretKeyData(key),
      kFirstSessionGeneration,
    );
    final dead = RelayTransport(
      endpoint: RelayTransport.endpointFor(relayUri, rendezvous),
      backoff: fastBackoff(),
    )..start();
    addTearDown(dead.close);
    await StateLog(dead).waitFor(TransportState.connected);

    final watch = Stopwatch()..start();
    final link = await dialer.dial((await CompanionPairing.load(store))!);
    addTearDown(link.close);
    expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
    expect(await echo(link, [4, 5]), [4, 5]);
    final saved = (await CompanionPairing.load(store))!;
    expect(saved.generation, kFirstSessionGeneration + 2);
    expect(saved.candidates.single.lastFailureAt, isNull);
  });
}

/// A TCP proxy that can stop carrying the connections it has without closing
/// them — what a phone leaving Wi-Fi does to its sockets. New ones still work.
class _FreezingProxy {
  _FreezingProxy._(this._server);

  static Future<_FreezingProxy> to(int upstream) async {
    final server = await ServerSocket.bind('127.0.0.1', 0);
    final proxy = _FreezingProxy._(server);
    server.listen((client) async {
      final pair = _Pair(client, await Socket.connect('127.0.0.1', upstream));
      proxy._pairs.add(pair);
      pair.start();
    });
    return proxy;
  }

  final ServerSocket _server;
  final List<_Pair> _pairs = [];

  int get port => _server.port;

  void freeze() {
    for (final pair in _pairs) {
      pair.frozen = true;
    }
  }

  Future<void> close() async {
    for (final pair in _pairs) {
      pair.client.destroy();
      pair.server.destroy();
    }
    await _server.close();
  }
}

class _Pair {
  _Pair(this.client, this.server);

  final Socket client;
  final Socket server;
  bool frozen = false;

  void start() {
    void carry(Socket from, Socket to) {
      unawaited(from.done.catchError((Object _) {}));
      from.listen(
        (chunk) {
          if (!frozen) to.add(chunk);
        },
        onError: (Object _) {},
        onDone: () {
          if (!frozen) to.destroy();
        },
      );
    }

    carry(client, server);
    carry(server, client);
  }
}
