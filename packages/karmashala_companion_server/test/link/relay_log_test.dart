/// The server's own log says what its relay connections do: the hosted relay
/// is the one link in the chain nobody can look at from here.
library;

import 'dart:typed_data';

import 'package:karmashala_companion_server/karmashala_companion_server.dart';
import 'package:karmashala_relay/karmashala_relay.dart';
import 'package:karmashala_remote/client.dart';
import 'package:karmashala_remote/pairing.dart';
import 'package:karmashala_remote/remote.dart';
import 'package:karmashala_store/database.dart';
import 'package:karmashala_store/devices.dart';
import 'package:test/test.dart';

import 'fake_bindings.dart';

final _hostId = DeviceId.parse('11111111222222223333333344444444');
final _deviceId = DeviceId.parse('aaaaaaaabbbbbbbbccccccccdddddddd');
final _secret = Uint8List.fromList(List<int>.generate(32, (i) => 0x51 + i));

void main() {
  test('a drop, an outage and the return are each said, on both ends, and '
      'the three listeners do not say them three times', () async {
    final serverLogs = <String>[];
    final clientLogs = <String>[];
    addTearDown(
      () => printOnFailure(
        '${serverLogs.join('\n')}\n--\n'
        '${clientLogs.join('\n')}',
      ),
    );
    var relay = await RelayServer.bind(address: '127.0.0.1', port: 0);
    addTearDown(() => relay.close());
    final port = relay.port;
    final relayUri = Uri.parse('http://127.0.0.1:$port');
    final db = AppDatabase.memory();
    addTearDown(db.close);
    final dao = PairedDeviceDao(db);
    final key = Uint8List.fromList(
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
        createdAt: DateTime.utc(2026, 12, 16),
        relayUrl: relayUri.toString(),
      ),
    );
    // No `relayFactory` at either end: the ones under test are their own.
    final service = RemoteHostService(
      devices: dao,
      hostId: _hostId,
      bindings: FakeRemoteBindings().bindings,
      relay: relayUri,
      lanPort: 0,
      advertise: false,
      transcriptPollInterval: Duration.zero,
      onLog: serverLogs.add,
      onHostLink: (link) => link.incoming.listen(link.add),
    );
    addTearDown(service.stop);
    await service.start();
    final store = InMemoryCompanionStore();
    await CompanionPairing(
      hostId: _hostId,
      deviceId: _deviceId,
      deviceKey: key,
      capabilities: CapabilitySet.of([Capability.desktopClient]),
      relay: relayUri,
      generation: kFirstSessionGeneration,
      hostName: 'desk',
    ).save(store);
    final dialer = DesktopServerDialer(store: store, onLog: clientLogs.add);
    addTearDown(dialer.close);
    final link = await dialer.dial(
      (await CompanionPairing.load(store))!,
      resumeOffered: () => true,
    );
    addTearDown(link.close);

    Future<void> until(bool Function() done) async {
      final deadline = DateTime.now().add(const Duration(seconds: 20));
      while (!done()) {
        if (DateTime.now().isAfter(deadline)) fail('timed out');
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    bool said(List<String> logs, String text) =>
        logs.any((l) => l.startsWith('relay 127.0.0.1:') && l.contains(text));

    await relay.close();
    await until(
      () =>
          said(serverLogs, 'a connection in use closed') &&
          said(serverLogs, 'could not connect') &&
          said(clientLogs, 'a connection in use closed') &&
          said(clientLogs, 'could not connect'),
    );
    relay = await RelayServer.bind(address: '127.0.0.1', port: port);
    await until(() => said(serverLogs, 'connected after'));
    await until(() => clientLogs.any((l) => l.startsWith('resumed link')));

    expect(
      serverLogs.where((l) => l.contains('could not connect')),
      hasLength(1),
    );
    final all = [...serverLogs, ...clientLogs].join('\n');
    expect(all, isNot(matches(RegExp('[0-9a-f]{32}'))));
  });
}
