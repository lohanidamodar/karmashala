import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';

import '../peers/peer_link.dart';
import 'run_streams.dart' show PeerLinkOf;

/// Local listeners for the VM services of apps running on paired machines
/// (docs/design/remote-devices.md P3, §5 step 5). For each remote app a
/// listener on this machine's loopback; each connection it takes is one
/// tunnel through the peer link (`hostRuns.tunnelOpen`, `tunnelWrite`,
/// `tunnelClose`, the [kTunnelBytesStream] stream). DevTools, an IDE,
/// marionette or `flutter attach` here connect to the address
/// [rewrite] answers in place of the app's own, which is the other machine's
/// loopback. A listener lives while its app is listed, and closes when a
/// listing no longer names it ([keepOnly]), when the app is gone, or when
/// the peer drops.
class PeerTunnels {
  PeerTunnels({required PeerLinkOf link, void Function(String message)? log})
    : _link = link,
      _log = log ?? _silent;

  final PeerLinkOf _link;
  final void Function(String message) _log;

  /// By `<peer>/<appId>`.
  final _listeners = <String, _Listener>{};

  /// The remote apps with a listener now, as `<peer>/<appId>`.
  Iterable<String> get listening => _listeners.keys;

  /// The loopback address on this machine for [appId] — [peerId]'s own app
  /// id — whose VM service is at [remote] there: the same scheme and path,
  /// this machine's listener's host and port. Opens the listener once.
  Future<Uri> localUri(String peerId, String appId, Uri remote) async {
    final key = remoteDeviceId(peerId, appId);
    final listener = _listeners[key] ??= _Listener(this, peerId, appId);
    final port = await listener.port;
    return remote.replace(
      host: InternetAddress.loopbackIPv4.address,
      port: port,
    );
  }

  /// [json] — an answer from [peerId]'s flutter_* tools, still in that
  /// machine's own ids — with each app's `vmServiceUri` answered as this
  /// machine's listener for it, and the app's own kept as
  /// `remoteVmServiceUri`. An app is a map holding `vmServiceUri` and its id
  /// (`appId`, or `id` in a listing's rows). A listener that cannot open
  /// leaves the address as it was.
  Future<Object?> rewrite(Object? json, String peerId) async {
    Future<Object?> walk(Object? node) async {
      switch (node) {
        case final Map<Object?, Object?> map:
          final out = <String, Object?>{
            for (final MapEntry(:key, :value) in map.entries)
              '$key': await walk(value),
          };
          final address = map['vmServiceUri'];
          final appId = map['appId'] ?? map['id'];
          final remote = address is String ? Uri.tryParse(address) : null;
          if (remote != null &&
              remote.hasPort &&
              appId is String &&
              appId.isNotEmpty) {
            try {
              final local = await localUri(peerId, appId, remote);
              out['vmServiceUri'] = '$local';
              out['remoteVmServiceUri'] = address;
            } on Object catch (error) {
              _log('tunnel for $peerId/$appId did not open: $error');
            }
          }
          return out;
        case final List<Object?> list:
          return [for (final item in list) await walk(item)];
        default:
          return node;
      }
    }

    return walk(json);
  }

  /// Closes [peerId]'s listeners for every app but [appIds] (its own ids):
  /// a listing no longer names them, so their runs ended.
  Future<void> keepOnly(String peerId, Set<String> appIds) async {
    for (final listener in _listeners.values.toList()) {
      if (listener.peerId == peerId && !appIds.contains(listener.appId)) {
        await listener.close('${listener.appId} is no longer listed');
      }
    }
  }

  /// Closes every listener and tunnel of [peerId].
  Future<void> closePeer(String peerId) => keepOnly(peerId, const <String>{});

  Future<void> close() async {
    for (final listener in _listeners.values.toList()) {
      await listener.close('this server stopped');
    }
  }
}

/// One remote app's listener, and the tunnels its connections opened.
class _Listener {
  _Listener(this._owner, this.peerId, this.appId) {
    port = _bind();
  }

  final PeerTunnels _owner;
  final String peerId;
  final String appId;
  late final Future<int> port;

  ServerSocket? _server;
  StreamSubscription<DevicePeer>? _peerChanges;
  final _tunnels = <_ClientTunnel>{};
  var _closed = false;

  Future<int> _bind() async {
    final ServerSocket server;
    try {
      server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    } on Object {
      await close('its listener could not open');
      rethrow;
    }
    if (_closed) {
      await server.close();
      throw StateError('the listener for $peerId/$appId closed');
    }
    _server = server;
    server.listen(
      _accepted,
      onDone: () => unawaited(close('the listener closed')),
    );
    // The peer dropping ends every run's reach from here: its apps are
    // listed afresh, with new listeners, once it is back.
    final link = _owner._link(peerId);
    _peerChanges = link?.changes.listen((state) {
      if (state.state != DevicePeerState.connected) {
        unawaited(close('${link.peer.name} dropped'));
      }
    }, onDone: () => unawaited(close('${link.peer.name} was removed')));
    return server.port;
  }

