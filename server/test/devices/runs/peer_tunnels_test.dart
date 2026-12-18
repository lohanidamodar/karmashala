import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_host/src/data/data_streams.dart';
import 'package:karmashala_host/src/devices/peers/device_peer_store.dart';
import 'package:karmashala_host/src/devices/peers/peer_link.dart';
import 'package:karmashala_host/src/devices/runs/host_tunnels.dart';
import 'package:karmashala_host/src/devices/runs/peer_flutter_runs.dart';
import 'package:karmashala_host/src/devices/runs/peer_tunnels.dart';
import 'package:test/test.dart';

import '../peers/support/fake_peers.dart';
import 'support/echo_server.dart';

/// Windows reaching a Flutter app's VM service on a paired Mac (remote
/// devices P3): the app's address is answered as a listener here, and a
/// client connecting to it talks to the app through the peer link — here a
/// fake link backed by the Mac's real [HostTunnels] and a real TCP echo
/// server standing in for the VM service.
void main() {
  const record = DevicePeerRecord(id: 'mac', name: 'Studio Mac', hostId: 'h');
  const appId = '127.0.0.1:53119/AbCd=';
  late EchoServer echo;
  late HostTunnels mac;
  late FakePeerSession session;
  late PeerLink link;
  late PeerTunnels tunnels;
  late PeerFlutterRuns runs;
  late List<Map<String, Object?>> listed;

  /// The Mac's stream [key] as its link would relay it: gated as the Mac's
  /// host server gates a `device_runs` link, each item in a batch, the end
  /// in words.
  Stream<DataStreamItems> relay(String source, String key) {
    expect(source, kTunnelBytesStream);
    late final StreamController<DataStreamItems> out;
    StreamSubscription<Object?>? subscription;
    void end(String words) {
      if (out.isClosed) return;
      out.add(DataStreamItems(0, const [], ended: words));
      unawaited(out.close());
    }

    out = StreamController<DataStreamItems>(
      onListen: () {
        final refusal = mac.followRefusal('win-box', key);
        if (refusal != null) return end(refusal);
        final DataStreamFeed feed;
        try {
          feed = mac.source.open(key);
        } on DataRefused catch (error) {
          return end(error.message);
        }
        subscription = feed.live.listen(
          (item) => out.add(DataStreamItems(0, [item])),
          onError: (Object error) => end('$error'),
          onDone: () => end('the source ended'),
        );
      },
      onCancel: () => subscription?.cancel(),
    );
    return out.stream;
  }

  setUp(() async {
    echo = await EchoServer.start();
    mac = HostTunnels(
      target: (device, app) => device == 'win-box' && app == appId
          ? Uri.parse('ws://127.0.0.1:${echo.port}/AbCd=/ws')
          : null,
    );
    addTearDown(mac.closeAll);
    listed = [
      {
        'id': appId,
        'label': 'demo',
        'vmServiceUri': 'ws://$appId/ws',
        'discoveredBy': 'uriFile',
        'reachability': 'attached',
        'observedAt': '2026-12-11T10:00:00.000Z',
      },
    ];
    session = FakePeerSession(
      (request) => switch (request) {
        HostRunsTunnelOpen() ||
        HostRunsTunnelWrite() ||
        HostRunsTunnelClose() => mac.handle(
          request as HostRunsRequest<Object?>,
          'win-box',
        ),
        HostRunsCall(tool: 'flutter_apps') => {'apps': listed},
        _ => throw const DataRefused.denied('unexpected'),
      },
      stream: relay,
    );
    link = PeerLink(
      peer: record,
      connect: (_, _) async => session,
      pairing: () async => fakePairing(),
    );
    addTearDown(link.close);
    link.start();
    await link.firstOutcome;
    tunnels = PeerTunnels(link: (id) => id == 'mac' ? link : null);
    addTearDown(tunnels.close);
    runs = PeerFlutterRuns(
      link: (id) => id == 'mac' ? link : null,
      links: () => [link],
      appsFresh: Duration.zero,
    )..tunnels = tunnels;
  });

  Future<Uri> localAddress() async {
    final apps = await runs.apps();
    final row = apps.single.rows.single;
    expect(row['id'], 'mac/$appId');
    expect(row['remoteVmServiceUri'], 'ws://$appId/ws');
    final local = Uri.parse(row['vmServiceUri']! as String);
    expect(local.scheme, 'ws');
    expect(local.host, '127.0.0.1');
    expect(local.path, '/AbCd=/ws');
    expect(local.port, isNot(53119));
    return local;
  }

  /// A client of the local address: what it reads, and when it is closed.
  Future<({Socket socket, StringBuffer read, Future<void> done})> connect(
    Uri local,
  ) async {
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      local.port,
    );
    final read = StringBuffer();
    final done = Completer<void>();
    socket.listen(
      (Uint8List data) => read.write(utf8.decode(data)),
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
      onError: (Object _) {
        if (!done.isCompleted) done.complete();
      },
    );
    return (socket: socket, read: read, done: done.future);
  }

  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 300 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(done(), isTrue);
  }

  test('a client of the local address talks to the app on the Mac, and '
      'closing it closes the Mac\'s end', () async {
    final local = await localAddress();
    // The same listener for the same app: its address is stable.
    expect(await localAddress(), local);
    final client = await connect(local);
    const hello = 'GET /AbCd=/ws HTTP/1.1\r\n\r\n';
    client.socket.write(hello);
    await until(() => '${client.read}' == hello);
    // A larger exchange, more than one write's worth, comes back whole.
    final big = List.generate(
      kHostTunnelChunkBytes * 3 + 17,
      (i) => String.fromCharCode(97 + i % 26),
    ).join();
    client.socket.write(big);
    await until(() => client.read.length == hello.length + big.length);
    expect('${client.read}', '$hello$big');
    expect(session.opened.single, (kTunnelBytesStream, mac.openIds.single));
    await client.socket.close();
    await echo.closedAt(0).timeout(const Duration(seconds: 5));
    await until(() => mac.openIds.isEmpty);
  });

  test('the app closing its side closes the client', () async {
    final client = await connect(await localAddress());
    client.socket.write('hello');
    await until(() => '${client.read}' == 'hello');
    echo.connections.single.destroy();
    await client.done.timeout(const Duration(seconds: 5));
    await until(() => mac.openIds.isEmpty);
  });

  test('a listing that no longer names the app closes its listener', () async {
    final local = await localAddress();
    final client = await connect(local);
    client.socket.write('hi');
    await until(() => '${client.read}' == 'hi');
    listed = [];
    await runs.apps();
    expect(tunnels.listening, isEmpty);
    await client.done.timeout(const Duration(seconds: 5));
    await expectLater(
      Socket.connect(InternetAddress.loopbackIPv4, local.port),
      throwsA(isA<SocketException>()),
    );
  });

  test('the peer dropping closes its listeners', () async {
    final local = await localAddress();
    session.drop();
    await until(() => tunnels.listening.isEmpty);
    await expectLater(
      Socket.connect(InternetAddress.loopbackIPv4, local.port),
      throwsA(isA<SocketException>()),
    );
  });

  test('an app the Mac does not run for this machine: the connection is '
      'closed, and so is its listener', () async {
    final local = await tunnels.localUri(
      'mac',
      '127.0.0.1:9/other=',
      Uri.parse('ws://127.0.0.1:9/other=/ws'),
    );
    final client = await connect(local);
    await client.done.timeout(const Duration(seconds: 5));
    await until(() => tunnels.listening.isEmpty);
    expect(echo.connections, isEmpty);
  });
}
