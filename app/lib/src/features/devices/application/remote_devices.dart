import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_device_pane/widgets.dart' show desktopScreenshotPath;
import 'package:riverpod/riverpod.dart';

import '../../../core/data/data_client.dart';
import '../../../core/data/data_providers.dart';
import '../../../core/util/failure_words.dart';
import 'remote_live_screen.dart';

/// Remote devices (docs/design/remote-devices.md, P1): the devices of the
/// machines this app's server uses devices on, read through that server —
/// `hostDevices.call` on the app's own data link, which merges every peer's
/// devices into `list_devices` with ids `<peerId>/<localId>`.

/// What a remote device is.
enum RemoteDeviceKind {
  /// A connected Android device or running emulator.
  android,

  /// An Android emulator that is not running: only booted.
  avd,

  /// An iOS simulator, running or not.
  simulator,

  /// A physical iPhone or iPad on a Mac (devicectl): apps and `flutter run`
  /// only — no screen to show, tap or capture.
  iosDevice,
}

/// A width and height, as `list_devices` spells one: `1080x2400`.
typedef RemoteSize = ({int width, int height});

RemoteSize? parseRemoteSize(Object? value) {
  if (value is! String) return null;
  final match = RegExp(r'^\s*(\d+)\s*x\s*(\d+)\s*$').firstMatch(value);
  if (match == null) return null;
  final width = int.parse(match.group(1)!);
  final height = int.parse(match.group(2)!);
  if (width <= 0 || height <= 0) return null;
  return (width: width, height: height);
}

/// One device on another machine.
class RemoteDevice {
  const RemoteDevice({
    required this.id,
    required this.hostId,
    required this.name,
    required this.kind,
    required this.ready,
    required this.state,
    this.detail,
    this.tapSize,
    this.pixelSize,
    this.about,
    this.missingReason,
  });

  /// `<peerId>/<localId>`: what every call names it by.
  final String id;
  final String hostId;
  final String name;
  final RemoteDeviceKind kind;

  /// Whether it can be looked at and driven now.
  final bool ready;

  /// Its state as the host said it (`device`, `Booted`, `Shutdown`…).
  final String state;

  /// The simulator runtime, or the emulator flag: the row's second line.
  final String? detail;

  /// The screen in the space `device_tap` takes: device pixels on Android,
  /// points on a simulator. Null when the host did not say.
  final RemoteSize? tapSize;

  /// The screen in pixels, when known apart from [tapSize] (a simulator).
  final RemoteSize? pixelSize;

  /// A physical iPhone's model and how it is connected ("iPhone 15 Pro ·
  /// USB"); null for every other kind.
  final String? about;

  /// What the host said this device cannot do, or why it is not ready — a
  /// physical iPhone's line. Null when it said nothing.
  final String? missingReason;

  /// The key the device tools read its id from.
  String get idKey => switch (kind) {
    RemoteDeviceKind.simulator || RemoteDeviceKind.iosDevice => 'udid',
    _ => 'serial',
  };

  bool get canBoot =>
      !ready &&
      (kind == RemoteDeviceKind.avd || kind == RemoteDeviceKind.simulator);

  /// Whether its screen can be shown: every kind but a physical iPhone.
  bool get hasScreen => kind != RemoteDeviceKind.iosDevice;
}

/// One machine and its devices, with how the server's link to it stands.
class RemoteHostGroup {
  const RemoteHostGroup({required this.peer, required this.devices});

  final DevicePeer peer;
  final List<RemoteDevice> devices;
}

/// Every other machine's devices, by host, in the server's order.
class RemoteDeviceListing {
  const RemoteDeviceListing(this.hosts, {this.thisMachine = const []});

  static const empty = RemoteDeviceListing([]);

  final List<RemoteHostGroup> hosts;

  /// The server's own machine's devices: the rows with no `host`, ids bare
  /// and [RemoteDevice.hostId] empty. What a run picker offers first.
  final List<RemoteDevice> thisMachine;

  /// No other machine is listed; [thisMachine] does not count.
  bool get isEmpty => hosts.isEmpty;

  RemoteDevice? device(String id) {
    for (final host in hosts) {
      for (final device in host.devices) {
        if (device.id == id) return device;
      }
    }
    return null;
  }

