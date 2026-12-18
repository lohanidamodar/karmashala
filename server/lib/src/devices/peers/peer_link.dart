import 'dart:async';

import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_host_protocol/host_access.dart';
import 'package:karmashala_host_protocol/protocol.dart'
    show ProtocolErrorCode, kProtocolVersion;
import 'package:karmashala_remote/client.dart';

import '../../client/host_data_link.dart';
import 'device_peer_store.dart';

/// One live connection to a peer's server: the data API on its host link,
/// and where it runs.
abstract interface class PeerSession {
  /// Sends [request] and answers its result; throws [DataRefused].
  Future<R> send<R>(DataRequest<R> request);

  /// Follows the peer's stream [source] at [key] (`dataStreamOpen`): its
  /// batches as the peer sends them, the last carrying `ended`. Cancelling
  /// closes it there.
  Stream<DataStreamItems> openStream(String source, String key);

  /// `lan` or `relay`, as the link last said.
  String? get route;

  /// Completes once the link is over, from either side.
  Future<void> get done;

  /// True when the link's socket dropped and the link is held for a resume
  /// — nothing sent then is answered until it resumes, which may be never —
  /// and false once it has resumed.
  Stream<bool> get held;

  Future<void> close();
}

/// Opens a session to [peer] with [pairing]. Throws
/// [DesktopConnectException] (`refused` when the server said no),
/// [HostLinkException] (with [ProtocolErrorCode.protocolMismatch] for a
/// server of another protocol), or anything else for "not reachable".
typedef PeerConnector =
    Future<PeerSession> Function(
      DevicePeerRecord peer,
      CompanionPairing pairing,
    );

/// How long to wait before dialling an offline peer again, step by step;
/// the last repeats.
const List<Duration> kPeerRedialDelays = [
  Duration(seconds: 1),
  Duration(seconds: 2),
  Duration(seconds: 5),
  Duration(seconds: 10),
  Duration(seconds: 30),
  Duration(minutes: 1),
];

/// How long a peer of another protocol waits before it is dialled again: it
/// may have been updated meanwhile.
const Duration kPeerNeedsUpdateRedial = Duration(minutes: 5);

/// How long one `hostDevices.list` answer is reused: `list_devices` is
/// asked in bursts, and each answer runs adb and simctl over there.
const Duration kPeerListingFresh = Duration(seconds: 5);

/// The keepalive and resume features a server announces in its welcome
/// (`server/lib/src/serve/server_features.dart`).
const String _kResumeFeature = 'link.resume';
const String _kPromoteFeature = 'link.promote';
const String _kKeepaliveFeature = 'link.keepalive';

/// The live link to one machine this server uses devices on: dialled with
/// the desktop client's dialer, kept up with backoff, and asked
/// `hostDevices.*`. A refused pairing is never dialled again; a server of
/// another protocol is [DevicePeerState.needsUpdate] and dialled again
/// rarely.
class PeerLink {
  PeerLink({
    required this.peer,
    required this.connect,
    required this.pairing,
    this.redialDelays = kPeerRedialDelays,
    this.needsUpdateRedial = kPeerNeedsUpdateRedial,
    this.listingFresh = kPeerListingFresh,
    DateTime Function()? now,
    void Function(String message)? log,
    Duration Function(DataRequest<Object?> request)? requestTimeout,
  }) : _now = now ?? DateTime.now,
       _requestTimeout = requestTimeout ?? peerRequestTimeout,
       _log = log ?? _silent,
       _state = DevicePeer(
         id: peer.id,
         name: peer.name,
         state: DevicePeerState.connecting,
       );

  final DevicePeerRecord peer;
  final PeerConnector connect;

  /// The pairing record, read afresh for every dial: each dial moves its
  /// generation on and may learn routes.
  final Future<CompanionPairing?> Function() pairing;

  final List<Duration> redialDelays;
  final Duration needsUpdateRedial;
  final Duration listingFresh;
  final DateTime Function() _now;
  final void Function(String message) _log;

  /// How long a request may wait for its answer ([peerRequestTimeout]).
  final Duration Function(DataRequest<Object?> request) _requestTimeout;

  DevicePeer _state;
  PeerSession? _session;
  bool _closed = false;
  bool _running = false;
  Completer<void>? _wake;
  final _settled = Completer<void>();
  final _changes = StreamController<DevicePeer>.broadcast();

  ({DateTime at, HostDeviceInventory inventory})? _listing;
  Future<HostDeviceInventory>? _listing$;

  String get id => peer.id;

  /// How the link stands now.
  DevicePeer get state => _state;

  /// Every change of [state].
  Stream<DevicePeer> get changes => _changes.stream;

  bool get isConnected => _state.state == DevicePeerState.connected;

  /// Completes once the first dial has an outcome: connected, refused,
  /// needs an update, or offline.
  Future<void> get firstOutcome => _settled.future;

  /// Starts the dial loop, once.
  void start() {
    if (_running || _closed) return;
    _running = true;
    unawaited(_loop());
  }

  /// Dials now rather than at the end of the current wait.
  void redial() => _wake?.complete();

