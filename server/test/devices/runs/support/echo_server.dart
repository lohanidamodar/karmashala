import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';

/// A real TCP server on the loopback that writes back whatever it reads —
/// a stand-in for an app's VM service. Closed after the test.
class EchoServer {
  EchoServer._(this._server) {
    _server.listen((socket) {
      connections.add(socket);
      final closed = Completer<void>();
      _closed.add(closed);
      socket.listen(
        socket.add,
        onDone: () {
          if (!closed.isCompleted) closed.complete();
          socket.destroy();
        },
        onError: (Object _) {
          if (!closed.isCompleted) closed.complete();
        },
      );
    });
  }

  static Future<EchoServer> start() async {
    final server = EchoServer._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    );
    addTearDown(server.close);
    return server;
  }

  final ServerSocket _server;

  /// Every connection taken, server side.
  final connections = <Socket>[];
  final _closed = <Completer<void>>[];

  int get port => _server.port;

  /// Completes when connection [index] has been closed by the other end.
  Future<void> closedAt(int index) => _closed[index].future;

  Future<void> close() async {
    for (final socket in connections) {
      socket.destroy();
    }
    await _server.close();
  }
}
