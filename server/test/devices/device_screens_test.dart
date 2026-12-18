import 'dart:async';
import 'dart:typed_data';

import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_devices/karmashala_devices.dart'
    show DeviceGestureSink, DeviceGestureTransport;
import 'package:karmashala_host/src/data/data_streams.dart';
import 'package:karmashala_host/src/devices/device_screens.dart';
import 'package:karmashala_host/src/devices/peers/device_peer_store.dart';
import 'package:karmashala_host/src/devices/peers/peer_link.dart';
import 'package:test/test.dart';

import 'peers/support/fake_peers.dart';

/// Live screens (docs/design/remote-devices.md, P2): one picture per device
/// fanned out to its viewers, a late viewer starting clean, stopped after
/// the last leaves, ended in words; touches to the picture's sink; a
/// `<peer>/<id>` relayed to that peer unchanged.
void main() {
  const format = DeviceScreenFormat(
    codec: DeviceScreenCodec.h264,
    width: 480,
    height: 1024,
  );
  DeviceScreenFrame frame(int n, {bool key = false}) => DeviceScreenFrame(
    bytes: Uint8List.fromList([0, 0, 0, 1, n]),
    keyframe: key,
    ptsUs: n * 1000,
  );

  late List<_FakeScreen> started;
  late List<String> asked;
  Object? refuse;

  DeviceScreens screens({
    Duration grace = const Duration(milliseconds: 30),
    PeerLink? Function(String)? peer,
  }) {
    final made = DeviceScreens(
      start: (id) async {
        asked.add(id);
        final why = refuse;
        if (why != null) throw why;
        final screen = _FakeScreen();
        started.add(screen);
        return screen;
      },
      peer: peer,
      grace: grace,
    );
    addTearDown(made.close);
    return made;
  }

  setUp(() {
    started = [];
    asked = [];
    refuse = null;
  });

  /// Follows [feed]: its backlog, then what arrives, and how it ended.
  _Viewer watch(DataStreamFeed feed) => _Viewer(feed);

  test('one picture fans out to two viewers; a late viewer starts with the '
      'format and the frames since the keyframe', () async {
    final source = screens();
    final first = watch(source.open('emulator-5554'));
    await _settle();
    expect(asked, ['emulator-5554']);
    final screen = started.single;
    screen
      ..add(format)
      ..add(frame(1))
      ..add(frame(2, key: true))
      ..add(frame(3));
    await _settle();
    expect(first.items, [
      format.toJson(),
      frame(1).toJson(),
      frame(2, key: true).toJson(),
      frame(3).toJson(),
    ]);

    final late = watch(source.open('emulator-5554'));
    expect(late.backlog, [
      format.toJson(),
      frame(2, key: true).toJson(),
      frame(3).toJson(),
    ], reason: 'the frame before the keyframe is no use to it');
    screen.add(frame(4));
    await _settle();
    expect(first.items.last, frame(4).toJson());
    expect(late.items, [...late.backlog, frame(4).toJson()]);
    expect(asked, hasLength(1), reason: 'one picture for both');

    // A rotation: the new format, and nothing older is replayed.
    const turned = DeviceScreenFormat(
      codec: DeviceScreenCodec.h264,
      width: 1024,
      height: 480,
    );
    screen.add(turned);
    await _settle();
    expect(watch(source.open('emulator-5554')).backlog, [turned.toJson()]);
  });

  test('the picture stops once the last viewer has been gone the grace, '
      'and a viewer back within it keeps it', () async {
    final source = screens(grace: const Duration(milliseconds: 40));
    final a = watch(source.open('emulator-5554'));
    final b = watch(source.open('emulator-5554'));
    await _settle();
    final screen = started.single;
    await a.cancel();
    await b.cancel();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(screen.stopped, isFalse, reason: 'within the grace');
    final back = watch(source.open('emulator-5554'));
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(screen.stopped, isFalse);
    expect(started, hasLength(1));

    await back.cancel();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(screen.stopped, isTrue);
    expect(source.running, isEmpty);

    // The next viewer starts a new one.
    watch(source.open('emulator-5554'));
    await _settle();
    expect(started, hasLength(2));
  });

  test('a picture that cannot start ends every viewer in words', () async {
    refuse = const LiveScreenRefused(
      'No device is called "gone" on this machine.',
    );
    final source = screens();
    final viewer = watch(source.open('gone'));
    await _settle();
    expect(
      viewer.ended,
      'Could not show gone live: No device is called '
      '"gone" on this machine.',
    );
    expect(source.running, isEmpty);
  });

  test('a picture that fails ends with its words, through the stream session '
      'as `ended`', () async {
    final source = screens();
    final batches = <DataStreamItems>[];
    final session = DataStreamSession(
      {kDeviceScreenStream: source},
      batches.add,
      flushEvery: const Duration(milliseconds: 5),
    );
    addTearDown(session.closeAll);
    session.open(DataStreamEnvelope.open(3, kDeviceScreenStream, 'emu'));
    await _settle();
    started.single
      ..add(format)
      ..fail(const LiveScreenRefused('scrcpy-server exited (code 1).'));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(
      batches.last.ended,
      'The live screen of emu stopped: '
      'scrcpy-server exited (code 1).',
    );
    expect([for (final b in batches) ...b.items], [format.toJson()]);
    expect(started.single.stopped, isTrue);
  });

  test('touches reach the picture\'s sink in order; with no picture, '
      'unavailable', () async {
    final source = screens();
    await expectLater(
      source.touch('emulator-5554', const [
        DeviceTouch(kind: DeviceTouchKind.down, pointer: 0, fx: .5, fy: .5),
      ]),
      throwsA(
        isA<DataRefused>()
            .having((r) => r.code, 'code', DataRefusalCode.unavailable)
            .having((r) => r.message, 'message', contains('no live screen')),
      ),
    );
    watch(source.open('emulator-5554'));
    await _settle();
    await source.touch('emulator-5554', const [
      DeviceTouch(kind: DeviceTouchKind.down, pointer: 0, fx: .1, fy: .2),
      DeviceTouch(kind: DeviceTouchKind.move, pointer: 0, fx: .3, fy: .4),
      DeviceTouch(
        kind: DeviceTouchKind.up,
        pointer: 0,
        fx: .3,
        fy: .4,
        held: Duration(milliseconds: 250),
      ),
      DeviceTouch(kind: DeviceTouchKind.cancel, pointer: 1, fx: 0, fy: 0),
    ]);
    expect(started.single.sink.events, [
      'down 0 0.1 0.2',
      'move 0 0.3 0.4',
      'up 0 0.3 0.4 250',
      'cancel 1',
    ]);
  });

  group('relayed from a peer', () {
    const record = DevicePeerRecord(id: 'mac', name: 'Studio Mac', hostId: 'h');
    late StreamController<DataStreamItems> upstream;
    late FakePeerSession session;
    late PeerLink link;

    setUp(() async {
      upstream = StreamController<DataStreamItems>();
      session = FakePeerSession(
        (request) => switch (request) {
          HostDeviceTouch() => const DataAck(),
          HostDevicesList() => macInventory(),
          _ => throw const DataRefused.denied('only hostDevices.*'),
        },
        stream: (_, _) => upstream.stream,
      );
      link = PeerLink(
        peer: record,
        connect: (_, _) async => session,
        pairing: () async => fakePairing(),
      );
      addTearDown(link.close);
      link.start();
      await link.firstOutcome;
    });

    test('a prefixed key opens the peer\'s own stream; items pass '
        'unchanged, its end words after its name', () async {
      final source = screens(peer: (id) => id == 'mac' ? link : null);
      final viewer = watch(source.open('mac/emulator-5554'));
      await _settle();
      expect(session.opened, [(kDeviceScreenStream, 'emulator-5554')]);
      expect(asked, isEmpty, reason: 'nothing starts on this machine');
      upstream.add(
        DataStreamItems(1, [format.toJson(), frame(1, key: true).toJson()]),
      );
      upstream.add(DataStreamItems(1, [frame(2).toJson()]));
      await _settle();
      expect(viewer.items, [
        format.toJson(),
        frame(1, key: true).toJson(),
        frame(2).toJson(),
      ]);

      // What the peer dropped leaves a gap: held back to the next keyframe.
      upstream.add(
        DataStreamItems(1, [frame(4).toJson(), frame(5).toJson()], dropped: 1),
      );
      upstream.add(
        DataStreamItems(1, [frame(6, key: true).toJson(), frame(7).toJson()]),
      );
      upstream.add(const DataStreamItems(1, [], ended: 'the device went away'));
      await _settle();
      expect(viewer.items.skip(3), [
        frame(6, key: true).toJson(),
        frame(7).toJson(),
      ]);
      expect(viewer.ended, 'Studio Mac: the device went away');
    });

    test('closing the viewer closes the peer\'s stream', () async {
      final source = screens(peer: (_) => link);
      final viewer = watch(source.open('mac/emulator-5554'));
      await _settle();
      expect(upstream.hasListener, isTrue);
      await viewer.cancel();
      await _settle();
      expect(upstream.hasListener, isFalse);
    });

    test(
      'a peer that is not paired or not connected is refused at once',
      () async {
        final source = screens(peer: (id) => id == 'mac' ? link : null);
        expect(
          () => source.open('pc/emulator-5554'),
          throwsA(
            isA<DataRefused>().having(
              (r) => r.code,
              'code',
              DataRefusalCode.notFound,
            ),
          ),
        );
        session.drop();
        await _settle();
        expect(
          () => source.open('mac/emulator-5554'),
          throwsA(
            isA<DataRefused>().having(
              (r) => r.code,
              'code',
              DataRefusalCode.unavailable,
            ),
          ),
        );
      },
    );

    test('a touch on a prefixed id goes to the peer with its own id; from a '
        'peer it is refused', () async {
      final source = screens(peer: (_) => link);
      const touches = [
        DeviceTouch(kind: DeviceTouchKind.down, pointer: 0, fx: .5, fy: .5),
      ];
      await source.touch('mac/emulator-5554', touches);
      final sent = session.requests.whereType<HostDeviceTouch>().single;
      expect(sent.deviceId, 'emulator-5554');
      expect(sent.touches.single.toJson(), touches.single.toJson());

      await expectLater(
        source.touch('mac/emulator-5554', touches, fromPeer: true),
        throwsA(
          isA<DataRefused>().having(
            (r) => r.code,
            'code',
            DataRefusalCode.denied,
          ),
        ),
      );
    });
  });
}