  RemoteHostGroup? hostOf(String id) {
    final split = splitRemoteDeviceId(id);
    if (split == null) return null;
    for (final host in hosts) {
      if (host.peer.id == split.peerId) return host;
    }
    return null;
  }

  /// Reads `list_devices`' merged answer: the rows with a `host`, grouped
  /// under the top-level `peers`; a host no peer names still gets a group.
  /// The rows with none are [thisMachine].
  static RemoteDeviceListing fromToolResult(Object? result) {
    final json = _toolJson(result);
    if (json == null) return empty;
    final peers = <String, DevicePeer>{};
    for (final peer in _maps(json['peers'])) {
      try {
        final parsed = DevicePeer.fromJson(peer);
        peers[parsed.id] = parsed;
      } on Object {
        // A row this build cannot read: left out rather than failing all.
      }
    }
    final devices = <String, List<RemoteDevice>>{};
    final names = <String, String>{};
    final local = <RemoteDevice>[];
    void add(Map<String, Object?> row, RemoteDevice? Function() read) {
      final host = row['host'];
      if (host is! String || host.isEmpty) {
        // The server's own machine: kept apart, never a host group.
        if (read() case final device?) local.add(device);
        return;
      }
      if (row['hostName'] case final String name) names[host] = name;
      final device = read();
      if (device != null) (devices[host] ??= []).add(device);
    }

    String hostOf(Map<String, Object?> row) => switch (row['host']) {
      final String host => host,
      _ => '',
    };

    for (final row in _maps(json['devices'])) {
      add(row, () {
        final id = row['serial'];
        if (id is! String) return null;
        return RemoteDevice(
          id: id,
          hostId: hostOf(row),
          name: (row['name'] as String?) ?? _localPart(id),
          kind: RemoteDeviceKind.android,
          ready: row['ready'] == true,
          state: (row['state'] as String?) ?? 'unknown',
          detail: row['emulator'] == true ? 'emulator' : null,
          tapSize: parseRemoteSize(row['screenSize']),
        );
      });
    }
    for (final row in _maps(json['simulators'])) {
      add(row, () {
        final id = row['udid'];
        if (id is! String) return null;
        final pixels = parseRemoteSize(row['screenSizePixels']);
        return RemoteDevice(
          id: id,
          hostId: hostOf(row),
          name: (row['name'] as String?) ?? _localPart(id),
          kind: RemoteDeviceKind.simulator,
          ready: row['running'] == true,
          state: (row['state'] as String?) ?? 'unknown',
          detail: row['runtime'] as String?,
          // Points when the host says them; otherwise worked out from the
          // pixels when a tap is mapped ([simulatorPointScale]).
          tapSize: parseRemoteSize(row['screenSize']),
          pixelSize: pixels,
        );
      });
    }
    for (final row in _maps(json['iosDevices'])) {
      add(row, () {
        final id = row['udid'];
        if (id is! String) return null;
        final about = [
          if (row['model'] case final String model) model,
          if (row['connection'] case final String connection)
            connection == 'usb' ? 'USB' : 'network',
        ];
        return RemoteDevice(
          id: id,
          hostId: hostOf(row),
          name: (row['name'] as String?) ?? _localPart(id),
          kind: RemoteDeviceKind.iosDevice,
          ready: row['ready'] == true,
          state: (row['state'] as String?) ?? 'unknown',
          // Short, as a simulator's runtime is: a row sets it beside the name.
          detail: switch (row['osVersion']) {
            final String os => 'iOS $os',
            _ => null,
          },
          about: about.isEmpty ? null : about.join(' · '),
          missingReason: row['missingReason'] as String?,
        );
      });
    }
    for (final row in _maps(json['avds'])) {
      if (row['running'] == true) continue; // A running one is a device row.
      add(row, () {
        final id = row['name'];
        if (id is! String) return null;
        return RemoteDevice(
          id: id,
          hostId: hostOf(row),
          name: _localPart(id),
          kind: RemoteDeviceKind.avd,
          ready: false,
          state: 'stopped',
        );
      });
    }
    final order = [
      ...peers.keys,
      for (final host in devices.keys)
        if (!peers.containsKey(host)) host,
    ];
    return RemoteDeviceListing([
      for (final host in order)
        RemoteHostGroup(
          peer:
              peers[host] ??
              DevicePeer(
                id: host,
                name: names[host] ?? host,
                state: DevicePeerState.connected,
              ),
          devices: devices[host] ?? const [],
        ),
    ], thisMachine: local);
  }
}