  void _accepted(Socket client) {
    if (_closed) {
      client.destroy();
      return;
    }
    final link = _owner._link(peerId);
    if (link == null) {
      client.destroy();
      unawaited(close('no machine "$peerId" is paired any more'));
      return;
    }
    final tunnel = _ClientTunnel(this, link, client);
    _tunnels.add(tunnel);
    unawaited(tunnel.start());
  }

  Future<void> close(String why) async {
    if (_closed) return;
    _closed = true;
    final key = remoteDeviceId(peerId, appId);
    if (identical(_owner._listeners[key], this)) _owner._listeners.remove(key);
    _owner._log('tunnel listener for $peerId/$appId closed: $why');
    await _peerChanges?.cancel();
    for (final tunnel in _tunnels.toList()) {
      await tunnel.shut();
    }
    await _server?.close();
  }
}

/// One connection taken by a listener, carried through the peer link.
class _ClientTunnel {
  _ClientTunnel(this._listener, this._link, this._client);

  final _Listener _listener;
  final PeerLink _link;
  final Socket _client;

  String? _tunnelId;
  StreamSubscription<DataStreamItems>? _fromApp;
  StreamSubscription<Uint8List>? _fromClient;
  var _offset = 0;
  var _closed = false;

  Future<void> start() async {
    final HostTunnelOpened opened;
    try {
      opened = await _link.request(HostRunsTunnelOpen(_listener.appId));
    } on DataRefused catch (error) {
      _listener._owner._log(
        'tunnel to ${_listener.peerId}/${_listener.appId} refused: '
        '${error.message}',
      );
      await shut(remote: false);
      // The app is gone there: nothing more will reach it.
      if (error.code == DataRefusalCode.denied ||
          error.code == DataRefusalCode.notFound) {
        await _listener.close(error.message);
      }
      return;
    } on Object catch (error) {
      _listener._owner._log('tunnel did not open: $error');
      await shut(remote: false);
      return;
    }
    if (_closed) {
      unawaited(_closeRemote(opened.tunnelId));
      return;
    }
    _tunnelId = opened.tunnelId;
    final Stream<DataStreamItems> back;
    try {
      back = _link.openStream(kTunnelBytesStream, opened.tunnelId);
    } on Object {
      await shut();
      return;
    }
    _fromApp = back.listen(
      _fromAppBatch,
      onError: (Object _) => unawaited(shut()),
      onDone: () => unawaited(shut()),
    );
    _fromClient = _client.listen(
      _toApp,
      onError: (Object _) => unawaited(shut()),
      onDone: () => unawaited(shut()),
      cancelOnError: true,
    );
  }

  Future<void> _fromAppBatch(DataStreamItems batch) async {
    if (_closed) return;
    if (batch.dropped > 0) {
      // Bytes were lost on the way: the connection cannot go on.
      await shut();
      return;
    }
    final bytes = BytesBuilder(copy: false);
    for (final item in batch.items) {
      if (item case {'b': final String b}) bytes.add(base64.decode(b));
    }
    if (bytes.isNotEmpty) {
      final subscription = _fromApp;
      subscription?.pause();
      try {
        _client.add(bytes.takeBytes());
        await _client.flush();
      } on Object {
        await shut();
        return;
      } finally {
        if (!_closed) subscription?.resume();
      }
    }
    if (batch.ended != null) await shut(remote: false);
  }

  /// What the client sends, in order: the client is paused until the peer
  /// has taken each piece.
  Future<void> _toApp(Uint8List data) async {
    final id = _tunnelId;
    if (_closed || id == null) return;
    final subscription = _fromClient;
    subscription?.pause();
    try {
      for (var at = 0; at < data.length; at += kHostTunnelChunkBytes) {
        final end = min(at + kHostTunnelChunkBytes, data.length);
        final piece = Uint8List.sublistView(data, at, end);
        await _link.request(
          HostRunsTunnelWrite(
            tunnelId: id,
            offset: _offset,
            base64: base64.encode(piece),
          ),
        );
        _offset += piece.length;
        if (_closed) return;
      }
    } on Object {
      await shut();
      return;
    } finally {
      if (!_closed) subscription?.resume();
    }
  }

  /// Closes the client's connection and the tunnel; with [remote], tells
  /// the peer too.
  Future<void> shut({bool remote = true}) async {
    if (_closed) return;
    _closed = true;
    _listener._tunnels.remove(this);
    final fromApp = _fromApp;
    final fromClient = _fromClient;
    _fromApp = null;
    _fromClient = null;
    _client.destroy();
    final id = _tunnelId;
    if (remote && id != null) await _closeRemote(id);
    await fromApp?.cancel();
    await fromClient?.cancel();
  }

  Future<void> _closeRemote(String id) async {
    try {
      await _link.request(HostRunsTunnelClose(id));
    } on Object {
      // The peer closes it with the stream, or with the link.
    }
  }
}

void _silent(String _) {}
