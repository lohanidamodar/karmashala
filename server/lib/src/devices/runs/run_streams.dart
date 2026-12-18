import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';

import '../../data/data_streams.dart';
import '../peers/peer_link.dart';

// The streams of a run (docs/design/remote-devices.md P3): a run's terminal
// output ([kRunOutputStream]) and an app's console (`flutter.logs`), served
// for this machine's own runs and relayed from a peer for a `<peer>/` key.

/// A pane's raw output on this machine: at most the recent bytes, then each
/// chunk as it is written; null for a pane this machine does not hold.
typedef RunOutputOf =
    ({Uint8List recent, Stream<Uint8List> live})? Function(String paneId);

/// Looks a paired peer up by id; null for none.
typedef PeerLinkOf = PeerLink? Function(String peerId);

/// [kRunOutputStream]: a run's terminal output by pane id, each item
/// `{"b": <base64 bytes>}` — the first the recent output, then what the run
/// writes. A key `<peer>/<paneId>` is that peer's own stream of `<paneId>`,
/// relayed unchanged.
class RunOutputSource implements DataStreamSource {
  RunOutputSource({required RunOutputOf outputOf, PeerLinkOf? peer})
    : _outputOf = outputOf,
      _peer = peer;

  final RunOutputOf _outputOf;
  final PeerLinkOf? _peer;

  @override
  DataStreamFeed open(String key) {
    final remote = splitRemoteDeviceId(key);
    if (remote != null) {
      return relayFromPeer(
        _peer,
        kRunOutputStream,
        remote.peerId,
        remote.localId,
      );
    }
    final output =
        _outputOf(key) ??
        (throw DataRefused.notFound(
          'no run "$key" is held by this server, or its session is gone',
        ));
    return DataStreamFeed([
      if (output.recent.isNotEmpty) {'b': base64.encode(output.recent)},
    ], output.live.map((bytes) => {'b': base64.encode(bytes)}));
  }
}

/// [local] for this machine's keys, and a key whose part before the first
/// `/` names a paired peer relayed from that peer's own [source]. An app id
/// holds a `/` of its own (`127.0.0.1:53119/AbCd=`), so only a known peer's
/// id makes a key remote.
class PeerRelayedSource implements DataStreamSource {
  PeerRelayedSource({
    required DataStreamSource local,
    required this.source,
    PeerLinkOf? peer,
  }) : _local = local,
       _peer = peer;

  final DataStreamSource _local;
  final String source;
  final PeerLinkOf? _peer;

  @override
  DataStreamFeed open(String key) {
    final remote = splitRemoteDeviceId(key);
    if (remote != null && _peer?.call(remote.peerId) != null) {
      return relayFromPeer(_peer, source, remote.peerId, remote.localId);
    }
    return _local.open(key);
  }
}

/// The peer [peerId]'s own stream [source] at [localKey], as a feed here.
DataStreamFeed relayFromPeer(
  PeerLinkOf? peer,
  String source,
  String peerId,
  String localKey,
) {
  final link =
      peer?.call(peerId) ??
      (throw DataRefused.notFound(
        'No machine "$peerId" is paired for devices.',
      ));
  final Stream<DataStreamItems> upstream;
  try {
    upstream = link.openStream(source, localKey);
  } on PeerUnavailable catch (error) {
    throw DataRefused.unavailable(error.message);
  }
  return DataStreamFeed(const [], relayItems(upstream, link.peer.name));
}

/// [upstream] — a peer's batches — as one live stream of its items,
/// unchanged. The end is the peer's own words, after [peerName].
Stream<Object?> relayItems(Stream<DataStreamItems> upstream, String peerName) {
  late final StreamController<Object?> out;
  StreamSubscription<DataStreamItems>? subscription;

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
          batch.items.forEach(out.add);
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