String _localPart(String id) => splitRemoteDeviceId(id)?.localId ?? id;

Iterable<Map<String, Object?>> _maps(Object? value) sync* {
  if (value is! List) return;
  for (final item in value) {
    if (item is Map) yield item.cast<String, Object?>();
  }
}

/// A tool's JSON result: the map itself, or a map spelled in its text block.
Map<String, Object?>? _toolJson(Object? result) {
  if (result is! Map) return null;
  final map = result.cast<String, Object?>();
  final blocks = map['_mcpContent'];
  if (blocks is! List) return map;
  for (final block in _maps(blocks)) {
    if (block['type'] == 'text' && block['text'] is String) {
      try {
        final decoded = jsonDecode(block['text']! as String);
        if (decoded is Map) return decoded.cast<String, Object?>();
      } on FormatException {
        // Prose, not JSON.
      }
    }
  }
  return null;
}

/// One picture of a remote device's screen.
class RemoteScreenshot {
  const RemoteScreenshot({
    required this.bytes,
    required this.width,
    required this.height,
    required this.at,
  });

  final Uint8List bytes;

  /// The image's own size, in pixels, read from its header.
  final int width;
  final int height;
  final DateTime at;

  /// Reads `device_screenshot`'s answer: an `_mcpContent` image block holding
  /// a base64 PNG. Throws [FormatException] when there is none.
  static RemoteScreenshot fromToolResult(Object? result, DateTime at) {
    final blocks = result is Map ? result['_mcpContent'] : null;
    for (final block in _maps(blocks)) {
      if (block['type'] != 'image') continue;
      final data = block['data'];
      if (data is! String) continue;
      final bytes = base64Decode(data);
      final size = pngSize(bytes);
      if (size == null) throw const FormatException('not a PNG image');
      return RemoteScreenshot(
        bytes: bytes,
        width: size.width,
        height: size.height,
        at: at,
      );
    }
    throw const FormatException('the screenshot held no image');
  }
}

/// A PNG's size from its IHDR chunk, or null when [bytes] is not a PNG.
RemoteSize? pngSize(Uint8List bytes) {
  const signature = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
  if (bytes.length < 24) return null;
  for (var i = 0; i < signature.length; i++) {
    if (bytes[i] != signature[i]) return null;
  }
  final data = ByteData.sublistView(bytes);
  final width = data.getUint32(16);
  final height = data.getUint32(20);
  if (width == 0 || height == 0) return null;
  return (width: width, height: height);
}

/// How many pixels a simulator's point is, from its pixel width: iPhones of
/// 1080–1400 px across are 3x, every other iPhone and every iPad 2x. Only
/// used when the host did not say the screen in points.
int simulatorPointScale(int pixelShortSide) =>
    pixelShortSide >= 1080 && pixelShortSide <= 1400 ? 3 : 2;

/// Where a touch at ([dx], [dy]) on a picture drawn [shownWidth] x
/// [shownHeight] lands on [device], in the space `device_tap` takes: the
/// picture's own fraction of the screen, scaled to the tap space. A screen
/// turned on its side turns the tap space with it.
({int x, int y}) mapTapToDevice({
  required double dx,
  required double dy,
  required double shownWidth,
  required double shownHeight,
  required RemoteScreenshot shot,
  required RemoteDevice? device,
}) {
  final landscape = shot.width > shot.height;
  RemoteSize space;
  if (device?.tapSize case final size?) {
    space = size;
  } else if (device?.kind == RemoteDeviceKind.simulator) {
    final scale = simulatorPointScale(
      shot.width < shot.height ? shot.width : shot.height,
    );
    space = (width: shot.width ~/ scale, height: shot.height ~/ scale);
  } else {
    space = (width: shot.width, height: shot.height);
  }
  if ((space.width > space.height) != landscape) {
    space = (width: space.height, height: space.width);
  }
  final fx = (dx / shownWidth).clamp(0.0, 1.0);
  final fy = (dy / shownHeight).clamp(0.0, 1.0);
  return (
    x: (fx * space.width).round().clamp(0, space.width - 1),
    y: (fy * space.height).round().clamp(0, space.height - 1),
  );
}