Future<void> _settle() async {
  for (var i = 0; i < 10; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

class _Viewer {
  _Viewer(DataStreamFeed feed) : backlog = feed.backlog {
    items.addAll(backlog);
    _subscription = feed.live.listen(
      items.add,
      onError: (Object error) {
        if (error is DataStreamEnded) ended = error.words;
      },
      onDone: () => done = true,
    );
  }

  final List<Object?> backlog;
  final items = <Object?>[];
  String? ended;
  var done = false;
  late final StreamSubscription<Object?> _subscription;

  Future<void> cancel() => _subscription.cancel();
}

class _FakeScreen implements LiveScreen {
  final _items = StreamController<DeviceScreenItem>();
  final sink = _FakeSink();
  var stopped = false;

  void add(DeviceScreenItem item) => _items.add(item);

  void fail(Object error) {
    _items.addError(error);
  }

  @override
  Stream<DeviceScreenItem> get items => _items.stream;

  @override
  DeviceGestureSink? get gestures => sink;

  @override
  Future<void> stop() async {
    stopped = true;
    unawaited(_items.close());
  }
}

class _FakeSink implements DeviceGestureSink {
  final events = <String>[];

  @override
  DeviceGestureTransport get transport => DeviceGestureTransport.scrcpyControl;

  @override
  void pointerDown(int pointer, double fx, double fy) =>
      events.add('down $pointer $fx $fy');

  @override
  void pointerMove(int pointer, double fx, double fy) =>
      events.add('move $pointer $fx $fy');

  @override
  void pointerUp(int pointer, double fx, double fy, Duration held) =>
      events.add('up $pointer $fx $fy ${held.inMilliseconds}');

  @override
  void pointerCancel(int pointer) => events.add('cancel $pointer');
}
