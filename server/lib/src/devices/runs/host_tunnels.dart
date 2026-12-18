import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';

import '../../data/data_streams.dart';

/// The VM service address of [appId] when it is an app this machine runs
/// for the paired [device] and it has announced one; null otherwise.
typedef TunnelTargetOf = Uri? Function(String device, String appId);

/// Opens the TCP connection a tunnel carries.
typedef TunnelConnect = Future<Socket> Function(InternetAddress host, int port);

/// How long a tunnel may carry nothing either way before it is closed.
const Duration kTunnelIdle = Duration(minutes: 30);

/// The tunnels one peer may hold open at once.
const int kTunnelsPerPeer = 16;

/// The bytes a tunnel's stream hands on before it waits [kTunnelPace]: the
/// stream is sent in batches, and one batch must stay well under the relay's
/// 1 MiB frame once base64 is added.
const int kTunnelWindowBytes = 256 * 1024;

/// How long a tunnel's stream waits once it has handed on
/// [kTunnelWindowBytes]: a little over one batch interval.
const Duration kTunnelPace = Duration(milliseconds: 120);

/// The tunnels this machine holds for its paired peers
/// (docs/design/remote-devices.md P3, §5 step 5): each a TCP connection to
/// the VM service of an app the peer started here, on this machine's
/// loopback only, carried as `hostRuns.tunnelWrite` one way and the
/// [kTunnelBytesStream] stream the other. A tunnel closes when either end
/// does, when its stream is closed, or after [idle] with nothing carried.
class HostTunnels {
  HostTunnels({
    required TunnelTargetOf target,
    TunnelConnect? connect,
    this.idle = kTunnelIdle,
    this.perPeer = kTunnelsPerPeer,
    this.windowBytes = kTunnelWindowBytes,
    this.pace = kTunnelPace,
    Random? random,
  }) : _target = target,
       _connect = connect ?? _socketConnect,
       _random = random ?? Random.secure();

  final TunnelTargetOf _target;
  final TunnelConnect _connect;
  final Duration idle;
  final int perPeer;
  final int windowBytes;
  final Duration pace;
  final Random _random;

  final _open = <String, _Tunnel>{};

  /// The tunnels open now, by id.
  Iterable<String> get openIds => _open.keys;

  /// Answers one tunnel request from the paired [device].
  Future<Object?> handle(HostRunsRequest<Object?> request, String device) =>
      switch (request) {
        HostRunsTunnelOpen(:final appId) => open(device, appId),
        HostRunsTunnelWrite() => write(device, request),
        HostRunsTunnelClose(:final tunnelId) => close(device, tunnelId),
        _ => throw DataRefused.invalid('${request.kind} is not a tunnel'),
      };

  /// Opens a tunnel to [appId]'s VM service for [device].
  Future<HostTunnelOpened> open(String device, String appId) async {
    final uri =
        _target(device, appId.trim()) ??
        (throw DataRefused.denied(
          '"$appId" is not an app this machine runs for yours, or it has not '
          'announced its VM service yet',
        ));
    final host = uri.host;
    final address = host == 'localhost'
        ? InternetAddress.loopbackIPv4
        : InternetAddress.tryParse(host);
    if (address == null || !address.isLoopback || !uri.hasPort) {
      throw DataRefused.denied(
        '$uri is not on this machine\'s loopback: a tunnel reaches only an '
        'app\'s own VM service here',
      );
    }
    final held = _open.values.where((t) => t.device == device).length;
    if (held >= perPeer) {
      throw DataRefused(
        DataRefusalCode.failed,
        'yours holds $held tunnels on this machine already, the most it may; '
        'close one first',
      );
    }
    final Socket socket;
    try {
      socket = await _connect(address, uri.port);
    } on Object catch (error) {
      throw DataRefused(
        DataRefusalCode.failed,
        'could not reach $appId\'s VM service at ${address.address}:'
        '${uri.port}: $error',
      );
    }
    final id = _newId();
    final tunnel = _Tunnel(id, device, socket, this);
    _open[id] = tunnel;
    tunnel.touch();
    return HostTunnelOpened(id);
  }

  /// Hands one write's bytes to the app's connection, in order.
  Future<DataAck> write(String device, HostRunsTunnelWrite request) async {
    final tunnel = _own(device, request.tunnelId);
    final Uint8List bytes;
    try {
      bytes = base64.decode(request.base64);
    } on FormatException {
      throw DataRefused.invalid('the bytes are not base64');
    }
    if (bytes.length > kHostTunnelChunkBytes) {
      throw DataRefused.invalid(
        'a write carries at most $kHostTunnelChunkBytes bytes; this one '
        '${bytes.length}',
      );
    }
    await tunnel.write(request.offset, bytes);
    return const DataAck();
  }

  /// Closes [tunnelId]; one already closed is not an error.
  Future<DataAck> close(String device, String tunnelId) async {
    final tunnel = _open[tunnelId];
    if (tunnel == null) return const DataAck();
    if (tunnel.device != device) {
      throw DataRefused.denied('no tunnel "$tunnelId" is yours');
    }
    tunnel.shut('the other machine closed the tunnel');
    return const DataAck();
  }

