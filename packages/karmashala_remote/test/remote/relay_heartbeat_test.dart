/// The heartbeat on a slow link: the pong waits behind whatever the relay is
/// already sending, so data that keeps arriving must count as proof of life.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:karmashala_relay/karmashala_relay.dart';
import 'package:karmashala_remote/remote.dart';
import 'package:test/test.dart';

import './transport_harness.dart';

final _rendezvous = RendezvousId.parse('0123456789abcdef0123456789abcdef');

void main() {
  test(
    'a download slower than the heartbeat does not hang the link up',
    () async {
      final relay = await RelayServer.bind(address: '127.0.0.1', port: 0);
      addTearDown(relay.close);
      final slow = await _SlowDownlink.to(relay.port);
      addTearDown(slow.close);

      final host = RelayTransport(
        endpoint: RelayTransport.endpointFor(
          Uri.parse('http://127.0.0.1:${relay.port}'),
          _rendezvous,
        ),
        backoff: fastBackoff(),
      )..start();
      addTearDown(host.close);
      final phone = RelayTransport(
        endpoint: RelayTransport.endpointFor(
          Uri.parse('http://127.0.0.1:${slow.port}'),
          _rendezvous,
        ),
        backoff: fastBackoff(),
        heartbeat: const Duration(milliseconds: 400),
      )..start();
      addTearDown(phone.close);
      final states = StateLog(phone);
      await StateLog(host).waitFor(TransportState.connected);
      await states.waitFor(TransportState.connected);

      var got = 0;
      phone.frames.listen((_) => got++);
      // Three seconds of data at the proxy's megabyte a second.
      const frames = 60;
      for (var i = 0; i < frames; i++) {
        host.send(Uint8List(50 * 1024));
      }
      final deadline = DateTime.now().add(const Duration(seconds: 20));
      while (got < frames && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }

      expect(states.seen, isNot(contains(TransportState.disconnected)));
      expect(got, frames);
    },
  );
}

/// A TCP proxy whose server-to-client half carries about a megabyte a second,
/// in order, as a phone's downlink does.
class _SlowDownlink {
  _SlowDownlink._(this._server);

  static Future<_SlowDownlink> to(int upstream) async {
    final server = await ServerSocket.bind('127.0.0.1', 0);
    final proxy = _SlowDownlink._(server);
    server.listen((client) async {
      final up = await Socket.connect('127.0.0.1', upstream);
      proxy._sockets.addAll([client, up]);
      client.listen(up.add, onError: (_) {}, onDone: up.destroy);
      final waiting = Queue<Uint8List>();
      up.listen(
        (chunk) {
          for (var at = 0; at < chunk.length; at += 10 * 1024) {
            waiting.add(
              Uint8List.sublistView(
                chunk,
                at,
                at + 10 * 1024 < chunk.length ? at + 10 * 1024 : chunk.length,
              ),
            );
          }
        },
        onError: (_) {},
        onDone: client.destroy,
      );
      proxy._timers.add(
        Timer.periodic(const Duration(milliseconds: 10), (_) {
          if (waiting.isNotEmpty) client.add(waiting.removeFirst());
        }),
      );
      unawaited(client.done.catchError((Object _) {}));
      unawaited(up.done.catchError((Object _) {}));
    });
    return proxy;
  }

  final ServerSocket _server;
  final List<Socket> _sockets = [];
  final List<Timer> _timers = [];

  int get port => _server.port;

  Future<void> close() async {
    for (final timer in _timers) {
      timer.cancel();
    }
    for (final socket in _sockets) {
      socket.destroy();
    }
    await _server.close();
  }
}
