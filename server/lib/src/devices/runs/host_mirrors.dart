import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:agent_cli/process.dart';
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_git/git.dart';
import 'package:karmashala_mcp/access.dart'
    show HandshakePermissions, SystemHandshakePermissions;
import 'package:path/path.dart' as p;

import '../peers/peer_checkout_sync.dart';

/// The largest bundle a peer may upload in one sync.
const int kHostSyncMaxBytes = 1024 * 1024 * 1024;

/// How long an upload nobody adds to is kept before it is dropped.
const Duration kHostSyncIdle = Duration(minutes: 10);

/// The mirrors this machine runs a peer's checkouts in
/// (docs/design/remote-devices.md P3): `hostRuns.syncBegin`, `syncChunk` and
/// `syncCommit` for the paired device that sends them. Bundles are staged
/// under `<data>/host-runs/uploads/<id>` (owner-only), and a whole one is
/// fetched into [hostMirrorPath] and checked out there.
///
/// `syncBegin` with `size` 0 only asks where the mirror stands: it answers
/// `alreadyAt`, or the mirror's head with no upload.
class HostMirrors {
  HostMirrors({
    required String dataDirectory,
    GitService? git,
    this.maxBytes = kHostSyncMaxBytes,
    this.idle = kHostSyncIdle,
    HandshakePermissions permissions = const SystemHandshakePermissions(),
    String Function()? newId,
  }) : _dataDirectory = dataDirectory,
       _git = git ?? GitService(const LocalCommandRunner()),
       _permissions = permissions,
       _newId = newId ?? _randomId;

  final String _dataDirectory;
  final GitService _git;
  final HandshakePermissions _permissions;
  final String Function() _newId;
  final int maxBytes;
  final Duration idle;

  final _uploads = <String, _Upload>{};
  final _mirrorTails = <String, Future<void>>{};
  bool _sweptLeftovers = false;

  String get _uploadsRoot => p.join(_dataDirectory, 'host-runs', 'uploads');

  /// Where [device]'s mirror of [project] lives.
  String mirrorPath(String device, String project) =>
      hostMirrorPath(_dataDirectory, device, project);

  /// Opens an upload of [request]'s bundle for [device], or answers
  /// `alreadyAt` when the mirror is at the snapshot already.
  Future<HostSyncStart> begin(String device, HostRunsSyncBegin request) async {
    final project = _project(request.project);
    final snapshot = request.snapshot.trim().toLowerCase();
    if (!_isSha(snapshot)) {
      throw DataRefused.invalid(
        '"${request.snapshot}" is not a commit id; send the snapshot\'s full '
        'hash.',
      );
    }
    if (request.size < 0 || request.size > maxBytes) {
      throw DataRefused.invalid(
        'A bundle of ${request.size} bytes is more than this machine takes '
        'in one sync (${maxBytes ~/ (1024 * 1024)} MiB).',
      );
    }
    final path = mirrorPath(device, project);
    final head = await _mirrorHead(device, project);
    if (head == snapshot) {
      return HostSyncStart(mirrorHead: head, alreadyAt: true, path: path);
    }
    if (request.size == 0) return HostSyncStart(mirrorHead: head, path: path);

    await _sweepLeftovers();
    final id = _newId();
    final directory = Directory(p.join(_uploadsRoot, id));
    try {
      await directory.create(recursive: true);
      if (!await _permissions.restrictDirectory(directory)) {
        throw const DataRefused(
          DataRefusalCode.failed,
          'The upload folder could not be made owner-only, so nothing is '
          'received.',
        );
      }
      final file = File(p.join(directory.path, 'bundle'));
      await file.writeAsBytes(const [], flush: true);
      final upload = _uploads[id] = _Upload(
        id: id,
        device: device,
        project: project,
        snapshot: snapshot,
        size: request.size,
        directory: directory,
        file: file,
      );
      _touch(upload);
    } on DataRefused {
      await _delete(directory);
      rethrow;
    } on FileSystemException catch (error) {
      await _delete(directory);
      throw DataRefused(
        DataRefusalCode.failed,
        'This machine could not make a place for the upload: '
        '${error.message}.',
      );
    }
    return HostSyncStart(uploadId: id, mirrorHead: head, path: path);
  }

  /// Appends one chunk of [device]'s upload, at the offset it has reached.
  Future<DataAck> chunk(String device, HostRunsSyncChunk request) async {
    final upload = _upload(device, request.uploadId);
    if (upload.busy) {
      throw const DataRefused.invalid(
        'A chunk of this upload is still being written; send chunks one at '
        'a time.',
      );
    }
    if (request.offset != upload.received) {
      throw DataRefused.invalid(
        'This chunk starts at byte ${request.offset}, but the upload has '
        '${upload.received}; send the chunk that starts there.',
      );
    }
    final List<int> bytes;
    try {
      bytes = base64Decode(request.base64);
    } on FormatException {
      throw const DataRefused.invalid('This chunk is not valid base64.');
    }
    if (bytes.length > kHostSyncChunkBytes) {
      throw DataRefused.invalid(
        'A chunk of ${bytes.length} bytes is more than the '
        '$kHostSyncChunkBytes one chunk may hold.',
      );
    }
    if (upload.received + bytes.length > upload.size) {
      throw DataRefused.invalid(
        'This chunk runs past the ${upload.size} bytes the upload began '
        'with.',
      );
    }
    upload.busy = true;
    try {
      // Not flushed: an upload never outlives this process, and a flush per
      // chunk took 100 ms each on a busy disk.
      await upload.file.writeAsBytes(bytes, mode: FileMode.append);
      upload.received += bytes.length;
    } on FileSystemException catch (error) {
      _drop(upload);
      throw DataRefused(
        DataRefusalCode.failed,
        'This machine could not write the upload (${error.message}); sync '
        'again.',
      );
    } finally {
      upload.busy = false;
    }
    _touch(upload);
    return const DataAck();
  }

