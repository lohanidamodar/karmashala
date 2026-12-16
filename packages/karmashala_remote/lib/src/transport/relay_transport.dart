/// The relay client, used unchanged by both ends: each opens an outbound
/// WebSocket to `wss://<relay>/v1/<rendezvous>` and the relay pairs them.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:karmashala_relay_protocol/karmashala_relay_protocol.dart';

import '../protocol.dart';
import 'remote_transport.dart';

/// How often the client pings the relay, so a dead link is noticed rather than
/// waiting on a TCP timeout. Also what keeps a mobile NAT binding alive.
const Duration kDefaultHeartbeat = Duration(seconds: 25);

/// How long one connection attempt may take before it counts as failed.
const Duration kDefaultConnectTimeout = Duration(seconds: 15);

/// A log line with what a relay URL must not leave behind taken out: a box
/// relay's access token (`/k/<token>`) and the rendezvous id (`/v1/<id>`).
/// `dart:io` quotes the whole URL when an upgrade is refused.
String scrubRelayLog(String message) => message
    .replaceAll(_tokenInPath, '/k/…')
    .replaceAll(_rendezvousInPath, '/v1/…');

final RegExp _tokenInPath = RegExp(
  '/$kRelayAccessTokenSegment/[A-Za-z0-9_-]{16,}',
);
final RegExp _rendezvousInPath = RegExp(
  '/$kRelayApiVersion/[0-9a-f]{${kRendezvousIdBytes * 2}}',
);

/// An outbound WebSocket to a relay rendezvous, with reconnect and heartbeat.
class RelayTransport extends ReconnectingTransport {
  RelayTransport({
    required this.endpoint,
    this.heartbeat = kDefaultHeartbeat,
    this.connectTimeout = kDefaultConnectTimeout,
    this.keepAlive = false,
    this.keepAliveInterval = kRelayPingInterval,
    super.backoff,
    super.maxQueuedFrames,
    super.maxQueuedBytes,
    super.stableAfter,
    void Function(String message)? onLog,
  }) : super(
         // Every line this transport or its base writes: a failed dial's
         // exception quotes the URL, and the URL holds two things no log may.
         onLog: onLog == null ? null : (line) => onLog(scrubRelayLog(line)),
       );

  /// Builds the transport for [rendezvous] on [relay] and starts connecting.
  factory RelayTransport.connect({
    required Uri relay,
    required RendezvousId rendezvous,
    Duration heartbeat = kDefaultHeartbeat,
    Duration connectTimeout = kDefaultConnectTimeout,
    bool keepAlive = false,
    Backoff? backoff,
    int maxQueuedFrames = 256,
    void Function(String message)? onLog,
  }) => RelayTransport(
    endpoint: endpointFor(relay, rendezvous),
    heartbeat: heartbeat,
    connectTimeout: connectTimeout,
    keepAlive: keepAlive,
    backoff: backoff,
    maxQueuedFrames: maxQueuedFrames,
    onLog: onLog,
  )..start();

  /// The full `ws(s)://…/v1/<rendezvous>` URL both ends meet on.
  final Uri endpoint;
  final Duration heartbeat;
  final Duration connectTimeout;

  /// Whether this end is a **listener**: one that waits at the rendezvous for
  /// a peer that may be hours away, as the host does for each paired device.
  /// It sends the relay heartbeat ([kRelayPing]) so the relay keeps it past
  /// the lone timeout instead of sending it away every two minutes to dial
  /// straight back — which, across a host's listeners, was a connection every
  /// few seconds all day to a relay nobody was using.
  ///
  /// Off for an end that dials because it expects its peer now (the phone, a
  /// desktop client): alone, it should hear `kCloseNoPeer`, not wait.
  final bool keepAlive;

  /// How often a listener pings.
  final Duration keepAliveInterval;

  /// The live socket. `dart:io`'s [WebSocket] rather than a `WebSocketChannel`
  /// wrapper: closing the wrapper's sink does **not** close the socket, and a
  /// listener the relay still counts is what wedges a re-registration.
  WebSocket? _socket;

  /// Maps a relay base URL onto the rendezvous path, upgrading http(s) to ws(s).
  static Uri endpointFor(Uri relay, RendezvousId rendezvous) {
    final scheme = switch (relay.scheme) {
      'https' || 'wss' => 'wss',
      'http' || 'ws' => 'ws',
      final other => throw TransportException('unusable relay scheme: $other'),
    };
    return relay.replace(
      scheme: scheme,
      path: joinRelayPath(relay.path, rendezvousPath(rendezvous.value)),
    );
  }

