part of '../data_request.dart';

// A tunnel to a run's VM service (docs/design/remote-devices.md P3, §5 step
// 5): the machine that hosts a peer's run opens a TCP connection to that
// app's VM service on its own loopback, and the bytes cross the peer link —
// the peer's writes as `hostRuns.tunnelWrite`, the app's answers as the
// [kTunnelBytesStream] stream. So DevTools, an IDE or `flutter attach` on
// the peer reaches an app that listens only on the other machine.

/// The source name of a tunnel's bytes from the app, keyed by the tunnel id
/// `hostRuns.tunnelOpen` answered. Each item is `{"b": <base64 bytes>}`, in
/// order; the stream ends, with words, when the tunnel closes on either
/// side. A batch with any `dropped` item has lost bytes: the tunnel is
/// broken and is closed.
const String kTunnelBytesStream = 'tunnel.bytes';

/// The decoded bytes one `hostRuns.tunnelWrite` — and one item of a
/// [kTunnelBytesStream] — carries at most.
const int kHostTunnelChunkBytes = 64 * 1024;

DataRequest<Object?>? _hostTunnelRequestFromJson(
  String kind,
  _Arguments args,
) => switch (kind) {
  HostRunsTunnelOpen.name => HostRunsTunnelOpen(args.string('appId')),
  HostRunsTunnelWrite.name => HostRunsTunnelWrite(
    tunnelId: args.string('tunnelId'),
    offset: args.integer('offset'),
    base64: args.string('b'),
  ),
  HostRunsTunnelClose.name => HostRunsTunnelClose(args.string('tunnelId')),
  _ => null,
};

/// What `hostRuns.tunnelOpen` answers: the tunnel's id, which keys its
/// [kTunnelBytesStream] and every write to it.
final class HostTunnelOpened {
  const HostTunnelOpened(this.tunnelId);

  final String tunnelId;

  Map<String, Object?> toJson() => {'tunnelId': tunnelId};

  static HostTunnelOpened fromJson(Map<String, Object?> json) =>
      HostTunnelOpened(json['tunnelId']! as String);
}

/// Opens a TCP connection to the VM service of [appId] — an app this
/// machine runs for the peer that asks, in this machine's own ids — on this
/// machine's loopback. Answered with the tunnel's id; follow
/// [kTunnelBytesStream] at it for what the app sends.
final class HostRunsTunnelOpen extends HostRunsRequest<HostTunnelOpened> {
  const HostRunsTunnelOpen(this.appId);

  static const String name = 'hostRuns.tunnelOpen';

  final String appId;

  @override
  String get kind => name;

  @override
  Map<String, Object?> argumentsToJson() => {'appId': appId};

  @override
  Object? resultToJson(HostTunnelOpened result) => result.toJson();

  @override
  HostTunnelOpened resultFromJson(Object? json) =>
      _decode(kind, () => HostTunnelOpened.fromJson(_object(json, kind)));
}

/// Bytes for the app, at most [kHostTunnelChunkBytes] decoded. [offset] is
/// how many bytes the peer has written to this tunnel before these: writes
/// are taken in order, and one out of order is refused. Answered once the
/// bytes are handed to the app's connection.
final class HostRunsTunnelWrite extends HostRunsRequest<DataAck> {
  const HostRunsTunnelWrite({
    required this.tunnelId,
    required this.offset,
    required this.base64,
  });

  static const String name = 'hostRuns.tunnelWrite';

  final String tunnelId;
  final int offset;
  final String base64;

  @override
  String get kind => name;

  @override
  Map<String, Object?> argumentsToJson() => {
    'tunnelId': tunnelId,
    'offset': offset,
    'b': base64,
  };

  @override
  Object? resultToJson(DataAck result) => null;

  @override
  DataAck resultFromJson(Object? json) => const DataAck();
}

/// Closes the tunnel and its connection to the app; its stream ends. A
/// tunnel already closed is not an error.
final class HostRunsTunnelClose extends HostRunsRequest<DataAck> {
  const HostRunsTunnelClose(this.tunnelId);

  static const String name = 'hostRuns.tunnelClose';

  final String tunnelId;

  @override
  String get kind => name;

  @override
  Map<String, Object?> argumentsToJson() => {'tunnelId': tunnelId};

  @override
  Object? resultToJson(DataAck result) => null;

  @override
  DataAck resultFromJson(Object? json) => const DataAck();
}