/// The hardware buttons the remote view offers.
enum RemoteDeviceKey { home, back }

/// The app's way to the other machines' devices: every call goes to its own
/// server, which forwards a prefixed id to the peer that owns it.
class RemoteDevicesService {
  RemoteDevicesService(this._client, {DateTime Function()? now})
    : _now = now ?? DateTime.now;

  final DataClient _client;
  final DateTime Function() _now;

  Future<Object?> _call(String tool, Map<String, Object?> arguments) async =>
      (await _client.send(
        HostDeviceCall(tool: tool, arguments: arguments),
      )).value;

  Future<RemoteDeviceListing> list() async =>
      RemoteDeviceListing.fromToolResult(await _call('list_devices', const {}));

  Future<RemoteScreenshot> screenshot(String id) async =>
      RemoteScreenshot.fromToolResult(
        await _call('device_screenshot', {'serial': id}),
        _now(),
      );

  /// A person's tap: they are looking at the screen, so the server's check
  /// for a screen that moved since an agent read it is not asked for.
  Future<void> tap(RemoteDevice device, int x, int y) => _call('device_tap', {
    device.idKey: device.id,
    'x': x,
    'y': y,
    'verify': false,
  });

  Future<void> pressKey(RemoteDevice device, RemoteDeviceKey key) =>
      _call('device_key', {device.idKey: device.id, 'key': key.name});

  Future<void> boot(RemoteDevice device) =>
      _call('device_boot', {'name': device.id});

  /// Touches on the live screen of [deviceId] this app has open (P2).
  Future<void> touch(String deviceId, List<DeviceTouch> touches) =>
      _client.send(HostDeviceTouch(deviceId: deviceId, touches: touches));

  /// Writes [shot] where this machine's own screenshots go (the Desktop), or
  /// the temp folder on a host with no home. Answers the path.
  Future<String> saveScreenshot(RemoteScreenshot shot, String what) async {
    final path =
        desktopScreenshotPath(what) ??
        '${Directory.systemTemp.path}${Platform.pathSeparator}'
            '$what Screen Shot ${shot.at.millisecondsSinceEpoch}.png';
    final file = File(path);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(shot.bytes, flush: true);
    return path;
  }

  Future<List<DevicePeer>> peers() async =>
      (await _client.send(const DevicePeersList())).value;

  Future<DevicePeer> addPeer({
    required String code,
    String? address,
    String? name,
  }) async => (await _client.send(
    DevicePeerAdd(code: code, address: address, label: name),
  )).value;

  Future<void> removePeer(String id) => _client.send(DevicePeerRemove(id));
}

final remoteDevicesServiceProvider = Provider<RemoteDevicesService>(
  (ref) => RemoteDevicesService(ref.watch(dataClientProvider)),
);

/// What a pairing code must look like before it is sent: something, without
/// spaces inside. The server judges the rest.
String? validatePairingCode(String code) {
  final trimmed = code.trim();
  if (trimmed.isEmpty) return 'Paste the code the other machine printed.';
  return null;
}

/// `host:port`, or empty. Null when it is acceptable.
String? validateHostAddress(String address) {
  final trimmed = address.trim();
  if (trimmed.isEmpty) return null;
  final match = RegExp(
    r'^(\[[0-9a-fA-F:]+\]|[^\s:/]+):(\d{1,5})$',
  ).firstMatch(trimmed);
  final port = match == null ? null : int.tryParse(match.group(2)!);
  if (port == null || port < 1 || port > 65535) {
    return 'Write it as host:port — 192.168.1.20:47820.';
  }
  return null;
}

/// The machines this server uses devices on — Settings → Machines' Device
/// hosts. Read on open; a change made here reads them again.
final devicePeersProvider =
    AsyncNotifierProvider.autoDispose<DevicePeers, List<DevicePeer>>(
      DevicePeers.new,
      // A refusal is an answer, not a blip: Refresh asks again.
      retry: _noRetry,
    );

