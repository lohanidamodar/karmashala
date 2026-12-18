import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agent_cli/process.dart';
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_git/git.dart';

import 'device_peers.dart';
import 'peer_checkout_sync.dart';

/// Sends [request] to the peer [peerId] and answers its result; throws
/// [DataRefused] — `unavailable` for a peer that is not connected,
/// `notFound` for one that is not paired.
typedef PeerRequest =
    Future<R> Function<R>(String peerId, DataRequest<R> request);

/// [PeerCheckoutSync] over `hostRuns.sync*` (docs/design/remote-devices.md
/// P3): the checkout is snapshotted — uncommitted and untracked work
/// included, nothing the user sees touched — into a ref of its own, bundled
/// in full or past what the peer's mirror already holds, and sent in
/// [chunkBytes] pieces.
///
/// The commit each peer's mirror is at is remembered per (peer, project)
/// while this server runs. One sync per (peer, project) runs at a time; a
/// second waits for the first and then checks again, which is usually
/// `alreadyAt`.
class ServerPeerCheckoutSync implements PeerCheckoutSync {
  ServerPeerCheckoutSync({
    required PeerRequest request,
    GitService? git,
    this.chunkBytes = kHostSyncChunkBytes,
    void Function(String message)? log,
  }) : _request = request,
       _git = git ?? GitService(const LocalCommandRunner()),
       _log = log ?? _silent;

  /// Syncs to the peers [peers] holds links to.
  factory ServerPeerCheckoutSync.overPeers(
    DevicePeers peers, {
    GitService? git,
    void Function(String message)? log,
  }) => ServerPeerCheckoutSync(
    request: <R>(String peerId, DataRequest<R> request) {
      final link = peers.link(peerId);
      if (link == null) {
        return Future<R>.error(
          DataRefused.notFound('No machine "$peerId" is paired for devices.'),
        );
      }
      return link.request(request);
    },
    git: git,
    log: log,
  );

  final PeerRequest _request;
  final GitService _git;
  final void Function(String message) _log;
  final int chunkBytes;

  final _mirrors = <String, HostMirror>{};
  final _tails = <String, Future<void>>{};

  /// What the last sync of [project] to [peerId] left the mirror at, while
  /// this server has run.
  HostMirror? lastMirror(String peerId, String project) =>
      _mirrors[_key(peerId, project)];

  @override
  Future<HostMirror> sync({
    required String peerId,
    required String checkoutPath,
    required String project,
  }) {
    final key = _key(peerId, project);
    final previous = _tails[key] ?? Future<void>.value();
    final done = previous.then(
      (_) =>
          _sync(peerId: peerId, checkoutPath: checkoutPath, project: project),
    );
    final tail = done.then<void>((_) {}, onError: (Object _) {});
    _tails[key] = tail;
    unawaited(
      tail.whenComplete(() {
        if (_tails[key] == tail) _tails.remove(key);
      }),
    );
    return done;
  }

  Future<HostMirror> _sync({
    required String peerId,
    required String checkoutPath,
    required String project,
  }) async {
    final key = _key(peerId, project);
    final repo = EnvironmentPath(environmentId: 'local', path: checkoutPath);
    final ref = peerSyncRef(peerProjectKey(peerId), project);
    final snapshot = await _gitStep(
      'The checkout at $checkoutPath could not be snapshotted',
      () => _git.snapshotWorkingTree(repo, ref),
    );
    final known = _mirrors[key];

    // Where the mirror stands decides what to send: taken from the last
    // sync, or asked for when there was none (or it was this very commit).
    String? base;
    if (known == null || known.head == snapshot) {
      final start = await _request(
        peerId,
        HostRunsSyncBegin(project: project, snapshot: snapshot, size: 0),
      );
      if (start.alreadyAt) {
        return _remember(key, start.path ?? known?.path, snapshot);
      }
      base = await _usable(repo, start.mirrorHead);
    } else {
      base = await _usable(repo, known.head);
    }

    final scratch = await Directory.systemTemp.createTemp('ks-peer-sync-');
    try {
      for (var attempt = 0; ; attempt++) {
        final bundle = await _gitStep(
          'The checkout at $checkoutPath could not be bundled',
          () => _git.bundle(
            repo,
            ref,
            file: '${scratch.path}${Platform.pathSeparator}$attempt.bundle',
            base: base,
          ),
        );
        final file = File(bundle.path);
        final size = await file.length();
        final start = await _request(
          peerId,
          HostRunsSyncBegin(project: project, snapshot: snapshot, size: size),
        );
        if (start.alreadyAt) {
          return _remember(key, start.path ?? known?.path, snapshot);
        }
        final uploadId = start.uploadId;
        if (uploadId == null) {
          throw const DataRefused(
            DataRefusalCode.failed,
            'The peer opened no upload for the checkout.',
          );
        }
        // The mirror moved since the last sync: send what fits it instead.
        // The upload begun here is left to lapse.
        final fits = await _usable(repo, start.mirrorHead);
        if (fits != base && attempt == 0) {
          base = fits;
          continue;
        }
        await _upload(peerId, uploadId, file);
        try {
          final mirror = await _request(peerId, HostRunsSyncCommit(uploadId));
          _log(
            'peer sync $peerId/$project: ${base == null ? 'full' : 'incremental'} '
            'bundle of $size bytes, mirror at ${mirror.head}',
          );
          return _remember(key, mirror.path, mirror.head);
        } on DataRefused catch (error) {
          // A mirror that lost the base takes a full bundle, once.
          if (base == null || attempt >= 2) rethrow;
          _log('peer sync $peerId/$project: ${error.message}; sending in full');
          base = null;
        }
      }
    } finally {
      try {
        await scratch.delete(recursive: true);
      } on FileSystemException {
        // Temp space only.
      }
    }
  }

  Future<void> _upload(String peerId, String uploadId, File file) async {
    final reader = await file.open();
    try {
      final length = await reader.length();
      var offset = 0;
      while (offset < length) {
        final bytes = await reader.read(chunkBytes);
        if (bytes.isEmpty) break;
        await _request(
          peerId,
          HostRunsSyncChunk(
            uploadId: uploadId,
            offset: offset,
            base64: base64Encode(bytes),
          ),
        );
        offset += bytes.length;
      }
    } finally {
      await reader.close();
    }
  }

  /// [head] when this checkout holds it, so a bundle can build on it.
  Future<String?> _usable(EnvironmentPath repo, String? head) async {
    if (head == null) return null;
    try {
      return await _git.hasCommit(repo, head) ? head : null;
    } on CommandException {
      return null;
    }
  }

  HostMirror _remember(String key, String? path, String head) {
    final mirror = HostMirror(path: path ?? '', head: head);
    _mirrors[key] = mirror;
    return mirror;
  }

  Future<T> _gitStep<T>(String what, Future<T> Function() step) async {
    try {
      return await step();
    } on GitException catch (error) {
      throw DataRefused(DataRefusalCode.failed, '$what: ${error.message}');
    } on CommandException catch (error) {
      throw DataRefused(DataRefusalCode.failed, '$what: $error');
    }
  }
}

String _key(String peerId, String project) => '$peerId\u0000$project';

void _silent(String _) {}