  /// Why [device] may not follow tunnel [key]'s bytes, or null.
  String? followRefusal(String device, String key) =>
      _open[key]?.device == device ? null : 'no tunnel "$key" is yours';

  /// [kTunnelBytesStream]: the app's bytes on a tunnel, by its id. Who may
  /// follow which is [followRefusal]'s to say, before this is asked.
  late final DataStreamSource source = _TunnelBytesSource(this);

  /// Closes every tunnel.
  void closeAll() {
    for (final tunnel in _open.values.toList()) {
      tunnel.shut('this machine closed its tunnels');
    }
  }

  _Tunnel _own(String device, String tunnelId) {
    final tunnel = _open[tunnelId];
    if (tunnel == null || tunnel.device != device) {
      throw DataRefused.notFound(
        'no tunnel "$tunnelId" is open for yours: it closed, or never was',
      );
    }
    return tunnel;
  }

  String _newId() {
    final bytes = List<int>.generate(12, (_) => _random.nextInt(256));
    return 't${base64Url.encode(bytes).replaceAll('=', '')}';
  }

  static Future<Socket> _socketConnect(InternetAddress host, int port) =>
      Socket.connect(host, port, timeout: const Duration(seconds: 10));
}

class _TunnelBytesSource implements DataStreamSource {
  _TunnelBytesSource(this._tunnels);

  final HostTunnels _tunnels;

  @override
  DataStreamFeed open(String key) {
    final tunnel =
        _tunnels._open[key] ??
        (throw DataRefused.notFound(
          'no tunnel "$key" is open: it closed, or never was',
        ));
    return DataStreamFeed(const [], tunnel.follow());
  }
}

/// One open tunnel: the app's connection, the bytes written to it so far,
/// and its one stream back.
class _Tunnel {
  _Tunnel(this.id, this.device, this._socket, this._owner);

  final String id;
  final String device;
  final Socket _socket;
  final HostTunnels _owner;

  var _written = 0;
  Future<void> _writing = Future.value();
  var _closed = false;
  StreamController<Object?>? _out;
  StreamSubscription<Uint8List>? _reading;
  Timer? _idle;
  Timer? _paced;
  var _window = 0;

  void touch() {
    _idle?.cancel();
    _idle = Timer(
      _owner.idle,
      () => shut(
        'the tunnel carried nothing for ${_owner.idle.inMinutes} minutes',
      ),
    );
  }

  /// [bytes] to the app once every earlier write is: [offset] must be the
  /// count written before them.
  Future<void> write(int offset, Uint8List bytes) {
    final done = _writing.then((_) async {
      if (_closed) {
        throw DataRefused.notFound('tunnel "$id" closed');
      }
      if (offset != _written) {
        throw DataRefused.invalid(
          'tunnel "$id" has taken $_written bytes; this write starts at '
          '$offset',
        );
      }
      _written += bytes.length;
      touch();
      try {
        _socket.add(bytes);
        await _socket.flush();
      } on Object catch (error) {
        shut('the app\'s connection failed: $error');
        throw DataRefused(
          DataRefusalCode.failed,
          'tunnel "$id": the app\'s connection failed: $error',
        );
      }
    });
    // The next write waits for this one, whatever became of it.
    _writing = done.then((_) {}, onError: (Object _) {});
    return done;
  }

  /// The app's bytes as stream items; followed once.
  Stream<Object?> follow() {
    if (_out != null) {
      throw DataRefused.denied('tunnel "$id" is followed already');
    }
    late final StreamController<Object?> out;
    out = _out = StreamController<Object?>(
      onListen: () {
        if (_closed) {
          out.addError(const DataStreamEnded('the tunnel closed'));
          unawaited(out.close());
          return;
        }
        _reading = _socket.listen(
          _received,
          onError: (Object error) =>
              shut('the app\'s connection failed: $error'),
          onDone: () => shut('the app closed the connection'),
          cancelOnError: true,
        );
      },
      onCancel: () => shut('the other machine stopped following the tunnel'),
    );
    return out.stream;
  }

  void _received(Uint8List data) {
    final out = _out;
    if (out == null || out.isClosed) return;
    touch();
    for (var at = 0; at < data.length; at += kHostTunnelChunkBytes) {
      final end = min(at + kHostTunnelChunkBytes, data.length);
      out.add({'b': base64.encode(Uint8List.sublistView(data, at, end))});
    }
    _window += data.length;
    if (_window >= _owner.windowBytes) {
      _window = 0;
      final reading = _reading;
      if (reading == null || reading.isPaused) return;
      reading.pause();
      _paced = Timer(_owner.pace, () {
        if (!_closed) reading.resume();
      });
    }
  }

  void shut(String words) {
    if (_closed) return;
    _closed = true;
    _owner._open.remove(id);
    _idle?.cancel();
    _paced?.cancel();
    final reading = _reading;
    _reading = null;
    unawaited(reading?.cancel());
    _socket.destroy();
    final out = _out;
    if (out != null && !out.isClosed && out.hasListener) {
      out.addError(DataStreamEnded(words));
      unawaited(out.close());
    }
  }
}
