part of '../data_request.dart';

// Runs on another machine (docs/design/remote-devices.md, P3): what a peer
// holding `device_runs` asks of the machine it runs Flutter apps on. A
// checkout is synced into a mirror there as git bundles, `flutter run` is
// started against that machine's own device, and the run's apps are then
// driven through the flutter_* tools under the peer's own ids.

DataRequest<Object?>? _hostRunsRequestFromJson(String kind, _Arguments args) =>
    switch (kind) {
      HostRunsSyncBegin.name => HostRunsSyncBegin(
        project: args.string('project'),
        snapshot: args.string('snapshot'),
        size: args.integer('size'),
      ),
      HostRunsSyncChunk.name => HostRunsSyncChunk(
        uploadId: args.string('uploadId'),
        offset: args.integer('offset'),
        base64: args.string('b'),
      ),
      HostRunsSyncCommit.name => HostRunsSyncCommit(args.string('uploadId')),
      HostRunsFlutterRun.name => HostRunsFlutterRun(
        project: args.string('project'),
        deviceId: args.string('deviceId'),
        arguments: args.strings('arguments', orEmpty: true),
        directory: args.optionalString('directory'),
      ),
      HostRunsCall.name => HostRunsCall(
        tool: args.string('tool'),
        arguments: args.value('arguments', (json) => json),
      ),
      _ => null,
    };

/// What a peer holding `device_runs` asks of this machine. Answered when the
/// work is done.
sealed class HostRunsRequest<R> extends DataRequest<R> {
  const HostRunsRequest();
}

/// Starts syncing a checkout into this machine's mirror of it: [project] is
/// the peer's stable key for the checkout (no separators), [snapshot] the
/// commit the bundle brings the mirror to, [size] the bundle's bytes.
/// Answered with the upload id, and the commit the mirror already holds so
/// the peer can send a smaller bundle next time — or `alreadyAt` when the
/// mirror is at [snapshot] already and nothing need be sent.
final class HostRunsSyncBegin extends HostRunsRequest<HostSyncStart> {
  const HostRunsSyncBegin({
    required this.project,
    required this.snapshot,
    required this.size,
  });

  static const String name = 'hostRuns.syncBegin';

  final String project;
  final String snapshot;
  final int size;

  @override
  String get kind => name;

  @override
  Map<String, Object?> argumentsToJson() => {
    'project': project,
    'snapshot': snapshot,
    'size': size,
  };

  @override
  Object? resultToJson(HostSyncStart result) => result.toJson();

  @override
  HostSyncStart resultFromJson(Object? json) =>
      _decode(kind, () => HostSyncStart.fromJson(_object(json, kind)));
}

/// One piece of a bundle, at most [kHostSyncChunkBytes] decoded, in order.
final class HostRunsSyncChunk extends HostRunsRequest<DataAck> {
  const HostRunsSyncChunk({
    required this.uploadId,
    required this.offset,
    required this.base64,
  });

  static const String name = 'hostRuns.syncChunk';

  final String uploadId;
  final int offset;
  final String base64;

  @override
  String get kind => name;

  @override
  Map<String, Object?> argumentsToJson() => {
    'uploadId': uploadId,
    'offset': offset,
    'b': base64,
  };

  @override
  Object? resultToJson(DataAck result) => null;

  @override
  DataAck resultFromJson(Object? json) => const DataAck();
}

/// The bundle is whole: fetch it into the mirror and check the snapshot out
/// there. Answered with the mirror as it now stands.
final class HostRunsSyncCommit extends HostRunsRequest<HostMirror> {
  const HostRunsSyncCommit(this.uploadId);

  static const String name = 'hostRuns.syncCommit';

  final String uploadId;

  @override
  String get kind => name;

  @override
  Map<String, Object?> argumentsToJson() => {'uploadId': uploadId};

  @override
  Object? resultToJson(HostMirror result) => result.toJson();

  @override
  HostMirror resultFromJson(Object? json) =>
      _decode(kind, () => HostMirror.fromJson(_object(json, kind)));
}

/// `flutter run` in [project]'s mirror against this machine's own
/// [deviceId], with [arguments] already resolved by the peer from its run
/// configuration. Answered with the flutter_run tool's own result (its
/// `paneId`, and `appId` once the app announced itself).
final class HostRunsFlutterRun extends HostRunsRequest<Object?> {
  const HostRunsFlutterRun({
    required this.project,
    required this.deviceId,
    this.arguments = const [],
    this.directory,
  });

  static const String name = 'hostRuns.flutterRun';

  final String project;
  final String deviceId;
  final List<String> arguments;

  /// The Flutter project's folder inside the mirror, relative and
  /// `/`-separated (`app`, `packages/mobile`), when it is not the checkout's
  /// root; null for the root.
  final String? directory;

  @override
  String get kind => name;

  @override
  Map<String, Object?> argumentsToJson() => {
    'project': project,
    'deviceId': deviceId,
    'arguments': arguments,
    'directory': ?directory,
  };

  @override
  Object? resultToJson(Object? result) => result;

  @override
  Object? resultFromJson(Object? json) => json;
}

/// One flutter_* tool on a run this machine hosts for the peer, with this
/// machine's own `appId`/`paneId` in [arguments]: `flutter_reload`,
/// `flutter_logs`, `flutter_pick_widget`, `flutter_apps`, and
/// `flutter_run` with `action` stop or status. Answered with the tool's own
/// result.
final class HostRunsCall extends HostRunsRequest<Object?> {
  const HostRunsCall({required this.tool, required this.arguments});

  static const String name = 'hostRuns.call';

  final String tool;
  final Map<String, Object?> arguments;

  @override
  String get kind => name;

  @override
  Map<String, Object?> argumentsToJson() => {
    'tool': tool,
    'arguments': arguments,
  };

  @override
  Object? resultToJson(Object? result) => result;

  @override
  Object? resultFromJson(Object? json) => json;
}
