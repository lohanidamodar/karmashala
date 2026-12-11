import 'dart:async';

import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_devices/karmashala_devices.dart'
    show DeviceGestureSink, DeviceRefusal;

import '../data/data_streams.dart';
import 'peers/peer_link.dart';

/// One device's live picture as a producer gives it: its items (a
/// [DeviceScreenFormat] before the first frame and on every change, then
/// [DeviceScreenFrame]s) and where its touches go.
abstract interface class LiveScreen {
  /// Ends when the picture does; an error before the end says why.
  Stream<DeviceScreenItem> get items;

  /// Where touches go, or null when this picture takes none.
  DeviceGestureSink? get gestures;

  Future<void> stop();
}

/// Starts [deviceId]'s live picture on this machine, or throws why not —
/// best as a [LiveScreenRefused] in words a person can act on.
typedef LiveScreenStarter = Future<LiveScreen> Function(String deviceId);

/// Why a live picture cannot be shown, in words.
final class LiveScreenRefused implements Exception {
  const LiveScreenRefused(this.message);

  final String message;

  @override
  String toString() => message;
}

/// How long a live picture keeps running after its last viewer leaves: a
/// viewer that reopens (a tab switch, a redial) finds it still warm.
const Duration kLiveScreenGrace = Duration(seconds: 5);

/// How many frames after a keyframe are kept for a viewer that joins late,
/// so it decodes from the keyframe up to now. Past it, the cache is dropped
/// and a late viewer waits for the next keyframe (one a second from scrcpy).
const int kLiveScreenGopLimit = 240;

/// The live screens this server serves (docs/design/remote-devices.md, P2):
/// the [kDeviceScreenStream] source. One live picture per device, started
/// by its first viewer and fanned out to every viewer, stopped [grace]
/// after the last leaves. A viewer starts with the current format and the
/// frames since the last keyframe, so it can decode at once.
///
/// A key `<peer>/<id>` is relayed: the peer's own stream of `<id>`, items
/// passed through unchanged. Touches follow the same split ([touch]).
class DeviceScreens implements DataStreamSource {
  DeviceScreens({
    required LiveScreenStarter start,
    PeerLink? Function(String peerId)? peer,
    this.grace = kLiveScreenGrace,
    this.gopLimit = kLiveScreenGopLimit,
    void Function(String message)? log,
  }) : _start = start,
       _peer = peer,
       _log = log ?? _silent;

  final LiveScreenStarter _start;
  final PeerLink? Function(String peerId)? _peer;
  final Duration grace;
  final int gopLimit;
  final void Function(String message) _log;
  final _screens = <String, _Screen>{};
  var _closed = false;

  /// The devices with a live picture running now (for tests and logs).
  Iterable<String> get running => _screens.keys;

  @override
  DataStreamFeed open(String key) {
    if (_closed) {
      throw const DataRefused.unavailable('this server is shutting down');
    }
    final remote = splitRemoteDeviceId(key);
    if (remote != null) return _relay(remote.peerId, remote.localId);
    final running = _screens[key];
    if (running != null) return running.join();
    // Joined before it starts, so a start that fails at once still reaches
    // this viewer with its words.
    final screen = _screens[key] = _Screen(this, key);
    final feed = screen.join();
    unawaited(screen.start());
    return feed;
  }

  /// Hands [touches] to [deviceId]'s live picture, in order. A `<peer>/<id>`
  /// goes to that peer as its own id — unless [fromPeer]: a peer names this
  /// machine's devices only, so nothing chains across machines. Refused
  /// `unavailable` when no live picture of the device is open.
  Future<void> touch(
    String deviceId,
    List<DeviceTouch> touches, {
    bool fromPeer = false,
  }) async {
    final remote = splitRemoteDeviceId(deviceId);
    if (remote != null) {
      if (fromPeer) {
        throw DataRefused.denied(
          '$deviceId is a device on another machine: this machine drives its '
          'own devices only',
        );
      }
      final link = _linkFor(remote.peerId);
      try {
        await link.touch(remote.localId, touches);
      } on PeerUnavailable catch (error) {
        throw DataRefused.unavailable(error.message);
      }
      return;
    }
    final sink = _screens[deviceId]?.live?.gestures;
    if (sink == null) {
      throw DataRefused.unavailable(
        _screens.containsKey(deviceId)
            ? 'the live screen of $deviceId takes no touches'
            : 'no live screen of $deviceId is open',
      );
    }
    for (final touch in touches) {
      switch (touch.kind) {
        case DeviceTouchKind.down:
          sink.pointerDown(touch.pointer, touch.fx, touch.fy);
        case DeviceTouchKind.move:
          sink.pointerMove(touch.pointer, touch.fx, touch.fy);
        case DeviceTouchKind.up:
          sink.pointerUp(touch.pointer, touch.fx, touch.fy, touch.held);
        case DeviceTouchKind.cancel:
          sink.pointerCancel(touch.pointer);
      }
    }
  }

  /// Stops every live picture; their viewers are told the server is
  /// shutting down.
  Future<void> close() async {
    _closed = true;
    final screens = [..._screens.values];
    _screens.clear();
    await Future.wait([
      for (final screen in screens) screen.end('this server is shutting down'),
    ]);
  }

  PeerLink _linkFor(String peerId) =>
      _peer?.call(peerId) ??
      (throw DataRefused.notFound(
        'No machine "$peerId" is paired for devices.',
      ));

