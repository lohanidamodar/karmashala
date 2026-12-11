import 'dart:async';
import 'dart:convert';

import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_host/src/devices/runs/host_tunnels.dart';
import 'package:test/test.dart';

import 'support/echo_server.dart';

/// The Mac's side of a tunnel to a run's VM service (remote devices P3): a
/// real TCP connection on the loopback, to an app the asking peer started
/// only, bytes in order both ways, closed from either end.
void main() {
  const appId = '127.0.0.1:53119/AbCd=';
  late EchoServer echo;
  late HostTunnels tunnels;
  var target = <(String, String), Uri>{};

  setUp(() async {
    echo = await EchoServer.start();
    target = {
      ('win-box', appId): Uri.parse('ws://127.0.0.1:${echo.port}/AbCd=/ws'),
    };
    tunnels = HostTunnels(target: (device, app) => target[(device, app)]);
    addTearDown(tunnels.closeAll);
  });

  Matcher refused(DataRefusalCode code, String words) => throwsA(
    isA<DataRefused>()
        .having((r) => r.code, 'code', code)
        .having((r) => r.message, 'message', contains(words)),
  );

  /// Tunnel [id]'s stream as the bytes it carried and the words it ended
  /// with.
  ({StringBuffer text, Future<String> ended}) follow(String id) {
    final text = StringBuffer();
    final ended = Completer<String>();
    tunnels.source
        .open(id)
        .live
        .listen(
          (item) => text.write(
            utf8.decode(base64.decode((item! as Map)['b']! as String)),
          ),
          onError: (Object error) {
            if (!ended.isCompleted) ended.complete('$error');
          },
          onDone: () {
            if (!ended.isCompleted) ended.complete('done');
          },
        );
    return (text: text, ended: ended.future);
  }

  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(done(), isTrue);
  }

  HostRunsTunnelWrite write(String id, int offset, String text) =>
      HostRunsTunnelWrite(
        tunnelId: id,
        offset: offset,
        base64: base64.encode(utf8.encode(text)),
      );

  test('open, write, read the app\'s answer, close', () async {
    final opened = await tunnels.open('win-box', appId);
    expect(tunnels.followRefusal('win-box', opened.tunnelId), isNull);
    expect(tunnels.followRefusal('other-box', opened.tunnelId), isNotNull);
    final stream = follow(opened.tunnelId);
    await tunnels.handle(write(opened.tunnelId, 0, 'GET /ws'), 'win-box');
    await tunnels.handle(write(opened.tunnelId, 7, ' HTTP/1.1'), 'win-box');
    await until(() => '${stream.text}' == 'GET /ws HTTP/1.1');
    // Out of order is refused, and so is another peer's write.
    await expectLater(
      tunnels.write('win-box', write(opened.tunnelId, 3, 'x')),
      refused(DataRefusalCode.invalid, 'has taken 16 bytes'),
    );
    await expectLater(
      tunnels.write('other-box', write(opened.tunnelId, 16, 'x')),
      refused(DataRefusalCode.notFound, 'no tunnel'),
    );
    await tunnels.handle(HostRunsTunnelClose(opened.tunnelId), 'win-box');
    expect(await stream.ended, contains('closed the tunnel'));
    await echo.closedAt(0).timeout(const Duration(seconds: 5));
    expect(tunnels.openIds, isEmpty);
    // Closing again is not an error; writing is.
    await tunnels.close('win-box', opened.tunnelId);
    await expectLater(
      tunnels.write('win-box', write(opened.tunnelId, 16, 'x')),
      refused(DataRefusalCode.notFound, 'no tunnel'),
    );
  });

  test('the app closing its side ends the stream in words', () async {
    final opened = await tunnels.open('win-box', appId);
    final stream = follow(opened.tunnelId);
    await tunnels.write('win-box', write(opened.tunnelId, 0, 'hi'));
    await until(() => echo.connections.isNotEmpty);
    echo.connections.single.destroy();
    expect(await stream.ended, contains('the app closed the connection'));
    expect(tunnels.openIds, isEmpty);
  });

  test('closing the stream closes the tunnel', () async {
    final opened = await tunnels.open('win-box', appId);
    final subscription = tunnels.source
        .open(opened.tunnelId)
        .live
        .listen((_) {});
    await until(() => echo.connections.isNotEmpty);
    await subscription.cancel();
    await echo.closedAt(0).timeout(const Duration(seconds: 5));
    expect(tunnels.openIds, isEmpty);
  });

  test('refused for an app the peer did not start', () async {
    await expectLater(
      tunnels.open('other-box', appId),
      refused(DataRefusalCode.denied, 'not an app this machine runs'),
    );
    await expectLater(
      tunnels.open('win-box', '127.0.0.1:9/mine='),
      refused(DataRefusalCode.denied, 'not an app this machine runs'),
    );
    expect(echo.connections, isEmpty);
  });

  test('refused for an address off the loopback', () async {
    target[('win-box', 'far')] = Uri.parse('ws://192.168.1.20:8181/x=/ws');
    target[('win-box', 'named')] = Uri.parse('ws://example.com:8181/x=/ws');
    await expectLater(
      tunnels.open('win-box', 'far'),
      refused(DataRefusalCode.denied, 'loopback'),
    );
    await expectLater(
      tunnels.open('win-box', 'named'),
      refused(DataRefusalCode.denied, 'loopback'),
    );
  });

  test('a peer holds a bounded number of tunnels', () async {
    tunnels = HostTunnels(
      target: (device, app) => target[(device, app)],
      perPeer: 1,
    );
    addTearDown(tunnels.closeAll);
    await tunnels.open('win-box', appId);
    await expectLater(
      tunnels.open('win-box', appId),
      refused(DataRefusalCode.failed, 'the most it may'),
    );
  });

  test('an idle tunnel closes', () async {
    tunnels = HostTunnels(
      target: (device, app) => target[(device, app)],
      idle: const Duration(milliseconds: 50),
    );
    addTearDown(tunnels.closeAll);
    final opened = await tunnels.open('win-box', appId);
    final stream = follow(opened.tunnelId);
    expect(await stream.ended, contains('carried nothing'));
    expect(tunnels.openIds, isEmpty);
  });

  test('a burst is handed on in paced windows, every byte in order', () async {
    tunnels = HostTunnels(
      target: (device, app) => target[(device, app)],
      windowBytes: 1024,
      pace: const Duration(milliseconds: 5),
    );
    addTearDown(tunnels.closeAll);
    final opened = await tunnels.open('win-box', appId);
    final stream = follow(opened.tunnelId);
    final sent = StringBuffer();
    for (var i = 0; i < 40; i++) {
      final piece = '${'$i'.padLeft(4, '0')}${'.' * 996}';
      await tunnels.write(
        'win-box',
        write(opened.tunnelId, sent.length, piece),
      );
      sent.write(piece);
    }
    await until(() => stream.text.length == sent.length);
    expect('${stream.text}', '$sent');
  });

  test('a feed is followed once', () async {
    final opened = await tunnels.open('win-box', appId);
    tunnels.source.open(opened.tunnelId);
    expect(
      () => tunnels.source.open(opened.tunnelId),
      throwsA(isA<DataRefused>()),
    );
    expect(() => tunnels.source.open('t-none'), throwsA(isA<DataRefused>()));
  });
}
