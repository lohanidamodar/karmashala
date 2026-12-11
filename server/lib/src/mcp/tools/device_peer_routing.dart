import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_devices/karmashala_devices.dart' show DeviceRefusal;

import '../../devices/peers/device_peers.dart';
import '../../devices/peers/peer_link.dart';

// Remote devices (docs/design/remote-devices.md, P1): `list_devices` with
// every connected peer's devices merged in under `<peerId>/` ids, and any
// other device tool whose id is prefixed forwarded to that peer with its own
// id. The peer runs its own tool; its answer comes back unchanged.

/// The arguments that may name a device: `deviceIdIn`'s three spellings,
/// and `device_boot`'s `name` (an AVD or simulator name, prefixed the same
/// way).
const List<String> _idKeys = ['serial', 'udid', 'device'];

/// The peer a call's device is on and the arguments to send it, or null
/// when the call names a device on this machine (or none).
({String peerId, Map<String, Object?> arguments})? remoteCallOf(
  String tool,
  Map<String, dynamic> arguments,
) {
  final keys = [if (tool == 'device_boot') 'name', ..._idKeys];
  String? peerId;
  final local = <String, Object?>{...arguments};
  for (final key in keys) {
    final value = arguments[key];
    if (value is! String) continue;
    final split = splitRemoteDeviceId(value.trim());
    if (split == null) continue;
    if (peerId != null && peerId != split.peerId) {
      throw DeviceRefusal(
        '$tool: "$key" names a device on ${split.peerId} but another '
        'argument names one on $peerId — one call drives one device.',
      );
    }
    peerId = split.peerId;
    local[key] = split.localId;
  }
  if (peerId == null) return null;
  return (peerId: peerId, arguments: local);
}

/// Runs [tool] on the peer [peerId] names, or refuses naming it.
Future<Object?> forwardToPeer(
  DevicePeers peers,
  String tool,
  String peerId,
  Map<String, Object?> arguments,
) async {
  final link = peers.link(peerId);
  final record = peers.record(peerId);
  if (link == null || record == null) {
    final known = [for (final peer in peers.peers) peer.id];
    throw DeviceRefusal(
      '$tool: no machine "$peerId" is paired for devices here'
      '${known.isEmpty ? '' : ' (paired: ${known.join(', ')})'}. '
      'list_devices names every device and the machine it is on.',
    );
  }
  try {
    return await link.call(tool, arguments);
  } on PeerUnavailable catch (error) {
    throw DeviceRefusal(
      '$tool: ${record.name} ($peerId) cannot be reached now — '
      '${error.message}',
    );
  } on DataRefused catch (error) {
    throw DeviceRefusal('$tool on ${record.name} ($peerId): ${error.message}');
  }
}

/// [local] — this machine's `list_devices` answer — with every connected
/// peer's devices added under prefixed ids, each remote row carrying `host`
/// and `hostName`, and `peers` listing every peer however it stands.
Future<Map<String, Object?>> mergePeerDevices(
  Map<String, Object?> local,
  DevicePeers peers,
) async {
  if (peers.isEmpty) return local;
  final listings = await peers.listings();
  final devices = [..._rows(local['devices'])];
  final avds = [..._rows(local['avds'])];
  final simulators = [..._rows(local['simulators'])];
  final iosDevices = [..._rows(local['iosDevices'])];
  final notes = <String>[];
  final simulatorPeers = <PeerListing>[];
  for (final listing in listings) {
    final peer = listing.peer;
    final inventory = listing.inventory;
    if (listing.note case final note?) notes.add(note);
    if (inventory == null) {
      if (peer.host?.os == 'macos') simulatorPeers.add(listing);
      continue;
    }
    final remote = inventory.listing;
    Map<String, Object?> tagged(Map<String, Object?> row, String key) => {
      ...row,
      if (row[key] case final String id) key: remoteDeviceId(peer.id, id),
      'host': peer.id,
      'hostName': peer.name,
    };
    for (final row in _rows(remote['devices'])) {
      devices.add(tagged(row, 'serial'));
    }
    for (final row in _rows(remote['avds'])) {
      avds.add(tagged(row, 'name'));
    }
    for (final row in _rows(remote['simulators'])) {
      simulators.add(tagged(row, 'udid'));
    }
    // Physical iPhones on the peer (P4): prefixed the same way, so a
    // device_install_app or flutter_run with the id reaches that Mac.
    for (final row in _rows(remote['iosDevices'])) {
      iosDevices.add(tagged(row, 'udid'));
    }
    if (remote['iosNote'] == null && inventory.host.os == 'macos') {
      simulatorPeers.add(listing);
    }
    for (final key in const ['simulatorsNotShown', 'androidNote', 'iosNote']) {
      if (remote[key] case final String note) {
        notes.add('${peer.name} (${peer.id}): $note');
      }
    }
  }
  final iosNote = local['iosNote'];
  return {
    ...local,
    'devices': devices,
    'avds': avds,
    'simulators': simulators,
    // Kept absent when nobody has any, as an older server's answer is.
    if (local.containsKey('iosDevices') || iosDevices.isNotEmpty)
      'iosDevices': iosDevices,
    if (iosNote is String && simulatorPeers.isNotEmpty)
      'iosNote': _iosNoteWithPeers(simulatorPeers),
    if (notes.isNotEmpty) 'peerNotes': notes,
    'peers': [for (final listing in listings) listing.peer.toJson()],
  };
}

/// This machine runs no simulators, but a Mac it is paired with does.
String _iosNoteWithPeers(List<PeerListing> macs) {
  final up = [
    for (final mac in macs)
      if (mac.inventory != null) mac.peer,
  ];
  final down = [
    for (final mac in macs)
      if (mac.inventory == null) mac.peer,
  ];
  final parts = <String>[
    'This machine cannot run iOS Simulators itself.',
    if (up.isNotEmpty)
      'The simulators listed with "host" ${up.map((p) => '"${p.id}"').join(' or ')} '
          'run on ${up.map((p) => p.name).join(' and ')}: pass their ids '
          '(${up.first.id}/<udid>) to any device_* tool.',
    if (down.isNotEmpty)
      '${down.map((p) => '${p.name} (${p.id})').join(' and ')} can run them '
          'but is not answering now — see "peers".',
  ];
  return parts.join(' ');
}

Iterable<Map<String, Object?>> _rows(Object? value) sync* {
  if (value is! List) return;
  for (final row in value) {
    if (row is Map) yield row.cast<String, Object?>();
  }
}