  Future<void> _loop() async {
    var failures = 0;
    while (!_closed) {
      _set(state: DevicePeerState.connecting, detail: _state.detail);
      final record = await pairing();
      if (record == null) {
        _set(
          state: DevicePeerState.refused,
          detail: 'Its pairing record is missing; pair it again.',
        );
        _settle();
        return;
      }
      Duration wait;
      try {
        final session = await connect(peer, record);
        if (_closed) {
          await session.close();
          return;
        }
        _session = session;
        failures = 0;
        _set(
          state: DevicePeerState.connected,
          route: session.route,
          lastSeenAt: _now(),
        );
        _log('device peer ${peer.id}: connected over ${session.route}');
        _settle();
        // What it says of itself, for the peers list; a failure here is
        // the next list's to report.
        unawaited(list().then((_) {}, onError: (Object _) {}));
        // A link held for a resume answers nothing: the peer is offline
        // until it resumes, so a call is refused at once rather than waiting
        // on an answer that may never come (a revoked pairing's never does).
        final holds = session.held.listen((held) {
          if (_closed || !identical(_session, session)) return;
          _listing = null;
          if (held) {
            _set(
              state: DevicePeerState.offline,
              detail: 'The link to ${peer.name} dropped; resuming it.',
            );
            _log('device peer ${peer.id}: link held for a resume');
          } else {
            _set(
              state: DevicePeerState.connected,
              route: session.route,
              lastSeenAt: _now(),
            );
            _log('device peer ${peer.id}: link resumed');
          }
        });
        await session.done;
        await holds.cancel();
        _session = null;
        _listing = null;
        if (_closed) return;
        _set(
          state: DevicePeerState.offline,
          detail: 'The link to ${peer.name} dropped; dialling it again.',
        );
        _log('device peer ${peer.id}: link dropped');
        wait = redialDelays.first;
      } on DesktopConnectException catch (error) {
        if (error.refused) {
          _set(
            state: DevicePeerState.refused,
            detail:
                '${peer.name} refused this pairing (${error.message}). Pair '
                'it again with a code from `karmashala_host pair --grants '
                'device_host` there.',
          );
          _log('device peer ${peer.id}: refused');
          _settle();
          return;
        }
        wait = _offline(error.message, failures++);
      } on HostLinkException catch (error) {
        if (error.code == ProtocolErrorCode.protocolMismatch) {
          _set(
            state: DevicePeerState.needsUpdate,
            detail:
                'Update Karmashala on ${peer.name} — or here — so both speak '
                'the same protocol (this server speaks $kProtocolVersion): '
                '${error.message}',
          );
          _log('device peer ${peer.id}: protocol mismatch');
          _settle();
          wait = needsUpdateRedial;
        } else {
          wait = _offline(error.message, failures++);
        }
      } on Object catch (error) {
        wait = _offline('$error', failures++);
      }
      if (_closed) return;
      await _sleep(wait);
    }
  }

  Duration _offline(String why, int failures) {
    _set(
      state: DevicePeerState.offline,
      detail: '${peer.name} is not reachable: $why',
    );
    _log('device peer ${peer.id}: offline ($why)');
    _settle();
    return redialDelays[failures.clamp(0, redialDelays.length - 1)];
  }

  Future<void> _sleep(Duration wait) async {
    final wake = _wake = Completer<void>();
    final timer = Timer(wait, () {
      if (!wake.isCompleted) wake.complete();
    });
    await wake.future;
    timer.cancel();
    _wake = null;
  }

  void _settle() {
    if (!_settled.isCompleted) _settled.complete();
  }

  void _set({
    required DevicePeerState state,
    String? detail,
    String? route,
    DateTime? lastSeenAt,
    HostMachine? host,
  }) {
    _state = DevicePeer(
      id: peer.id,
      name: peer.name,
      state: state,
      detail: state == DevicePeerState.connected ? null : detail,
      route: state == DevicePeerState.connected ? route : null,
      host: host ?? _state.host,
      lastSeenAt: lastSeenAt ?? _state.lastSeenAt,
    );
    if (!_changes.isClosed) _changes.add(_state);
  }

  void _seen({HostMachine? host}) => _set(
    state: _state.state,
    detail: _state.detail,
    route: _state.route,
    lastSeenAt: _now(),
    host: host,
  );

  PeerSession _live() {
    final session = _session;
    if (session == null || !isConnected) {
      throw PeerUnavailable(
        _state.detail ?? '${peer.name} is not connected.',
        peer: _state,
      );
    }
    return session;
  }

  /// Its devices, reused for [listingFresh]; one request in flight at most.
  Future<HostDeviceInventory> list() {
    final cached = _listing;
    if (cached != null && _now().difference(cached.at) < listingFresh) {
      return Future.value(cached.inventory);
    }
    return _listing$ ??= () async {
      try {
        final inventory = await _answered(_live(), const HostDevicesList());
        _listing = (at: _now(), inventory: inventory);
        _seen(host: inventory.host);
        return inventory;
      } finally {
        _listing$ = null;
      }
    }();
  }

