import 'dart:async';
import 'dart:typed_data';

import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_devices/devices.dart'
    show
        DeviceGestureSink,
        DeviceGestureTransport,
        LoopbackMediaServer,
        TsMuxer;
import 'package:riverpod/riverpod.dart';

import '../../../core/data/data_providers.dart';
import '../../../core/util/failure_words.dart';
import 'remote_devices.dart';

/// A remote device's live screen (docs/design/remote-devices.md, P2): the
/// server's `device.screen` stream of the device, played here — H.264 through
/// a loopback URL a video player opens, JPEG as bytes to decode. Until the
/// first frame, and whenever the stream cannot be had, the view stays on
/// slow live ([remoteScreenProvider]).

/// Where a remote device's live screen stands.
enum RemoteLivePhase {
  /// The stream is open and no frame has been shown yet.
  connecting,

  /// Frames arrive and can be shown.
  live,

  /// No live screen: slow live is what is shown.
  slow,
}

/// A remote device's live screen as the view needs it.
class RemoteLiveState {
  const RemoteLiveState({
    this.phase = RemoteLivePhase.connecting,
    this.format,
    this.videoUrl,
    this.ended,
    this.touchRefused,
  });

  final RemoteLivePhase phase;

  /// What the frames are: codec and picture size. Null before the first.
  final DeviceScreenFormat? format;

  /// What a video player opens for an H.264 screen.
  final Uri? videoUrl;

  /// Why a live screen that was shown stopped, in words. Null when it never
  /// started (the host has none to give): slow live then says nothing more.
  final String? ended;

  /// Why the host refused a touch, in words — said once.
  final String? touchRefused;

  bool get isLive => phase == RemoteLivePhase.live;

  RemoteLiveState copyWith({
    RemoteLivePhase? phase,
    DeviceScreenFormat? format,
    Uri? Function()? videoUrl,
    String? Function()? ended,
    String? touchRefused,
  }) => RemoteLiveState(
    phase: phase ?? this.phase,
    format: format ?? this.format,
    videoUrl: videoUrl == null ? this.videoUrl : videoUrl(),
    ended: ended == null ? this.ended : ended(),
    touchRefused: touchRefused ?? this.touchRefused,
  );
}

/// One remote device's live screen, open while something watches it — the
/// view is only built while its tab is shown, so a hidden tab holds no
/// stream, no loopback server and no player.
final remoteLiveScreenProvider = NotifierProvider.autoDispose
    .family<RemoteLiveScreen, RemoteLiveState, String>(RemoteLiveScreen.new);

class RemoteLiveScreen extends Notifier<RemoteLiveState> {
  RemoteLiveScreen(this.deviceId);

  /// `<peerId>/<localId>`: the stream's key and every touch's device.
  final String deviceId;

  StreamSubscription<DataStreamItems>? _subscription;
  RemoteH264Feed? _feed;
  LoopbackMediaServer? _server;
  StreamController<Uint8List>? _jpegs;
  Uint8List? _lastJpeg;
  RemoteGestureSink? _sink;
  var _awaitKeyframe = false;
  var _shownFrames = 0;
  var _generation = 0;

  @override
  RemoteLiveState build() {
    final generation = ++_generation;
    ref.onDispose(() => unawaited(_release()));
    final stream = ref
        .read(dataClientProvider)
        .openStream(kDeviceScreenStream, deviceId);
    _subscription = stream.listen(
      (batch) => _onBatch(batch, generation),
      onError: (Object error) {
        if (generation == _generation) _end(describeFailure(error));
      },
      onDone: () {
        if (generation == _generation) _end(null);
      },
    );
    return const RemoteLiveState();
  }

  /// Where the live view's touches go: built once, for the codec's own input.
  DeviceGestureSink get sink => _sink ??= RemoteGestureSink(
    deviceId: deviceId,
    transport: state.format?.codec == DeviceScreenCodec.jpeg
        ? DeviceGestureTransport.webDriverAgent
        : DeviceGestureTransport.scrcpyControl,
    send: ref.read(remoteDevicesServiceProvider).touch,
    onRefused: (words) {
      if (ref.mounted) state = state.copyWith(touchRefused: words);
    },
  );

  /// The JPEG frames as they arrive, the newest one first — for a decoder
  /// that starts after the first frame came.
  Stream<Uint8List> jpegFrames() {
    final controller = _jpegs ??= StreamController<Uint8List>.broadcast(
      sync: true,
    );
    final last = _lastJpeg;
    if (last == null) return controller.stream;
    late final StreamController<Uint8List> out;
    StreamSubscription<Uint8List>? forward;
    out = StreamController<Uint8List>(
      sync: true,
      onListen: () {
        out.add(last);
        forward = controller.stream.listen(out.add, onDone: out.close);
      },
      onCancel: () => forward?.cancel(),
    );
    return out.stream;
  }

