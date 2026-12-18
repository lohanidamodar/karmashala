import 'dart:convert';
import 'dart:io';

import 'package:karmashala_host/src/devices/peers/device_peer_store.dart';
import 'package:test/test.dart';

import 'support/fake_peers.dart';

void main() {
  group('derivePeerId', () {
    test('the first host-name label, lower case, dashes only', () {
      expect(derivePeerId('mac'), 'mac');
      expect(derivePeerId('Studio-Mac.local'), 'studio-mac');
      expect(derivePeerId("Damodar's MacBook Pro"), 'damodar-s-macbook-pro');
      expect(derivePeerId('  --Mac mini--  '), 'mac-mini');
      expect(derivePeerId(''), 'peer');
      expect(derivePeerId('🍎'), 'peer');
      expect(derivePeerId('a/b'), 'a-b');
      expect(derivePeerId('x' * 40), 'x' * 24);
    });

    test('a name already taken gets -2, then -3', () {
      expect(derivePeerId('mac', taken: {'mac'}), 'mac-2');
      expect(derivePeerId('Mac', taken: {'mac', 'mac-2'}), 'mac-3');
    });
  });

  test('a peer and its pairing survive a reload, and pairing the same '
      'machine again keeps its id', () async {
    final store = tempPeerStore();
    final mac = await store.add(fakePairing(), name: 'mac');
    expect(mac.id, 'mac');
    final other = await store.add(
      fakePairing(hostByte: '2', hostName: 'mac'),
      name: 'mac',
    );
    expect(other.id, 'mac-2');
    final again = await store.add(fakePairing(), name: 'Mac (renamed)');
    expect(again.id, 'mac');
    final deviceId = await store.deviceId();

    final reloaded = DevicePeerStore(store.path);
    expect([for (final p in reloaded.peers) p.id], ['mac-2', 'mac']);
    expect(reloaded.byId('mac')!.name, 'Mac (renamed)');
    final pairing = await reloaded.pairingOf(reloaded.byId('mac')!);
    expect(pairing!.hostId.value, '1' * 32);
    expect(pairing.directEndpoint, '192.168.1.20:47820');
    expect(pairing.deviceKey, fakePairing().deviceKey);
    expect((await reloaded.deviceId()).value, deviceId.value);
  });

  test('remove forgets the peer and its pairing record', () async {
    final store = tempPeerStore();
    final mac = await store.add(fakePairing(), name: 'mac');
    await store.add(fakePairing(hostByte: '2'), name: 'linux');
    expect(await store.remove(mac.id), isTrue);
    expect(await store.remove(mac.id), isFalse);

    final reloaded = DevicePeerStore(store.path);
    expect([for (final p in reloaded.peers) p.id], ['linux']);
    final raw = File(store.path).readAsStringSync();
    expect(raw, isNot(contains('1' * 32)));
    expect(jsonDecode(raw), isA<Map<String, Object?>>());
  });

  test('a damaged file reads as no peers rather than a crash', () {
    final store = tempPeerStore();
    File(store.path).writeAsStringSync('{not json');
    expect(DevicePeerStore(store.path).peers, isEmpty);
  });

  test(
    'the file is owner-only',
    () async {
      final store = tempPeerStore();
      await store.add(fakePairing(), name: 'mac');
      final mode = File(store.path).statSync().mode & 0x1ff;
      expect(mode.toRadixString(8), '600');
    },
    skip: Platform.isWindows
        ? 'Windows: the data directory\'s inherited ACL closes it'
        : false,
  );
}
