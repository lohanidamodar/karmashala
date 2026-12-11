/// Remote devices (docs/design/remote-devices.md): the machine a peer uses
/// devices on, and how this server's link to it stands.
library;

/// The separator between a peer's id and its own device id in a remote
/// device's id: `<peerId>/<localId>`. Neither adb serials nor simulator
/// udids contain it.
const String kRemoteDeviceSeparator = '/';

/// Splits a device id into its peer and the peer's own id, or null for a
/// device on this machine.
({String peerId, String localId})? splitRemoteDeviceId(String id) {
  final at = id.indexOf(kRemoteDeviceSeparator);
  if (at <= 0 || at == id.length - 1) return null;
  return (peerId: id.substring(0, at), localId: id.substring(at + 1));
}

String remoteDeviceId(String peerId, String localId) =>
    '$peerId$kRemoteDeviceSeparator$localId';

/// The machine that answered `hostDevices.list`.
final class HostMachine {
  const HostMachine({
    required this.name,
    required this.os,
    required this.version,
    required this.protocol,
    this.xcode,
  });

  /// Its host name, as a person would recognise it.
  final String name;

  /// `macos`, `windows` or `linux`.
  final String os;

  /// Its Karmashala version.
  final String version;

  /// Its host protocol version.
  final int protocol;

  /// The Xcode version it found, or null when it has none.
  final String? xcode;

  Map<String, Object?> toJson() => {
    'name': name,
    'os': os,
    'version': version,
    'protocol': protocol,
    'xcode': ?xcode,
  };

  static HostMachine fromJson(Map<String, Object?> json) => HostMachine(
    name: json['name']! as String,
    os: json['os']! as String,
    version: json['version']! as String,
    protocol: json['protocol']! as int,
    xcode: json['xcode'] as String?,
  );
}

/// The answer to `hostDevices.list`: the machine, and `list_devices`' own
/// answer for it, kept as JSON so a peer of a newer build loses nothing.
final class HostDeviceInventory {
  const HostDeviceInventory({required this.host, required this.listing});

  final HostMachine host;

  /// `list_devices`' answer: `devices`, `avds`, `simulators`, `iosNote`.
  final Map<String, Object?> listing;

  Map<String, Object?> toJson() => {...listing, 'host': host.toJson()};

  static HostDeviceInventory fromJson(Map<String, Object?> json) =>
      HostDeviceInventory(
        host: HostMachine.fromJson(
          (json['host']! as Map).cast<String, Object?>(),
        ),
        listing: {
          for (final entry in json.entries)
            if (entry.key != 'host') entry.key: entry.value,
        },
      );
}

/// How this server's link to a peer stands.
enum DevicePeerState {
  /// Dialling, or waiting to dial again.
  connecting,
  connected,

  /// Not reachable now; dialled again in the background.
  offline,

  /// It refused the pairing, or revoked it: never dialled again until
  /// paired anew.
  refused,

  /// It answered with a protocol this build cannot speak.
  needsUpdate;

  static DevicePeerState parse(String? wire) => values.firstWhere(
    (state) => state.name == wire,
    orElse: () => DevicePeerState.offline,
  );
}

/// One machine this server uses devices on.
final class DevicePeer {
  const DevicePeer({
    required this.id,
    required this.name,
    required this.state,
    this.detail,
    this.route,
    this.host,
    this.lastSeenAt,
  });

  /// The prefix of its devices' ids ([remoteDeviceId]): short, stable and
  /// without [kRemoteDeviceSeparator].
  final String id;
  final String name;
  final DevicePeerState state;

  /// Why it is not connected, in words a person can act on.
  final String? detail;

  /// `lan`, `tailnet` or `relay` while connected.
  final String? route;

  /// What it said of itself at its last `hostDevices.list`.
  final HostMachine? host;
  final DateTime? lastSeenAt;

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'state': state.name,
    'detail': ?detail,
    'route': ?route,
    'host': ?host?.toJson(),
    'lastSeenAt': ?lastSeenAt?.toUtc().toIso8601String(),
  };

  static DevicePeer fromJson(Map<String, Object?> json) => DevicePeer(
    id: json['id']! as String,
    name: json['name']! as String,
    state: DevicePeerState.parse(json['state'] as String?),
    detail: json['detail'] as String?,
    route: json['route'] as String?,
    host: switch (json['host']) {
      final Map<Object?, Object?> host => HostMachine.fromJson(
        host.cast<String, Object?>(),
      ),
      _ => null,
    },
    lastSeenAt: switch (json['lastSeenAt']) {
      final String at => DateTime.tryParse(at),
      _ => null,
    },
  );
}