  /// The player could not show the picture: back to slow live, with why.
  void playerFailed(String words) => _end(words);

  void _onBatch(DataStreamItems batch, int generation) {
    if (generation != _generation || state.phase == RemoteLivePhase.slow) {
      return;
    }
    // What came before these was lost: a frame after the gap predicts from
    // one the decoder never had.
    if (batch.dropped > 0) _awaitKeyframe = true;
    for (final json in batch.items) {
      switch (DeviceScreenItem.fromJson(json)) {
        case final DeviceScreenFormat format:
          _onFormat(format, generation);
        case final DeviceScreenFrame frame:
          _onFrame(frame);
        case null:
          break;
      }
      if (state.phase == RemoteLivePhase.slow) return;
    }
    if (batch.ended case final reason?) {
      _end(reason);
      unawaited(_subscription?.cancel());
    }
  }

  void _onFormat(DeviceScreenFormat format, int generation) {
    final previous = state.format;
    state = state.copyWith(format: format);
    if (previous?.codec == format.codec) return;
    // Every codec starts on a keyframe.
    _awaitKeyframe = true;
    if (format.codec == DeviceScreenCodec.h264) {
      final feed = _feed ??= RemoteH264Feed();
      if (_server == null) unawaited(_serve(feed, generation));
    }
  }

  Future<void> _serve(RemoteH264Feed feed, int generation) async {
    final LoopbackMediaServer server;
    try {
      server = await LoopbackMediaServer.serve(openStream: feed.openViewer);
    } on Object catch (error) {
      if (generation == _generation) _end(describeFailure(error));
      return;
    }
    if (generation != _generation || !ref.mounted) {
      await server.close();
      return;
    }
    _server = server;
    state = state.copyWith(videoUrl: () => server.url);
    if (_shownFrames > 0) state = state.copyWith(phase: RemoteLivePhase.live);
  }

  void _onFrame(DeviceScreenFrame frame) {
    final format = state.format;
    if (format == null) return; // A frame of a codec nobody named.
    if (_awaitKeyframe) {
      if (!frame.keyframe) return;
      _awaitKeyframe = false;
    }
    _shownFrames++;
    switch (format.codec) {
      case DeviceScreenCodec.jpeg:
        _lastJpeg = frame.bytes;
        _jpegs?.add(frame.bytes);
        if (!state.isLive) state = state.copyWith(phase: RemoteLivePhase.live);
      case DeviceScreenCodec.h264:
        _feed?.add(frame);
        if (!state.isLive && state.videoUrl != null) {
          state = state.copyWith(phase: RemoteLivePhase.live);
        }
    }
  }

  /// No more live screen. [words] is why, said only when a picture had been
  /// shown: a stream that never gave one is just the host not offering it.
  void _end(String? words) {
    if (!ref.mounted || state.phase == RemoteLivePhase.slow) return;
    final shown = _shownFrames > 0;
    state = state.copyWith(
      phase: RemoteLivePhase.slow,
      ended: () => shown ? (words ?? 'the live screen ended') : null,
      videoUrl: () => null,
    );
    unawaited(_release());
  }

  Future<void> _release() async {
    final subscription = _subscription;
    final server = _server;
    final feed = _feed;
    final jpegs = _jpegs;
    _subscription = null;
    _server = null;
    _feed = null;
    _jpegs = null;
    _sink?.dispose();
    _sink = null;
    await subscription?.cancel();
    await server?.close();
    await feed?.close();
    await jpegs?.close();
  }
}

/// The H.264 frames of one live screen, muxed to MPEG-TS for each viewer
/// that connects to the loopback server: the last keyframe and the frames
/// after it first, so a player opened late starts on a whole picture.
class RemoteH264Feed {
  RemoteH264Feed({this.maxHeld = 300});

  /// How many frames after a keyframe are kept for a late viewer; past it a
  /// late viewer waits for the next keyframe.
  final int maxHeld;

  final _held = <DeviceScreenFrame>[];
  final _live = StreamController<DeviceScreenFrame>.broadcast(sync: true);
  final _clock = Stopwatch()..start();