Duration? _noRetry(int _, Object _) => null;

class DevicePeers extends AsyncNotifier<List<DevicePeer>> {
  RemoteDevicesService get _service => ref.read(remoteDevicesServiceProvider);

  @override
  Future<List<DevicePeer>> build() =>
      ref.watch(remoteDevicesServiceProvider).peers();

  Future<void> refresh() async {
    state = await AsyncValue.guard(_service.peers);
  }

  /// Pairs and answers the peer; throws what the server refused with.
  Future<DevicePeer> add({
    required String code,
    String? address,
    String? name,
  }) async {
    final peer = await _service.addPeer(
      code: code.trim(),
      address: _blankToNull(address),
      name: _blankToNull(name),
    );
    ref.invalidate(remoteDeviceListingProvider);
    await refresh();
    return peer;
  }

  Future<void> remove(String id) async {
    await _service.removePeer(id);
    ref.invalidate(remoteDeviceListingProvider);
    await refresh();
  }

  static String? _blankToNull(String? value) {
    final trimmed = value?.trim();
    return trimmed == null || trimmed.isEmpty ? null : trimmed;
  }
}

/// The least time between two readings of the other machines' devices: each
/// one asks every peer for its adb and simctl.
const Duration kRemoteListMinInterval = Duration(seconds: 5);

/// How often the list is read again while it is shown and a machine is in it.
const Duration kRemoteListPoll = Duration(seconds: 10);

/// Every other machine's devices, read while something shows them: on open,
/// on Refresh (never closer than [kRemoteListMinInterval]) and every
/// [kRemoteListPoll] while any machine is listed. A server that cannot say
/// (older, or none) is an empty listing, not an error.
final remoteDeviceListingProvider =
    AsyncNotifierProvider.autoDispose<
      RemoteDeviceListingNotifier,
      RemoteDeviceListing
    >(RemoteDeviceListingNotifier.new, retry: _noRetry);

class RemoteDeviceListingNotifier extends AsyncNotifier<RemoteDeviceListing> {
  DateTime? _readAt;
  Timer? _poll;

  @override
  Future<RemoteDeviceListing> build() async {
    ref.onDispose(() => _poll?.cancel());
    final listing = await _read();
    _schedule(listing);
    return listing;
  }

  Future<RemoteDeviceListing> _read() async {
    _readAt = DateTime.now();
    try {
      return await ref.read(remoteDevicesServiceProvider).list();
    } on DataRefused catch (refusal) {
      if (refusal.code == DataRefusalCode.unavailable) {
        return RemoteDeviceListing.empty;
      }
      rethrow;
    }
  }

  void _schedule(RemoteDeviceListing listing) {
    _poll?.cancel();
    if (listing.isEmpty) return;
    _poll = Timer(kRemoteListPoll, () => unawaited(refresh(force: true)));
  }

  /// Reads again, unless the last reading is under [kRemoteListMinInterval]
  /// old and [force] is not set.
  Future<void> refresh({bool force = false}) async {
    final last = _readAt;
    if (!force &&
        last != null &&
        DateTime.now().difference(last) < kRemoteListMinInterval) {
      return;
    }
    final next = await AsyncValue.guard(_read);
    if (!ref.mounted) return;
    // A failed re-read keeps the last list in sight: each host's own state
    // line says what went wrong with it, and the next poll tries again.
    if (!(next.hasError && state.hasValue)) state = next;
    _schedule(next.value ?? state.value ?? RemoteDeviceListing.empty);
  }
}

/// How often a shown remote screen is taken again ("slow live").
const Duration kRemoteScreenInterval = Duration(milliseconds: 1500);

/// A remote device's screen as last taken, and how the last try went.
class RemoteScreenState {
  const RemoteScreenState({this.shot, this.error, this.busy = false});

  final RemoteScreenshot? shot;

  /// Why the last try failed, in words; null when it worked.
  final String? error;

  /// A tap, key or boot in flight.
  final bool busy;

  RemoteScreenState copyWith({
    RemoteScreenshot? shot,
    String? Function()? error,
    bool? busy,
  }) => RemoteScreenState(
    shot: shot ?? this.shot,
    error: error == null ? this.error : error(),
    busy: busy ?? this.busy,
  );
}