  /// Fetches [device]'s whole upload into its mirror, checks the snapshot
  /// out there, and answers the mirror.
  Future<HostMirror> commit(String device, HostRunsSyncCommit request) async {
    final upload = _upload(device, request.uploadId);
    if (upload.busy) {
      throw const DataRefused.invalid(
        'A chunk of this upload is still being written; commit after it.',
      );
    }
    if (upload.received != upload.size) {
      throw DataRefused.invalid(
        'The upload has ${upload.received} of its ${upload.size} bytes; send '
        'the rest before committing.',
      );
    }
    _uploads.remove(upload.id);
    upload.timer?.cancel();
    final path = mirrorPath(device, upload.project);
    try {
      return await _serial(path, () => _land(upload, path));
    } finally {
      await _delete(upload.directory);
    }
  }

  Future<HostMirror> _land(_Upload upload, String path) async {
    final mirror = EnvironmentPath(environmentId: 'local', path: path);
    try {
      await Directory(path).create(recursive: true);
      final heads = await _git.bundleHeads(mirror, upload.file.path);
      final ref = [
        for (final MapEntry(:key, :value) in heads.entries)
          if (value == upload.snapshot) key,
      ].firstOrNull;
      if (ref == null) {
        throw DataRefused.invalid(
          'The bundle does not carry the snapshot ${_short(upload.snapshot)} '
          'it was begun for; sync again.',
        );
      }
      final head = await _git.receiveBundle(
        mirror,
        bundleFile: upload.file.path,
        ref: ref,
      );
      return HostMirror(path: path, head: head);
    } on GitException catch (error) {
      if (error.message.contains('prerequisite')) {
        throw DataRefused.invalid(
          'This machine\'s mirror lacks the commit the bundle builds on; send '
          'a full bundle. (${error.message})',
        );
      }
      throw DataRefused(
        DataRefusalCode.failed,
        'The bundle could not be brought into the mirror here: '
        '${error.message}',
      );
    } on CommandException catch (error) {
      throw DataRefused(
        DataRefusalCode.failed,
        'git could not be run on this machine: $error',
      );
    }
  }

  /// Drops every upload and its files.
  Future<void> close() async {
    for (final upload in _uploads.values.toList()) {
      _drop(upload);
    }
  }

  String _project(String project) {
    if (project.isEmpty || peerProjectKey(project) != project) {
      throw DataRefused.invalid(
        '"$project" is not a project key: letters, digits, "_" and "-" only.',
      );
    }
    return project;
  }

  Future<String?> _mirrorHead(String device, String project) async {
    try {
      return await _git.mirrorHead(
        EnvironmentPath(
          environmentId: 'local',
          path: mirrorPath(device, project),
        ),
      );
    } on CommandException {
      return null;
    }
  }

  _Upload _upload(String device, String id) {
    final upload = _uploads[id];
    if (upload == null) {
      throw DataRefused.notFound(
        'No upload "$id" here: it finished, or lay idle more than '
        '${idle.inMinutes} minutes and was dropped. Sync again.',
      );
    }
    if (upload.device != device) {
      throw const DataRefused.denied(
        'That upload belongs to another paired device.',
      );
    }
    return upload;
  }

  void _touch(_Upload upload) {
    upload.timer?.cancel();
    upload.timer = Timer(idle, () => _drop(upload));
  }

  void _drop(_Upload upload) {
    upload.timer?.cancel();
    if (_uploads[upload.id] == upload) _uploads.remove(upload.id);
    unawaited(_delete(upload.directory));
  }

  /// Uploads a previous run of the server left behind: nothing can finish
  /// them now.
  Future<void> _sweepLeftovers() async {
    if (_sweptLeftovers) return;
    _sweptLeftovers = true;
    final root = Directory(_uploadsRoot);
    try {
      if (!await root.exists()) return;
      await for (final entry in root.list()) {
        if (!_uploads.containsKey(p.basename(entry.path))) {
          await _delete(entry);
        }
      }
    } on FileSystemException {
      // Leftovers are only disk space; a new upload still has its own folder.
    }
  }

  /// Runs [work] after any landing already under way in the mirror at
  /// [path]: two fetches into one repository would fight over its locks.
  Future<T> _serial<T>(String path, Future<T> Function() work) {
    final previous = _mirrorTails[path] ?? Future<void>.value();
    final done = previous.then((_) => work());
    final tail = done.then<void>((_) {}, onError: (Object _) {});
    _mirrorTails[path] = tail;
    unawaited(
      tail.whenComplete(() {
        if (_mirrorTails[path] == tail) _mirrorTails.remove(path);
      }),
    );
    return done;
  }
}

class _Upload {
  _Upload({
    required this.id,
    required this.device,
    required this.project,
    required this.snapshot,
    required this.size,
    required this.directory,
    required this.file,
  });

  final String id;
  final String device;
  final String project;
  final String snapshot;
  final int size;
  final Directory directory;
  final File file;
  int received = 0;
  bool busy = false;
  Timer? timer;
}

Future<void> _delete(FileSystemEntity entity) async {
  try {
    if (await entity.exists()) await entity.delete(recursive: true);
  } on FileSystemException {
    // A folder Windows still holds a handle on; the next sweep takes it.
  }
}

bool _isSha(String value) =>
    RegExp(r'^[0-9a-f]{40}([0-9a-f]{24})?$').hasMatch(value);

String _short(String sha) => sha.length > 12 ? sha.substring(0, 12) : sha;

String _randomId() {
  final random = Random.secure();
  return [
    for (var i = 0; i < 16; i++)
      random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();
}
