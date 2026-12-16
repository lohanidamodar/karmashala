/// What the relay log says, how often, and what it never says.
library;

import 'dart:async';
import 'dart:io';

import 'package:karmashala_relay/karmashala_relay.dart';
import 'package:karmashala_remote/remote.dart';
import 'package:test/test.dart';

import './transport_harness.dart';

final _rendezvous = RendezvousId.parse('0123456789abcdef0123456789abcdef');

RelayLinkEvent _closed({
  bool heardPeer = false,
  int? code = 1000,
  String relay = 'relay.example.test',
}) => RelayLinkEvent(
  relay: relay,
  kind: RelayLinkEventKind.closed,
  heardPeer: heardPeer,
  closeCode: code,
  held: const Duration(seconds: 68),
  retryIn: const Duration(milliseconds: 900),
);

RelayLinkEvent _failed(String error) => RelayLinkEvent(
  relay: 'relay.example.test',
  kind: RelayLinkEventKind.failed,
  error: error,
  retryIn: const Duration(seconds: 4),
);

void main() {
  group('the log', () {
    late List<String> lines;
    late Duration now;
    late RelayLinkLog log;

    setUp(() {
      lines = [];
      now = Duration.zero;
      log = RelayLinkLog(lines.add, clock: () => now);
    });

    test(
      'a connection a device was on says its code, its age and the wait',
      () {
        log.note(_closed(heardPeer: true));
        expect(lines.single, contains('relay.example.test'));
        expect(lines.single, contains('1000'));
        expect(lines.single, contains('68s'));
        expect(lines.single, contains('0.9s'));
      },
    );

    test('eighteen idle listeners sent away are one line, then a count', () {
      for (var i = 0; i < 18; i++) {
        log.note(_closed(code: 4408));
      }
      expect(lines, hasLength(1));
      now += kRelayLogWindow;
      log.note(_closed(code: 4408));
      expect(lines, hasLength(2));
      expect(lines.last, contains('17 more'));
    });

    test('a relay that is down is said once a window, and its return once', () {
      for (var i = 0; i < 40; i++) {
        log.note(_failed('refused'));
      }
      expect(lines, hasLength(1));
      for (var i = 0; i < 18; i++) {
        log.note(
          const RelayLinkEvent(
            relay: 'relay.example.test',
            kind: RelayLinkEventKind.recovered,
            failures: 5,
          ),
        );
      }
      expect(lines, hasLength(2));
      expect(lines.last, contains('after 5 failed'));
    });

    test('idle noise never hides a device\'s own drop, nor one relay '
        'another\'s', () {
      log
        ..note(_closed())
        ..note(_closed())
        ..note(_closed(heardPeer: true))
        ..note(_closed(relay: 'other.example.test'));
      expect(lines, hasLength(3));
    });

    test('a device\'s link that flaps is bounded too', () {
      for (var i = 0; i < 500; i++) {
        log.note(_closed(heardPeer: true));
      }
      expect(lines.length, lessThanOrEqualTo(20));
    });
  });

  group('the transport', () {
    Future<RelayLinkEvent> first(
      RelayTransport Function(void Function(RelayLinkEvent)) build,
    ) async {
      final heard = Completer<RelayLinkEvent>();
      final transport = build((event) {
        if (!heard.isCompleted) heard.complete(event);
      })..start();
      addTearDown(transport.close);
      return heard.future.timeout(const Duration(seconds: 10));
    }

    test('reports the code a relay hung up with', () async {
      final relay = await RelayServer.bind(
        address: '127.0.0.1',
        port: 0,
        options: const RelayOptions(loneTimeout: Duration(milliseconds: 100)),
      );
      addTearDown(relay.close);
      final event = await first(
        (onLink) => RelayTransport(
          endpoint: RelayTransport.endpointFor(
            Uri.parse('http://127.0.0.1:${relay.port}'),
            _rendezvous,
          ),
          backoff: fastBackoff(),
          onLink: onLink,
        ),
      );
      expect(event.kind, RelayLinkEventKind.closed);
      expect(event.closeCode, 4408);
      expect(event.heardPeer, isFalse);
      expect(event.retryIn, isNotNull);
    });

    test(
      'reports a failed dial, without the rendezvous or the token',
      () async {
        // Answers every upgrade with a refusal: `dart:io` then quotes the URL.
        final server = await HttpServer.bind('127.0.0.1', 0);
        addTearDown(() => server.close(force: true));
        server.listen((request) {
          request.response.statusCode = 503;
          unawaited(request.response.close());
        });
        const token = 'abcdefghijklmnopqrstuvwxyz0123456789';
        final event = await first(
          (onLink) => RelayTransport(
            endpoint: RelayTransport.endpointFor(
              Uri.parse('http://127.0.0.1:${server.port}/k/$token'),
              _rendezvous,
            ),
            backoff: fastBackoff(),
            onLink: onLink,
          ),
        );
        expect(event.kind, RelayLinkEventKind.failed);
        expect(event.error, contains('503'));
        expect(event.error, isNot(contains(token)));
        expect(event.error, isNot(contains(_rendezvous.value)));
      },
    );

    test('says nothing when its owner closes it', () async {
      final relay = await RelayServer.bind(address: '127.0.0.1', port: 0);
      addTearDown(relay.close);
      final events = <RelayLinkEvent>[];
      final transport = RelayTransport(
        endpoint: RelayTransport.endpointFor(
          Uri.parse('http://127.0.0.1:${relay.port}'),
          _rendezvous,
        ),
        backoff: fastBackoff(),
        onLink: events.add,
      )..start();
      await StateLog(transport).waitFor(TransportState.connected);
      await transport.close();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(events, isEmpty);
    });
  });
}