  /// The code the relay last hung up with, or null while none has been seen.
  /// [kCloseNoPeer] means "nobody else was ever there" — a different thing
  /// to tell a user than "the network failed".
  int? get lastCloseCode => _lastCloseCode;
  int? _lastCloseCode;

  /// Whether the last attempt found the rendezvous already holding two
  /// sockets. For an end that dials its peer that is usually its own last
  /// socket, dead without the relay having noticed: asking here again is
  /// refused until it does, which can take minutes.
  bool get rendezvousBusy => _rendezvousBusy;
  bool _rendezvousBusy = false;

  @override
  Future<void> connectOnce() async {
    _rendezvousBusy = false;
    // `.timeout()` cancels nothing: a socket that opens after it fired would
    // hold the rendezvous generation for a transport that has moved on.
    final pending = WebSocket.connect(endpoint.toString());
    final WebSocket socket;
    try {
      socket = await pending.timeout(connectTimeout);
    } on TimeoutException {
      unawaited(
        pending.then<void>(
          (late) => late.close(WebSocketStatus.goingAway, 'timed out'),
          onError: (Object _) {},
        ),
      );
      rethrow;
    } on WebSocketException catch (error) {
      _rendezvousBusy = error.httpStatusCode == RelayStatus.rendezvousBusy;
      rethrow;
    }
    socket.pingInterval = heartbeat;
    // Closed while this dial was in flight: `abort()` had no socket to close,
    // so the connection would come up after the transport was gone and hold the
    // rendezvous, and the relay would pair the next listener with that orphan.
    if (state == TransportState.closed) {
      await socket.close(WebSocketStatus.goingAway, 'closing');
      return;
    }
    _socket = socket;
    onConnected();

    // The relay heartbeat, for a listener. A relay that predates it answers
    // nothing and holds the ping as a frame for the peer, so the first one
    // unanswered is the last one sent on this connection.
    var answered = true;
    Timer? pinger;
    void ping() {
      // Closing: `abort()` shut the socket and its done event is still on
      // its way. Adding to a closed sink throws, and `readyState` still
      // reads open until the far end has said goodbye too.
      if (!identical(_socket, socket)) {
        pinger?.cancel();
        return;
      }
      if (!answered) {
        pinger?.cancel();
        onLog?.call('this relay does not answer the heartbeat; not pinging');
        return;
      }
      answered = false;
      socket.add(kRelayPing);
    }

    if (keepAlive) {
      ping();
      pinger = Timer.periodic(keepAliveInterval, (_) => ping());
    }

    final ended = Completer<void>();
    final subscription = socket.listen(
      (Object? message) {
        // Anything that arrives is proof of life. `dart:io` counts only the
        // pong, and on a slow link that waits behind all the relay is still
        // sending: without this a long download hangs its own link up.
        socket.pingInterval = heartbeat;
        if (message is List<int>) {
          onFrame(Uint8List.fromList(message));
        } else if (message == kRelayPong) {
          answered = true;
        } else if (message == kRelayPing) {
          // The peer's heartbeat, passed on by a relay that predates it.
        } else {
          // Sealed frames are always binary; anything else is not our peer.
          onLog?.call('ignored a non-binary relay message');
        }
      },
      onError: (Object error) {
        onLog?.call('relay stream failed: $error');
        if (!ended.isCompleted) ended.complete();
      },
      onDone: () {
        if (!ended.isCompleted) ended.complete();
      },
      cancelOnError: true,
    );

    await ended.future;
    pinger?.cancel();
    await subscription.cancel();
    _socket = null;
    _lastCloseCode = socket.closeCode;
    _rendezvousBusy = socket.closeCode == kCloseBusy;
    onLog?.call('relay closed the connection (${socket.closeCode})');
  }

  @override
  bool writeFrame(Uint8List frame) {
    final socket = _socket;
    if (socket == null) return false;
    socket.add(frame);
    return true;
  }

  /// Closes the socket itself with an explicit code, so the relay frees the
  /// rendezvous immediately and the next listener can take it.
  @override
  Future<void> abort() async {
    final socket = _socket;
    _socket = null;
    await socket?.close(WebSocketStatus.goingAway, 'closing');
  }
}
