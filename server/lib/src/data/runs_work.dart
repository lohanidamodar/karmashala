import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';

/// What answers the Flutter work a client asks of the server
/// (`FlutterWorkRequest`: the attached apps, a reload, a pick, an SDK
/// reading) — the server's Flutter loop, set once `serve` has built it.
abstract interface class FlutterWork {
  /// Does [request]'s work and answers it; throws [DataRefused].
  Future<Object?> handle(FlutterWorkRequest<Object?> request);

  /// What a client that has just subscribed is told at once: the attached
  /// apps and the runs still going.
  List<DataChange> greeting();
}

/// What answers the browser work a client asks of the server
/// (`BrowserWorkRequest`) — the server's browser, set once `serve` has built
/// it.
abstract interface class BrowserWork {
  /// Does [request]'s work and answers it; throws [DataRefused].
  Future<Object?> handle(BrowserWorkRequest<Object?> request);

  /// The browser as it stands, for a client that has just subscribed.
  List<DataChange> greeting();
}

/// This machine's devices, served to a peer holding `device_host`
/// (`HostDevicesRequest`, docs/design/remote-devices.md) — set once `serve`
/// has its devices.
abstract interface class HostDevicesWork {
  /// Does [request]'s work for the paired [device] (null on the local
  /// socket) and answers it; throws [DataRefused].
  Future<Object?> handle(HostDevicesRequest<Object?> request, {String? device});
}

/// The machines this server uses devices on (`DevicePeersRequest`) — set
/// once `serve` has its peer links.
abstract interface class DevicePeersWork {
  /// Does [request]'s work and answers it; throws [DataRefused].
  Future<Object?> handle(DevicePeersRequest<Object?> request);
}

/// Runs this machine hosts for a peer holding `device_runs`
/// (`HostRunsRequest`, docs/design/remote-devices.md P3) — set once `serve`
/// has its Flutter loop.
abstract interface class HostRunsWork {
  /// Does [request]'s work for the paired [device] (null on the local
  /// socket) and answers it; throws [DataRefused].
  Future<Object?> handle(HostRunsRequest<Object?> request, {String? device});
}

/// What a [HostRunsWork] also decides: which of its runs' streams
/// (`flutter.logs` by app id, `run.output` by pane id) a peer may follow.
abstract interface class HostRunFollowing {
  /// Why the paired [device] may not follow [source] at [key] — a run or
  /// app it did not start here — or null when it may.
  String? followRefusal(String device, String source, String key);
}
