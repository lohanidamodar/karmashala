import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:karmashala/src/features/devices/application/remote_live_screen.dart';
import 'package:karmashala/src/features/devices/presentation/remote_device_view.dart';
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_devices/devices.dart' show DeviceGestureTransport;

import '../../support/fake_data_server.dart';

const _mac = DevicePeer(
  id: 'mac',
  name: 'Studio Mac',
  state: DevicePeerState.connected,
  route: 'lan',
);

const _phone = 'mac/emulator-5554';

const Map<String, Object?> _listing = {
  'devices': [
    {
      'serial': _phone,
      'name': 'Pixel 8',
      'state': 'device',
      'ready': true,
      'emulator': true,
      'screenSize': '1080x2400',
      'host': 'mac',
      'hostName': 'Studio Mac',
    },
  ],
  'avds': <Object?>[],
  'simulators': <Object?>[],
};

/// A real, decodable JPEG: what WebDriverAgent's MJPEG carries.
final Uint8List _jpeg = img.encodeJpg(
  img.Image(width: 9, height: 20)..clear(img.ColorRgb8(90, 120, 200)),
);

const _jpegFormat = DeviceScreenFormat(
  codec: DeviceScreenCodec.jpeg,
  width: 9,
  height: 20,
);

DeviceScreenFrame _frame(int marker, {bool keyframe = true}) =>
    DeviceScreenFrame(bytes: Uint8List.fromList([marker]), keyframe: keyframe);

FakeDataServer _server() {
  final server = FakeDataServer();
  server.remoteDevices.peers.add(_mac);
  server.remoteDevices.listing = _listing;
  server.remoteDevices.screens[_phone] = fakePng(108, 240);
  return server;
}

Future<ProviderContainer> _container(FakeDataServer server) async {
  final container = ProviderContainer(overrides: [await server.override()]);
  addTearDown(container.dispose);
  return container;
}

