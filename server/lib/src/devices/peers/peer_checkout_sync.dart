import 'package:path/path.dart' as p;
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';

/// Brings a peer's mirror of one of this server's checkouts up to the
/// checkout as it stands — uncommitted and untracked work included — before a
/// run there (docs/design/remote-devices.md P3). Built on `hostRuns.sync*`.
abstract interface class PeerCheckoutSync {
  /// Syncs the checkout at [checkoutPath] (a path on this machine) to
  /// [peerId] under [project], and answers the mirror there. Throws
  /// [DataRefused] in words a person can act on.
  Future<HostMirror> sync({
    required String peerId,
    required String checkoutPath,
    required String project,
  });
}

/// The `project` key a checkout is synced under: stable for the checkout,
/// safe as one folder name on any machine.
String peerProjectKey(String repositoryId) =>
    repositoryId.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');

/// Where this machine keeps the mirror it runs [project] in for the paired
/// [device]: fixed for every sync, so a hot reload reads in place.
String hostMirrorPath(String dataDirectory, String device, String project) =>
    p.join(dataDirectory, 'mirrors', peerProjectKey(device), project);
