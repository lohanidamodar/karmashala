/// Runs on another machine (docs/design/remote-devices.md, P3).
library;

/// The decoded bytes one `hostRuns.syncChunk` carries at most: well under the
/// relay's 1 MiB frame once base64 and JSON are added.
const int kHostSyncChunkBytes = 512 * 1024;

/// The source name of a run's terminal output on the machine that hosts it.
/// The key is the run's pane id there (`<peer>/<paneId>` on a server that
/// relays it). Each item is `{"b": <base64 bytes>}`; the first batch is the
/// recent output, then what the run prints.
const String kRunOutputStream = 'run.output';

/// What `hostRuns.syncBegin` answers.
final class HostSyncStart {
  const HostSyncStart({
    this.uploadId,
    this.mirrorHead,
    this.alreadyAt = false,
    this.path,
  });

  /// Where the chunks go; null when [alreadyAt].
  final String? uploadId;

  /// The commit the mirror holds now, or null for a mirror not made yet: a
  /// peer bundles only what lies past it next time.
  final String? mirrorHead;

  /// The mirror is at the snapshot already.
  final bool alreadyAt;

  /// The mirror's folder on that machine, as [HostMirror.path], so a peer
  /// told [alreadyAt] still knows where it is.
  final String? path;

  Map<String, Object?> toJson() => {
    'uploadId': ?uploadId,
    'mirrorHead': ?mirrorHead,
    if (alreadyAt) 'alreadyAt': true,
    'path': ?path,
  };

  static HostSyncStart fromJson(Map<String, Object?> json) => HostSyncStart(
    uploadId: json['uploadId'] as String?,
    mirrorHead: json['mirrorHead'] as String?,
    alreadyAt: json['alreadyAt'] == true,
    path: json['path'] as String?,
  );
}

/// A checkout's mirror on the machine that runs it.
final class HostMirror {
  const HostMirror({required this.path, required this.head});

  /// Its folder on that machine — the same for every sync, so a hot reload
  /// reads the files it just got.
  final String path;
  final String head;

  Map<String, Object?> toJson() => {'path': path, 'head': head};

  static HostMirror fromJson(Map<String, Object?> json) =>
      HostMirror(path: json['path']! as String, head: json['head']! as String);
}
