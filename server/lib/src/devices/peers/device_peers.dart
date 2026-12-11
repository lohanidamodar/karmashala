import 'dart:async';
import 'dart:io';

import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_remote/client.dart';
import 'package:karmashala_remote/remote.dart' show Capability, LanTransport;

import '../../data/runs_work.dart';
import 'device_peer_store.dart';
import 'peer_link.dart';

/// Pairs this server with another from a `devicePeers.add` code; answers
/// the pairing record, already holding its first route. Throws
/// [CompanionPairingException] in words.
typedef PeerPairer =
    Future<CompanionPairing> Function({required String code, String? address});

/// How long a peer's `hostDevices.list` may take inside `list_devices`
/// before it is a note instead.
const Duration kPeerListTimeout = Duration(seconds: 5);

/// How long `devicePeers.add` waits for the first dial before answering
/// with the peer as it stands.
const Duration kPeerFirstDialWait = Duration(seconds: 20);

/// One peer's part of `list_devices`: its inventory, or why there is none.
typedef PeerListing = ({
  DevicePeer peer,
  HostDeviceInventory? inventory,
  String? note,
});

/// The machines this server uses devices on (docs/design/remote-devices.md):
/// their stored pairings, one [PeerLink] each, and `devicePeers.*`.
class DevicePeers implements DevicePeersWork {
  DevicePeers({
    required this.store,
    required this.connect,
    PeerPairer? pair,
    this.listTimeout = kPeerListTimeout,
    this.firstDialWait = kPeerFirstDialWait,
    PeerLink Function(DevicePeerRecord peer)? linkFor,
    void Function(String message)? log,
  }) : _log = log ?? _silent {
    _pair = pair ?? _pairOverLan;
    _linkFor = linkFor ?? _defaultLink;
  }

  final DevicePeerStore store;
  final PeerConnector connect;
  final Duration listTimeout;
  final Duration firstDialWait;
  final void Function(String message) _log;
  late final PeerPairer _pair;
  late final PeerLink Function(DevicePeerRecord peer) _linkFor;

  final _links = <String, PeerLink>{};
  bool _started = false;

  PeerLink _defaultLink(DevicePeerRecord peer) => PeerLink(
    peer: peer,
    connect: connect,
    pairing: () => store.pairingOf(peer),
    log: _log,
  );

  /// Dials every stored peer, once.
  void start() {
    if (_started) return;
    _started = true;
    for (final peer in store.peers) {
      _open(peer);
    }
  }

  PeerLink _open(DevicePeerRecord peer) {
    final link = _links[peer.id] = _linkFor(peer);
    link.start();
    return link;
  }

  /// Every peer, with how its link stands.
  List<DevicePeer> get peers => [
    for (final peer in store.peers) _links[peer.id]?.state ?? _idle(peer),
  ];

  bool get isEmpty => store.peers.isEmpty;

  PeerLink? link(String id) => _links[id];

  DevicePeerRecord? record(String id) => store.byId(id);

  @override
  Future<Object?> handle(DevicePeersRequest<Object?> request) async =>
      switch (request) {
        DevicePeersList() => peers,
        DevicePeerAdd(:final code, :final address, :final label) => _add(
          code,
          address: address,
          label: label,
        ),
        DevicePeerRemove(:final id) => _remove(id),
      };

  Future<DevicePeer> _add(String code, {String? address, String? label}) async {
    final CompanionPairing pairing;
    try {
      pairing = await _pair(code: code, address: address);
    } on CompanionPairingException catch (error) {
      throw DataRefused.invalid(error.message);
    }
    if (!pairing.capabilities.has(Capability.deviceHost)) {
      throw const DataRefused.invalid(
        'That code does not share its machine\'s devices. On that machine '
        'run `karmashala_host pair --grants device_host` for a code this '
        'server can use.',
      );
    }
    final name = _nameFor(label, pairing.hostName);
    final peer = await store.add(pairing, name: name);
    await _links.remove(peer.id)?.close();
    final link = _open(peer);
    _log('device peer ${peer.id} paired');
    await link.firstOutcome.timeout(firstDialWait, onTimeout: () {});
    return link.state;
  }

  Future<DataAck> _remove(String id) async {
    await _links.remove(id)?.close();
    if (!await store.remove(id)) {
      throw DataRefused.notFound('No machine "$id" is paired for devices.');
    }
    _log('device peer $id removed');
    return const DataAck();
  }

  /// Every peer's devices for `list_devices`, asked together, each within
  /// [listTimeout]: a peer that is down or slow is a note, never an error.
  Future<List<PeerListing>> listings() =>
      Future.wait([for (final peer in store.peers) _listing(peer)]);

  Future<PeerListing> _listing(DevicePeerRecord record) async {
    final link = _links[record.id];
    if (link == null) {
      return (peer: _idle(record), inventory: null, note: null);
    }
    if (!link.isConnected) {
      return (
        peer: link.state,
        inventory: null,
        note:
            '${record.name} (${record.id}) is ${_stateWords(link.state)}'
            '${link.state.detail == null ? '' : ': ${link.state.detail}'}',
      );
    }
    try {
      final inventory = await link.list().timeout(listTimeout);
      return (peer: link.state, inventory: inventory, note: null);
    } on TimeoutException {
      return (
        peer: link.state,
        inventory: null,
        note:
            '${record.name} (${record.id}) did not list its devices within '
            '${listTimeout.inSeconds}s.',
      );
    } on Object catch (error) {
      return (
        peer: link.state,
        inventory: null,
        note:
            '${record.name} (${record.id}) could not list its devices: '
            '${_said(error)}',
      );
    }
  }

  /// Stops every link; the records stay.
  Future<void> close() async {
    final links = [..._links.values];
    _links.clear();
    await Future.wait([for (final link in links) link.close()]);
  }

  DevicePeer _idle(DevicePeerRecord peer) => DevicePeer(
    id: peer.id,
    name: peer.name,
    state: DevicePeerState.connecting,
  );

  /// The default [PeerPairer]: the code decoded as Settings → Machines →
  /// *Add a machine* decodes it, paired over the address or relay it names.
  Future<CompanionPairing> _pairOverLan({
    required String code,
    String? address,
  }) async {
    final client = CompanionPairingClient(
      store: InMemoryCompanionStore(),
      deviceId: await store.deviceId(),
      deviceName: _machineName(),
    );
    final paired = await pairWithServerCode(
      client: client,
      code: code,
      address: address,
      lanDialer: (host, port) => LanTransport.dial(host: host, port: port),
      grantsHint: '--grants device_host',
    );
    return withDirectRoute(paired.record, paired.direct);
  }
}

String _nameFor(String? label, String hostName) {
  for (final candidate in [label, hostName]) {
    final name = candidate?.trim() ?? '';
    if (name.isNotEmpty) return name.length > 64 ? name.substring(0, 64) : name;
  }
  return 'peer';
}

String _machineName() {
  final name = Platform.localHostname.trim();
  if (name.isEmpty) return 'Karmashala server';
  return name.length > 64 ? name.substring(0, 64) : name;
}

String _stateWords(DevicePeer peer) => switch (peer.state) {
  DevicePeerState.connecting => 'still connecting',
  DevicePeerState.connected => 'connected',
  DevicePeerState.offline => 'offline',
  DevicePeerState.refused => 'refusing this pairing',
  DevicePeerState.needsUpdate => 'on another Karmashala version',
};

String _said(Object error) => switch (error) {
  DataRefused(:final message) => message,
  PeerUnavailable(:final message) => message,
  _ => '$error',
};

void _silent(String _) {}