/// One remote device's screen, taken every [kRemoteScreenInterval] after
/// the last one came back while something watches it — the view is only
/// built while its tab is shown, so a hidden tab takes none — and none while
/// its live screen ([remoteLiveScreenProvider]) is shown.
final remoteScreenProvider = NotifierProvider.autoDispose
    .family<RemoteScreen, RemoteScreenState, String>(RemoteScreen.new);

class RemoteScreen extends Notifier<RemoteScreenState> {
  RemoteScreen(this.deviceId);

  final String deviceId;
  Timer? _next;
  var _disposed = false;

  /// Which build a take belongs to: one in flight when the live screen
  /// started must not schedule the next.
  var _generation = 0;

  RemoteDevicesService get _service => ref.read(remoteDevicesServiceProvider);

  @override
  RemoteScreenState build() {
    _disposed = false;
    final generation = ++_generation;
    ref.onDispose(() {
      _disposed = true;
      _next?.cancel();
    });
    final live = ref.watch(
      remoteLiveScreenProvider(deviceId).select((live) => live.isLive),
    );
    if (!live) scheduleMicrotask(() => _take(generation));
    return const RemoteScreenState();
  }

  Future<void> _take(int generation) async {
    bool stale() => _disposed || generation != _generation;
    if (stale()) return;
    try {
      final shot = await _service.screenshot(deviceId);
      if (stale()) return;
      state = state.copyWith(shot: shot, error: () => null);
    } on Object catch (error) {
      if (stale()) return;
      state = state.copyWith(error: () => _words(error));
    }
    _next?.cancel();
    _next = Timer(kRemoteScreenInterval, () => unawaited(_take(generation)));
  }

  /// Runs [action] with the view marked busy; answers why it failed, or null.
  Future<String?> _act(Future<void> Function() action) async {
    state = state.copyWith(busy: true);
    try {
      await action();
      return null;
    } on Object catch (error) {
      return _words(error);
    } finally {
      if (!_disposed) state = state.copyWith(busy: false);
    }
  }

  Future<String?> tap(RemoteDevice device, int x, int y) =>
      _act(() => _service.tap(device, x, y));

  Future<String?> pressKey(RemoteDevice device, RemoteDeviceKey key) =>
      _act(() => _service.pressKey(device, key));

  Future<String?> boot(RemoteDevice device) => _act(() async {
    await _service.boot(device);
    ref.invalidate(remoteDeviceListingProvider);
  });

  /// Saves the picture on screen now — taken afresh while the live screen
  /// shows, as no slow picture is kept then; answers where, or throws.
  Future<String> save(String what) async {
    final shot = state.shot ?? await _service.screenshot(deviceId);
    return _service.saveScreenshot(shot, what);
  }

  static String _words(Object error) => switch (error) {
    FormatException(:final message) =>
      'The picture could not be read: '
          '$message',
    _ => describeFailure(error),
  };
}

/// How a device host's link stands, in a line a person can act on.
String devicePeerStateLine(DevicePeer peer) {
  final host = peer.host;
  final about = [
    if (host != null) _osName(host.os),
    if (host != null) 'Karmashala ${host.version}',
    if (host?.xcode case final xcode?) 'Xcode $xcode',
  ].join(' · ');
  final state = switch (peer.state) {
    DevicePeerState.connected =>
      'connected${peer.route == null ? '' : ' over ${_routeName(peer.route!)}'}',
    DevicePeerState.connecting => 'connecting…',
    DevicePeerState.offline => 'offline',
    DevicePeerState.refused => 'pairing refused — pair it again',
    DevicePeerState.needsUpdate => 'needs an update',
  };
  return [
    state,
    if (peer.detail case final detail? when detail.isNotEmpty) detail,
    if (about.isNotEmpty) about,
  ].join(' · ');
}

String _osName(String os) => switch (os) {
  'macos' => 'macOS',
  'windows' => 'Windows',
  'linux' => 'Linux',
  _ => os,
};

String _routeName(String route) => switch (route) {
  'lan' => 'the local network',
  'tailnet' => 'Tailscale',
  'relay' => 'the relay',
  _ => route,
};