void main() {
  group('RemoteLiveScreen', () {
    test('format then frames: live, each frame handed on', () async {
      final server = _server();
      server.remoteDevices.liveScreens.add(_phone);
      final container = await _container(server);
      final provider = remoteLiveScreenProvider(_phone);
      container.listen(provider, (_, _) {});
      await pumpEventQueue();
      expect(container.read(provider).phase, RemoteLivePhase.connecting);
      expect(server.remoteDevices.watchingScreen(_phone), isTrue);

      server.remoteDevices.screen(_phone, [_jpegFormat, _frame(1)]);
      await pumpEventQueue();
      final state = container.read(provider);
      expect(state.phase, RemoteLivePhase.live);
      expect(state.format?.codec, DeviceScreenCodec.jpeg);
      expect(state.format?.width, 9);

      // A decoder that starts late gets the newest frame first.
      final seen = <int>[];
      final sub = container
          .read(provider.notifier)
          .jpegFrames()
          .listen((bytes) => seen.add(bytes.single));
      server.remoteDevices.screen(_phone, [_frame(2), _frame(3)]);
      await pumpEventQueue();
      expect(seen, [1, 2, 3]);
      await sub.cancel();
    });

    test('after a drop, frames wait for the next keyframe', () async {
      final server = _server();
      server.remoteDevices.liveScreens.add(_phone);
      final container = await _container(server);
      final provider = remoteLiveScreenProvider(_phone);
      container.listen(provider, (_, _) {});
      server.remoteDevices.screen(_phone, [
        _jpegFormat,
        // Nothing before the first keyframe is shown.
        _frame(0, keyframe: false),
        _frame(1),
      ]);
      await pumpEventQueue();
      final seen = <int>[];
      final sub = container
          .read(provider.notifier)
          .jpegFrames()
          .listen((bytes) => seen.add(bytes.single));
      server.remoteDevices.screen(_phone, [
        _frame(2, keyframe: false),
        _frame(3, keyframe: false),
        _frame(4),
        _frame(5, keyframe: false),
      ], dropped: 7);
      await pumpEventQueue();
      expect(seen, [1, 4, 5]);
      expect(container.read(provider).phase, RemoteLivePhase.live);
      await sub.cancel();
    });

    test('a stream that ends before a frame falls back quietly', () async {
      final server = _server(); // No live screen offered.
      final container = await _container(server);
      final provider = remoteLiveScreenProvider(_phone);
      container.listen(provider, (_, _) {});
      await pumpEventQueue();
      final state = container.read(provider);
      expect(state.phase, RemoteLivePhase.slow);
      expect(state.ended, isNull);
    });

    test('a stream that ends after frames falls back with its words', () async {
      final server = _server();
      server.remoteDevices.liveScreens.add(_phone);
      final container = await _container(server);
      final provider = remoteLiveScreenProvider(_phone);
      container.listen(provider, (_, _) {});
      server.remoteDevices.screen(_phone, [_jpegFormat, _frame(1)]);
      await pumpEventQueue();
      expect(container.read(provider).isLive, isTrue);
      server.remoteDevices.screen(
        _phone,
        const [],
        ended: 'the simulator shut down',
      );
      await pumpEventQueue();
      final state = container.read(provider);
      expect(state.phase, RemoteLivePhase.slow);
      expect(state.ended, 'the simulator shut down');
    });

    test('closing the view closes the stream', () async {
      final server = _server();
      server.remoteDevices.liveScreens.add(_phone);
      final container = await _container(server);
      final sub = container.listen(remoteLiveScreenProvider(_phone), (_, _) {});
      await pumpEventQueue();
      expect(server.remoteDevices.watchingScreen(_phone), isTrue);
      sub.close();
      await pumpEventQueue();
      expect(server.remoteDevices.watchingScreen(_phone), isFalse);
    });

    test('H.264: a loopback URL serving MPEG-TS from a keyframe', () async {
      final server = _server();
      server.remoteDevices.liveScreens.add(_phone);
      final container = await _container(server);
      final provider = remoteLiveScreenProvider(_phone);
      container.listen(provider, (_, _) {});
      server.remoteDevices.screen(_phone, [
        const DeviceScreenFormat(
          codec: DeviceScreenCodec.h264,
          width: 540,
          height: 1200,
        ),
        DeviceScreenFrame(
          bytes: Uint8List.fromList([0, 0, 0, 1, 0x65, 1, 2, 3]),
          keyframe: true,
          ptsUs: 1000,
        ),
      ]);
      final url = await _until(() => container.read(provider).videoUrl);
      expect(container.read(provider).phase, RemoteLivePhase.live);
      expect(url.host, '127.0.0.1');

      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final response = await (await client.getUrl(url)).close();
      final bytes = BytesBuilder();
      await for (final chunk in response.timeout(const Duration(seconds: 5))) {
        bytes.add(chunk);
        // PAT, PMT and the keyframe's packets.
        if (bytes.length >= 188 * 3) break;
      }
      final ts = bytes.toBytes();
      expect(ts.length % 188, 0);
      for (var i = 0; i < ts.length; i += 188) {
        expect(ts[i], 0x47, reason: 'packet $i starts with the sync byte');
      }
    });
  });

  group('RemoteH264Feed', () {
    Future<List<int>> read(Stream<List<int>> viewer) async {
      final out = <int>[];
      final sub = viewer.listen(out.addAll);
      await pumpEventQueue();
      await sub.cancel();
      return out;
    }

    test('a late viewer starts on the held keyframe', () async {
      final feed = RemoteH264Feed();
      addTearDown(feed.close);
      final tablesOnly = await read(feed.openViewer());
      expect(tablesOnly.length, 188 * 2);

      feed
        ..add(_frame(1, keyframe: false)) // Before any keyframe: never held.
        ..add(_frame(2))
        ..add(_frame(3, keyframe: false));
      final late = await read(feed.openViewer());
      // Tables, then the keyframe (tables again, and its packet) and the
      // frame after it.
      expect(late.length, 188 * (2 + 3 + 1));
    });

    test('a viewer waits for a keyframe before any frame', () async {
      final feed = RemoteH264Feed();
      addTearDown(feed.close);
      final out = <int>[];
      final sub = feed.openViewer().listen(out.addAll);
      await pumpEventQueue();
      feed.add(_frame(1, keyframe: false));
      await pumpEventQueue();
      expect(out.length, 188 * 2);
      feed.add(_frame(2));
      await pumpEventQueue();
      // A keyframe carries the tables again.
      expect(out.length, 188 * (2 + 3));
      await sub.cancel();
    });
  });

  group('RemoteGestureSink', () {
    late List<List<DeviceTouch>> sent;
    late RemoteGestureSink sink;

    setUp(() {
      sent = [];
      sink = RemoteGestureSink(
        deviceId: _phone,
        transport: DeviceGestureTransport.scrcpyControl,
        send: (id, touches) async {
          expect(id, _phone);
          sent.add(touches);
        },
        moveInterval: const Duration(milliseconds: 30),
      );
      addTearDown(sink.dispose);
    });

    List<String> kinds(List<DeviceTouch> batch) => [
      for (final touch in batch) '${touch.kind.name}${touch.pointer}',
    ];

    test('down and up go at once; moves between them coalesce', () async {
      sink
        ..pointerDown(0, 0.1, 0.2)
        ..pointerMove(0, 0.2, 0.3)
        ..pointerMove(0, 0.3, 0.4)
        ..pointerMove(0, 0.123456, 0.654321)
        ..pointerUp(0, 0.5, 0.6, const Duration(milliseconds: 80));
      expect(sent.map(kinds), [
        ['down0'],
        ['move0', 'up0'],
      ]);
      final move = sent[1].first;
      expect((move.fx, move.fy), (0.123456, 0.654321));
      final up = sent[1].last;
      expect(
        (up.fx, up.fy, up.held),
        (0.5, 0.6, const Duration(milliseconds: 80)),
      );
      expect(sent.first.single.fx, 0.1);
    });

    test('moves go at most once an interval, newest per pointer', () async {
      sink
        ..pointerDown(0, 0.1, 0.1)
        ..pointerDown(1, 0.9, 0.9)
        ..pointerMove(0, 0.2, 0.2)
        ..pointerMove(1, 0.8, 0.8)
        ..pointerMove(0, 0.3, 0.3);
      expect(sent.map(kinds), [
        ['down0'],
        ['down1'],
      ]);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(sent.map(kinds).last, ['move0', 'move1']);
      expect(sent.last.first.fx, 0.3);
      sink.pointerCancel(1);
      expect(sent.map(kinds).last, ['cancel1']);
    });

    test('a refusal is told once', () async {
      final told = <String>[];
      final refusing = RemoteGestureSink(
        deviceId: _phone,
        transport: DeviceGestureTransport.webDriverAgent,
        send: (_, _) async =>
            throw const DataRefused.unavailable('no live screen is open'),
        onRefused: told.add,
      );
      addTearDown(refusing.dispose);
      refusing
        ..pointerDown(0, 0.5, 0.5)
        ..pointerUp(0, 0.5, 0.5, Duration.zero);
      await pumpEventQueue();
      expect(told, ['no live screen is open']);
    });
  });

  for (final (name, size) in [
    ('phone', const Size(390, 844)),
    ('narrow phone', const Size(360, 740)),
    ('desktop', const Size(1440, 900)),
  ]) {
    for (final scale in [1.0, 1.6]) {
      group('$name at ${scale}x', () {
        testWidgets('live: the picture, labelled, and touches sent', (
          tester,
        ) async {
          _size(tester, size, textScale: scale);
          final server = _server();
          server.remoteDevices.liveScreens.add(_phone);
          server.remoteDevices.screen(_phone, [
            _jpegFormat,
            DeviceScreenFrame(bytes: _jpeg, keyframe: true),
          ]);
          await _pumpView(tester, await server.override());
          expect(find.text('Live · via Studio Mac'), findsOneWidget);
          expect(find.textContaining('Slow live'), findsNothing);
          final surface = find.byKey(const Key('remote-view-live'));
          expect(surface, findsOneWidget);
          // Shaped as the picture is: 9 x 20.
          final box = tester.getSize(surface);
          expect(box.width / box.height, closeTo(9 / 20, 0.01));

          // The frame decodes off the test clock.
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 200)),
          );
          await tester.pump();
          expect(
            find.byKey(const Key('remote-view-live-image')),
            findsOneWidget,
          );

          await tester.tapAt(tester.getCenter(surface));
          await tester.pump();
          await tester.pump();
          final touches = [
            for (final batch in server.remoteDevices.touches) ...batch.touches,
          ];
          expect(server.remoteDevices.touches.first.deviceId, _phone);
          expect(touches.map((touch) => touch.kind), [
            DeviceTouchKind.down,
            DeviceTouchKind.up,
          ]);
          expect(touches.first.fx, closeTo(0.5, 0.01));
          expect(touches.first.fy, closeTo(0.5, 0.01));
          // No picture is taken while the live one shows.
          final shots = server.remoteDevices.calls
              .where((call) => call.tool == 'device_screenshot')
              .length;
          await tester.pump(const Duration(seconds: 4));
          expect(
            server.remoteDevices.calls
                .where((call) => call.tool == 'device_screenshot')
                .length,
            shots,
          );
          expect(tester.takeException(), isNull);
          await _unmount(tester);
        });

        testWidgets('no live screen: slow live, as before', (tester) async {
          _size(tester, size, textScale: scale);
          final server = _server();
          await _pumpView(tester, await server.override());
          expect(find.text('Slow live · via Studio Mac'), findsOneWidget);
          expect(find.byKey(const Key('remote-view-screen')), findsOneWidget);
          expect(find.byKey(const Key('remote-view-live')), findsNothing);
          expect(tester.takeException(), isNull);
          await _unmount(tester);
        });

        testWidgets('live that ends: slow live says why', (tester) async {
          _size(tester, size, textScale: scale);
          final server = _server();
          server.remoteDevices.liveScreens.add(_phone);
          server.remoteDevices.screen(_phone, [
            _jpegFormat,
            DeviceScreenFrame(bytes: _jpeg, keyframe: true),
          ]);
          await _pumpView(tester, await server.override());
          expect(find.text('Live · via Studio Mac'), findsOneWidget);
          server.remoteDevices.screen(
            _phone,
            const [],
            ended: 'the host stopped it',
          );
          for (var i = 0; i < 5; i++) {
            await tester.pump(const Duration(milliseconds: 10));
          }
          expect(
            find.text(
              'Slow live · via Studio Mac · live view ended: '
              'the host stopped it',
            ),
            findsOneWidget,
          );
          expect(find.byKey(const Key('remote-view-screen')), findsOneWidget);
          expect(tester.takeException(), isNull);
          await _unmount(tester);
        });
      });
    }
  }
}

Future<T> _until<T extends Object>(T? Function() read) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (DateTime.now().isBefore(deadline)) {
    final value = read();
    if (value != null) return value;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  throw TimeoutException('never came');
}

void _size(WidgetTester tester, Size size, {double textScale = 1}) {
  tester.view
    ..physicalSize = size
    ..devicePixelRatio = 1;
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
}

Future<void> _pumpView(WidgetTester tester, Override data) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [data],
      child: const MaterialApp(
        home: Scaffold(body: RemoteDeviceView(deviceId: _phone)),
      ),
    ),
  );
  for (var i = 0; i < 5; i++) {
    await tester.pump(const Duration(milliseconds: 10));
  }
}

/// Takes the tree down, so the poll's timers go with it.
Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}