  DataStreamFeed _relay(String peerId, String localId) {
    final link = _linkFor(peerId);
    final Stream<DataStreamItems> upstream;
    try {
      upstream = link.openStream(kDeviceScreenStream, localId);
    } on PeerUnavailable catch (error) {
      throw DataRefused.unavailable(error.message);
    }
    return DataStreamFeed(const [], relayScreen(upstream, link.peer.name));
  }

  static void _silent(String _) {}
}

/// [upstream] — a peer's [kDeviceScreenStream] batches — as one live
/// stream of its items, unchanged. Items the peer dropped leave a gap no
/// decoder can bridge, so after one the frames up to the next keyframe are
/// held back. The end is the peer's own words, after [peerName].
Stream<Object?> relayScreen(Stream<DataStreamItems> upstream, String peerName) {
  late final StreamController<Object?> out;
  StreamSubscription<DataStreamItems>? subscription;
  var awaitKeyframe = false;

  void finish(String words) {
    if (out.isClosed) return;
    out.addError(DataStreamEnded(words));
    unawaited(out.close());
    unawaited(subscription?.cancel());
    subscription = null;
  }

  out = StreamController<Object?>(
    onListen: () {
      subscription = upstream.listen(
        (batch) {
          if (out.isClosed) return;
          if (batch.dropped > 0) awaitKeyframe = true;
          for (final item in batch.items) {
            if (item is Map && item['t'] == 'frame') {
              if (item['k'] == true) {
                awaitKeyframe = false;
              } else if (awaitKeyframe) {
                continue;
              }
            }
            out.add(item);
          }
          final ended = batch.ended;
          if (ended != null) finish('$peerName: $ended');
        },
        onError: (Object error) => finish(
          '$peerName: ${error is DataRefused ? error.message : error}',
        ),
        onDone: () => finish('The link to $peerName closed.'),
      );
    },
    onCancel: () async {
      final open = subscription;
      subscription = null;
      await open?.cancel();
    },
  );
  return out.stream;
}

/// One device's live picture and its viewers.
class _Screen {
  _Screen(this._owner, this.id);

  final DeviceScreens _owner;
  final String id;
  final _viewers = <StreamController<Object?>>{};

  /// The format in force, as JSON, and the frames since the last keyframe.
  Map<String, Object?>? _format;
  final _gop = <Map<String, Object?>>[];

  LiveScreen? live;
  StreamSubscription<DeviceScreenItem>? _items;
  Timer? _grace;
  var _over = false;

  Future<void> start() async {
    final LiveScreen screen;
    try {
      screen = await _owner._start(id);
    } on Object catch (error) {
      await end('Could not show $id live: ${_words(error)}');
      return;
    }
    if (_over) {
      await screen.stop();
      return;
    }
    live = screen;
    _owner._log('live screen of $id started');
    _items = screen.items.listen(
      _add,
      onError: (Object error) =>
          unawaited(end('The live screen of $id stopped: ${_words(error)}')),
      onDone: () => unawaited(end('The live screen of $id ended.')),
    );
  }

  DataStreamFeed join() {
    _grace?.cancel();
    _grace = null;
    late final StreamController<Object?> viewer;
    viewer = StreamController<Object?>(onCancel: () => _leave(viewer));
    _viewers.add(viewer);
    return DataStreamFeed([?_format, ..._gop], viewer.stream);
  }

  void _add(DeviceScreenItem item) {
    final json = item.toJson();
    switch (item) {
      case DeviceScreenFormat():
        _format = json;
        // Frames of another size decode into nothing a viewer can use.
        _gop.clear();
      case DeviceScreenFrame(:final keyframe):
        if (keyframe) {
          _gop
            ..clear()
            ..add(json);
        } else if (_gop.isNotEmpty) {
          if (_gop.length < _owner.gopLimit) {
            _gop.add(json);
          } else {
            _gop.clear();
          }
        }
    }
    for (final viewer in _viewers) {
      viewer.add(json);
    }
  }

  void _leave(StreamController<Object?> viewer) {
    _viewers.remove(viewer);
    if (_over || _viewers.isNotEmpty) return;
    _grace?.cancel();
    _grace = Timer(_owner.grace, () {
      if (_viewers.isEmpty) unawaited(_stop());
    });
  }

  /// Nobody is watching: stop quietly.
  Future<void> _stop() async {
    if (_over) return;
    _over = true;
    _detach();
    _owner._log('live screen of $id stopped: no one is watching');
    await _release();
  }

  /// Ends every viewer's stream with [words] and stops the picture.
  Future<void> end(String words) async {
    if (_over) return;
    _over = true;
    _detach();
    _owner._log('live screen of $id ended: $words');
    final viewers = [..._viewers];
    _viewers.clear();
    for (final viewer in viewers) {
      viewer.addError(DataStreamEnded(words));
      unawaited(viewer.close());
    }
    await _release();
  }

  void _detach() {
    _grace?.cancel();
    _grace = null;
    if (identical(_owner._screens[id], this)) _owner._screens.remove(id);
  }

  Future<void> _release() async {
    // Not awaited: a producer's cancel may wait on a frame that never comes;
    // stopping the picture is what ends it.
    unawaited(_items?.cancel());
    _items = null;
    final screen = live;
    live = null;
    try {
      await screen?.stop();
    } on Object catch (error) {
      _owner._log('live screen of $id did not stop cleanly: $error');
    }
  }
}

String _words(Object error) => switch (error) {
  LiveScreenRefused(:final message) => message,
  DataRefused(:final message) => message,
  DeviceRefusal(:final message) => message,
  PeerUnavailable(:final message) => message,
  StateError(:final message) => message,
  _ => '$error',
};