  /// Runs [tool] there with its own device ids in [arguments], and answers
  /// what its tool answered.
  Future<Object?> call(String tool, Map<String, Object?> arguments) async {
    final answer = await _answered(
      _live(),
      HostDeviceCall(tool: tool, arguments: arguments),
    );
    _seen();
    // A device that booted or stopped changes the listing.
    _listing = null;
    return answer;
  }

  /// Follows its stream [source] at its own [key] (a live screen,
  /// [kDeviceScreenStream]), batches passed through unchanged. Throws
  /// [PeerUnavailable] at once when the peer is not connected; the link
  /// dropping later ends the stream with the link's reason.
  Stream<DataStreamItems> openStream(String source, String key) {
    final stream = _live().openStream(source, key);
    _seen();
    return stream;
  }

  /// Sends [request] to the peer and answers its result. A peer that is not
  /// connected is refused `unavailable` in the words of its state; the
  /// peer's own refusals come back unchanged.
  Future<R> request<R>(DataRequest<R> request) async {
    final PeerSession session;
    try {
      session = _live();
    } on PeerUnavailable catch (error) {
      throw DataRefused.unavailable(error.message);
    }
    final answer = await _answered(session, request);
    _seen();
    return answer;
  }

  /// Hands [touches] to its live screen of its own device [deviceId].
  Future<void> touch(String deviceId, List<DeviceTouch> touches) async {
    await _answered(
      _live(),
      HostDeviceTouch(deviceId: deviceId, touches: touches),
    );
  }

  /// [request]'s answer from [session], or a refusal naming this peer when
  /// none comes within its timeout ([peerRequestTimeout]): a peer that is connected but
  /// never answers must not hold a tool call for ever.
  Future<R> _answered<R>(PeerSession session, DataRequest<R> request) {
    final limit = _requestTimeout(request);
    return session
        .send(request)
        .timeout(
          limit,
          onTimeout: () => throw DataRefused.unavailable(
            '${peer.name} did not answer ${request.kind} within '
            '${limit.inSeconds} s; it may be busy or stuck. Try again, or '
            'check the Karmashala server on that machine.',
          ),
        );
  }

  /// Stops dialling and closes the link.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _wake?.complete();
    final session = _session;
    _session = null;
    _settle();
    await session?.close();
    await _changes.close();
  }
}

/// A peer that cannot be asked now; [message] names it and why.
class PeerUnavailable implements Exception {
  const PeerUnavailable(this.message, {required this.peer});

  final String message;
  final DevicePeer peer;

  @override
  String toString() => message;
}

/// The connector `serve` uses: [dialer] over the pairing's routes (its
/// typed address, the LAN address it announced, its relays — sealed end to
/// end), `host.attach`, then `hello` and the data API on the host link.
PeerConnector dialPeerWith(
  DesktopServerDialer dialer, {
  String clientId = 'karmashala-device-peer',
}) => (peer, pairing) async {
  String? route;
  HostClientLink? opened;
  bool offers(String feature) =>
      opened?.welcome.features.contains(feature) ?? false;
  final held = StreamController<bool>.broadcast(sync: true);
  final sealed = await dialer.dial(
    pairing,
    resumeOffered: () => offers(_kResumeFeature),
    onHeld: (on) {
      if (!held.isClosed) held.add(on);
    },
    promoteOffered: () => offers(_kPromoteFeature),
    keepaliveOffered: () => offers(_kKeepaliveFeature),
    onRoute: (relay) => route = relay == null ? 'lan' : 'relay',
  );
  final HostClientLink link;
  try {
    link = opened = await HostClientLink.open(
      SealedHostChannel(sealed),
      clientId: clientId,
      features: 0,
    );
  } on Object {
    sealed.close('the peer link did not open');
    unawaited(held.close());
    rethrow;
  }
  unawaited(link.done.whenComplete(held.close));
  return _DialledPeer(link, HostDataLink.onLink(link), () => route, held);
};

class _DialledPeer implements PeerSession {
  _DialledPeer(this._link, this._data, this._route, this._held);

  final HostClientLink _link;
  final HostDataLink _data;
  final String? Function() _route;
  final StreamController<bool> _held;

  @override
  Stream<bool> get held => _held.stream;

  @override
  Future<R> send<R>(DataRequest<R> request) async =>
      (await _data.send(request)).value;

  @override
  Stream<DataStreamItems> openStream(String source, String key) =>
      _data.openStream(source, key);

  @override
  String? get route => _route();

  @override
  Future<void> get done => _link.done;

  @override
  Future<void> close() async {
    await _data.close();
    await _link.close();
  }
}

void _silent(String _) {}

/// How long a peer is given to answer [request] before the call is refused:
/// long for what builds, boots or installs, short for what only reads.
Duration peerRequestTimeout(DataRequest<Object?> request) => switch (request) {
  HostRunsFlutterRun() => const Duration(minutes: 15),
  HostRunsSyncCommit() => const Duration(minutes: 5),
  HostDeviceCall(:final tool)
      when tool == 'device_boot' || tool == 'device_install_app' =>
    const Duration(minutes: 10),
  HostDevicesList() || HostDeviceTouch() => const Duration(seconds: 30),
  _ => const Duration(minutes: 2),
};
