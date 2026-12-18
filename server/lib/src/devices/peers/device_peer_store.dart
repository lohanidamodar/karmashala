import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:karmashala_data_protocol/karmashala_data_protocol.dart'
    show kRemoteDeviceSeparator;
import 'package:karmashala_remote/client.dart';
import 'package:karmashala_remote/remote.dart' show DeviceId, ProtocolException;

import '../../mcp/mcp_credentials.dart' show writeOwnerOnly;

/// The file under the data directory that holds every machine this server
/// uses devices on (docs/design/remote-devices.md): their names and ids, and
/// the pairing records the dialer reads — device keys included, so it is
/// owner-only and never logged.
const String kDevicePeersFileName = 'device_peers.json';

/// One machine this server uses devices on, as stored.
final class DevicePeerRecord {
  const DevicePeerRecord({
    required this.id,
    required this.name,
    required this.hostId,
  });

  /// Its devices' prefix ([kRemoteDeviceSeparator] never in it).
  final String id;
  final String name;

  /// The server's identity: the key its pairing record is kept under.
  final String hostId;

  Map<String, Object?> toJson() => {'id': id, 'name': name, 'hostId': hostId};

  static DevicePeerRecord? tryFromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final name = json['name'];
    final hostId = json['hostId'];
    if (id is! String || name is! String || hostId is! String) return null;
    if (id.isEmpty || id.contains(kRemoteDeviceSeparator)) return null;
    return DevicePeerRecord(id: id, name: name, hostId: hostId);
  }
}

/// The peers and their pairing records, in one owner-only JSON file — not
/// the database, so no schema migration. It is the [CompanionStore] the
/// dialer reads and writes (generations, relay health), so a pairing lives
/// in the shape every desktop already keeps; the peers' names and ids sit
/// beside it.
class DevicePeerStore implements CompanionStore {
  DevicePeerStore(this.path) {
    _load();
  }

  final String path;

  final _values = <String, String>{};
  final _peers = <DevicePeerRecord>[];
  Future<void> _writes = Future<void>.value();

  /// This server's identity at every machine it pairs with, minted once so
  /// re-pairing the same machine refreshes its row there.
  static const String deviceIdKey = 'karmashala.devicePeers.deviceId';

  List<DevicePeerRecord> get peers => List.unmodifiable(_peers);

  DevicePeerRecord? byId(String id) {
    for (final peer in _peers) {
      if (peer.id == id) return peer;
    }
    return null;
  }

  DevicePeerRecord? byHost(String hostId) {
    for (final peer in _peers) {
      if (peer.hostId == hostId) return peer;
    }
    return null;
  }

  /// The pairing record [peer]'s dials use, or null once it is gone.
  Future<CompanionPairing?> pairingOf(DevicePeerRecord peer) async =>
      (await CompanionConnections.load(this)).byHost(peer.hostId);

  /// This server's device id, minted on first use.
  Future<DeviceId> deviceId() async {
    final saved = _values[deviceIdKey];
    if (saved != null) {
      try {
        return DeviceId.parse(saved);
      } on ProtocolException {
        // Minted again below.
      }
    }
    final minted = DeviceId.generate();
    await write(deviceIdKey, minted.value);
    return minted;
  }

  /// Saves [pairing] and the peer it belongs to. A machine paired again
  /// keeps its id; a new one gets one derived from [name].
  Future<DevicePeerRecord> add(
    CompanionPairing pairing, {
    required String name,
  }) async {
    final hostId = pairing.hostId.value;
    final existing = byHost(hostId);
    final peer = DevicePeerRecord(
      id:
          existing?.id ??
          derivePeerId(name, taken: {for (final p in _peers) p.id}),
      name: name,
      hostId: hostId,
    );
    _peers
      ..removeWhere((p) => p.hostId == hostId)
      ..add(peer);
    await pairing.save(this);
    await _persist();
    return peer;
  }

  /// Forgets [id] and its pairing record. False when there was none.
  Future<bool> remove(String id) async {
    final peer = byId(id);
    if (peer == null) return false;
    _peers.remove(peer);
    await CompanionConnections.mutate(this, (all) => all.remove(peer.hostId));
    await _persist();
    return true;
  }

  @override
  Future<String?> read(String key) async => _values[key];

  @override
  Future<void> write(String key, String value) async {
    _values[key] = value;
    await _persist();
  }

  @override
  Future<void> delete(String key) async {
    if (_values.remove(key) == null) return;
    await _persist();
  }

  void _load() {
    final Object? json;
    try {
      final file = File(path);
      if (!file.existsSync()) return;
      json = jsonDecode(file.readAsStringSync());
    } on FileSystemException {
      return;
    } on FormatException {
      return;
    }
    if (json is! Map) return;
    if (json['values'] case final Map<Object?, Object?> values) {
      for (final entry in values.entries) {
        if (entry.key case final String key) {
          if (entry.value case final String value) _values[key] = value;
        }
      }
    }
    if (json['peers'] case final List<Object?> rows) {
      for (final row in rows) {
        final peer = DevicePeerRecord.tryFromJson(row);
        if (peer != null && byId(peer.id) == null) _peers.add(peer);
      }
    }
  }

  /// Writes are serialised: the dialer saves mid-dial while a person adds
  /// or removes a peer.
  Future<void> _persist() {
    final text = jsonEncode({
      'peers': [for (final peer in _peers) peer.toJson()],
      'values': _values,
    });
    final next = _writes.then((_) => writeOwnerOnly(path, text));
    _writes = next.then((_) {}, onError: (Object _) {});
    return next;
  }
}

/// A short, stable prefix for a peer called [name]: its first host-name
/// label, lower case, letters, digits and `-` only (`Studio-Mac.local` →
/// `studio-mac`), with `-2`, `-3`… when [taken] already holds it. Never
/// contains [kRemoteDeviceSeparator].
String derivePeerId(String name, {Set<String> taken = const {}}) {
  final label = name.trim().split('.').first.toLowerCase();
  var base = label
      .replaceAll(RegExp('[^a-z0-9]+'), '-')
      .replaceAll(RegExp('-+'), '-')
      .replaceAll(RegExp(r'^-|-$'), '');
  if (base.length > 24) {
    base = base.substring(0, 24).replaceAll(RegExp(r'-$'), '');
  }
  if (base.isEmpty) base = 'peer';
  if (!taken.contains(base)) return base;
  for (var n = 2; ; n++) {
    final candidate = '$base-$n';
    if (!taken.contains(candidate)) return candidate;
  }
}