  void add(DeviceScreenFrame frame) {
    if (frame.keyframe) {
      _held
        ..clear()
        ..add(frame);
    } else if (_held.isNotEmpty) {
      if (_held.length >= maxHeld) {
        _held.clear();
      } else {
        _held.add(frame);
      }
    }
    _live.add(frame);
  }

  /// One viewer's byte stream: tables, then frames from a keyframe on.
  Stream<List<int>> openViewer() {
    // A muxer's continuity counters and timestamp base are one viewer's.
    final muxer = TsMuxer();
    late final StreamController<List<int>> out;
    StreamSubscription<DeviceScreenFrame>? subscription;
    out = StreamController<List<int>>(
      onListen: () {
        out.add(muxer.tables());
        var started = false;
        void put(DeviceScreenFrame frame) {
          if (!started) {
            if (!frame.keyframe) return;
            started = true;
          }
          out.add(
            muxer.frame(
              frame.bytes,
              frame.ptsUs ?? _clock.elapsedMicroseconds,
              keyframe: frame.keyframe,
            ),
          );
        }

        for (final frame in [..._held]) {
          put(frame);
        }
        subscription = _live.stream.listen(put, onDone: out.close);
      },
      onCancel: () => subscription?.cancel(),
    );
    return out.stream;
  }

  Future<void> close() => _live.close();
}

/// The least time between two batches of moves sent to a remote device.
const Duration kRemoteTouchMoveInterval = Duration(milliseconds: 16);

/// Touches on a remote device's live screen, sent as `hostDevices.touch`:
/// a down, up or cancel goes at once with any move before it; moves wait at
/// most [moveInterval] and only a pointer's newest one goes. The link keeps
/// the order they are sent in, so none waits for the one before to be
/// answered.
class RemoteGestureSink implements DeviceGestureSink {
  RemoteGestureSink({
    required this.deviceId,
    required this.transport,
    required this.send,
    this.onRefused,
    this.moveInterval = kRemoteTouchMoveInterval,
  });

  final String deviceId;

  @override
  final DeviceGestureTransport transport;

  /// Sends one batch to the host: `hostDevices.touch`.
  final Future<void> Function(String deviceId, List<DeviceTouch> touches) send;

  /// Told the first refusal's words, once.
  final void Function(String words)? onRefused;

  final Duration moveInterval;

  final _pending = <DeviceTouch>[];
  final _sinceSent = Stopwatch();
  Timer? _flush;
  var _refused = false;
  var _disposed = false;

  @override
  void pointerDown(int pointer, double fx, double fy) => _now(
    DeviceTouch(kind: DeviceTouchKind.down, pointer: pointer, fx: fx, fy: fy),
  );

  @override
  void pointerMove(int pointer, double fx, double fy) {
    if (_disposed) return;
    final move = DeviceTouch(
      kind: DeviceTouchKind.move,
      pointer: pointer,
      fx: fx,
      fy: fy,
    );
    // Only moves wait here, so a pointer's newest move replaces its last.
    final index = _pending.indexWhere((touch) => touch.pointer == pointer);
    if (index < 0) {
      _pending.add(move);
    } else {
      _pending[index] = move;
    }
    if (_flush != null) return;
    final waited = _sinceSent.isRunning ? _sinceSent.elapsed : moveInterval;
    final wait = waited >= moveInterval ? Duration.zero : moveInterval - waited;
    _flush = Timer(wait, _sendPending);
  }

  @override
  void pointerUp(int pointer, double fx, double fy, Duration held) => _now(
    DeviceTouch(
      kind: DeviceTouchKind.up,
      pointer: pointer,
      fx: fx,
      fy: fy,
      held: held,
    ),
  );

  @override
  void pointerCancel(int pointer) => _now(
    DeviceTouch(kind: DeviceTouchKind.cancel, pointer: pointer, fx: 0, fy: 0),
  );

  void _now(DeviceTouch touch) {
    if (_disposed) return;
    _pending.add(touch);
    _sendPending();
  }

  void _sendPending() {
    _flush?.cancel();
    _flush = null;
    if (_pending.isEmpty || _disposed) return;
    final batch = List<DeviceTouch>.unmodifiable(_pending);
    _pending.clear();
    _sinceSent
      ..reset()
      ..start();
    unawaited(
      send(deviceId, batch).catchError((Object error) {
        if (_refused || _disposed) return;
        _refused = true;
        onRefused?.call(describeFailure(error));
      }),
    );
  }

  /// Stops sending; a move still waiting is dropped.
  void dispose() {
    _disposed = true;
    _flush?.cancel();
    _flush = null;
    _pending.clear();
  }
}
