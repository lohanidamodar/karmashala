// Real git, dozens of processes a test: seconds alone, and more than the
// default 30 on a machine running the whole suite.
@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';

import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_host/src/devices/peers/device_peer_store.dart';
import 'package:karmashala_host/src/devices/peers/peer_link.dart';
import 'package:karmashala_host/src/devices/peers/peer_sync.dart';
import 'package:karmashala_host/src/devices/runs/host_mirrors.dart';
import 'package:karmashala_mcp/access.dart' show HandshakePermissions;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/fake_peers.dart';

class _AllowedPermissions extends HandshakePermissions {
  const _AllowedPermissions();

  @override
  Future<bool> restrictDirectory(Directory dir, {Object? logger}) async => true;

  @override
  Future<bool> restrictFile(File file, {Object? logger}) async => true;
}

/// Against **real git**: a Windows checkout synced into a peer's mirror,
/// with an in-process [HostMirrors] standing in for the peer and every
/// request and answer passed through JSON as the wire would.
void main() {
  final hasGit = Process.runSync('git', ['--version']).exitCode == 0;
  final skip = hasGit ? false : 'needs git';

  late Directory tmp;
  late String repo;
  late HostMirrors mirrors;
  late List<DataRequest<Object?>> sent;
  late ServerPeerCheckoutSync sync;

  void run(List<String> args) {
    final result = Process.runSync('git', [
      '-C',
      repo,
      '-c',
      'user.name=t',
      '-c',
      'user.email=t@t',
      '-c',
      'commit.gpgsign=false',
      ...args,
    ]);
    if (result.exitCode != 0) fail('git $args: ${result.stderr}');
  }

  Future<R> overTheWire<R>(String peerId, DataRequest<R> request) async {
    sent.add(request);
    final there = DataRequest.fromJson(
      request.kind,
      (jsonDecode(jsonEncode(request.argumentsToJson())) as Map)
          .cast<String, Object?>(),
    );
    final Object answer = switch (there) {
      final HostRunsSyncBegin begin => await mirrors.begin('win', begin),
      final HostRunsSyncChunk chunk => await mirrors.chunk('win', chunk),
      final HostRunsSyncCommit commit => await mirrors.commit('win', commit),
      _ => throw StateError('unexpected ${request.kind}'),
    };
    return request.resultFromJson(
      jsonDecode(jsonEncode(there.resultToJson(answer))),
    );
  }

  List<int> bundleSizes() => [
    for (final request in sent)
      if (request case HostRunsSyncBegin(:final size) when size > 0) size,
  ];

  int chunks() => sent.whereType<HostRunsSyncChunk>().length;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('ks-peer-sync-server');
    repo = p.join(tmp.path, 'repo');
    Directory(repo).createSync();
    run(['init', '-q', '-b', 'main']);
    for (var i = 0; i < 40; i++) {
      File(
        p.join(repo, 'f$i.txt'),
      ).writeAsStringSync(List.generate(200, (n) => 'line $i $n').join('\n'));
    }
    run(['add', '.']);
    run(['commit', '-q', '-m', 'init']);
    mirrors = HostMirrors(
      dataDirectory: p.join(tmp.path, 'mac-data'),
      permissions: const _AllowedPermissions(),
    );
    sent = [];
    sync = ServerPeerCheckoutSync(request: overTheWire, chunkBytes: 1024);
  });

  tearDown(() async {
    await mirrors.close();
    try {
      tmp.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows may still hold a handle.
    }
  });

  test(
    'first sync is full, the next incremental, and no change is alreadyAt',
    () async {
      File(p.join(repo, 'wip.txt')).writeAsStringSync('work in progress\n');

      final first = await sync.sync(
        peerId: 'mac',
        checkoutPath: repo,
        project: 'proj',
      );
      expect(first.path, mirrors.mirrorPath('win', 'proj'));
      expect(
        File(p.join(first.path, 'wip.txt')).readAsStringSync().trim(),
        'work in progress',
      );
      // Asked where the mirror stood, then sent the whole bundle in chunks.
      expect(sent.first, isA<HostRunsSyncBegin>());
      expect((sent.first as HostRunsSyncBegin).size, 0);
      expect(bundleSizes(), hasLength(1));
      expect(chunks(), greaterThan(1), reason: 'chunks of 1 KiB');
      final full = bundleSizes().single;

      File(p.join(repo, 'wip.txt')).writeAsStringSync('more work\n');
      sent.clear();
      final second = await sync.sync(
        peerId: 'mac',
        checkoutPath: repo,
        project: 'proj',
      );
      expect(second.head, isNot(first.head));
      expect(second.path, first.path);
      expect(
        File(p.join(second.path, 'wip.txt')).readAsStringSync().trim(),
        'more work',
      );
      // No probe this time: the mirror head was remembered.
      expect((sent.first as HostRunsSyncBegin).size, greaterThan(0));
      expect(bundleSizes().single, lessThan(full));

      sent.clear();
      final third = await sync.sync(
        peerId: 'mac',
        checkoutPath: repo,
        project: 'proj',
      );
      expect(third.head, second.head);
      expect(third.path, second.path);
      expect(sent, hasLength(1));
      expect(chunks(), 0);
    },
    skip: skip,
  );

  test(
    'a sync after a restart asks first and sends only what is new',
    () async {
      final first = await sync.sync(
        peerId: 'mac',
        checkoutPath: repo,
        project: 'proj',
      );
      final full = bundleSizes().single;
      File(p.join(repo, 'f1.txt')).writeAsStringSync('changed\n');

      // A new server knows nothing of the mirror.
      final fresh = ServerPeerCheckoutSync(request: overTheWire);
      sent.clear();
      final again = await fresh.sync(
        peerId: 'mac',
        checkoutPath: repo,
        project: 'proj',
      );
      expect(again.head, isNot(first.head));
      expect((sent.first as HostRunsSyncBegin).size, 0);
      expect(bundleSizes().single, lessThan(full));
    },
    skip: skip,
  );

  test('two syncs at once run one after the other', () async {
    final both = await Future.wait([
      sync.sync(peerId: 'mac', checkoutPath: repo, project: 'proj'),
      sync.sync(peerId: 'mac', checkoutPath: repo, project: 'proj'),
    ]);
    expect(both[0].head, both[1].head);
    // The second found the mirror at the snapshot: one bundle only.
    expect(bundleSizes(), hasLength(1));
  }, skip: skip);

  test('a mirror that lost its base takes a full bundle', () async {
    await sync.sync(peerId: 'mac', checkoutPath: repo, project: 'proj');
    // The Mac's mirror is gone behind this server's back: a fresh data
    // folder (deleting the repository is unreliable on Windows, whose pack
    // files are read-only).
    await mirrors.close();
    mirrors = HostMirrors(
      dataDirectory: p.join(tmp.path, 'mac-data-2'),
      permissions: const _AllowedPermissions(),
    );
    File(p.join(repo, 'f2.txt')).writeAsStringSync('after the wipe\n');
    sent.clear();
    final again = await sync.sync(
      peerId: 'mac',
      checkoutPath: repo,
      project: 'proj',
    );
    expect(
      File(p.join(again.path, 'f2.txt')).readAsStringSync().trim(),
      'after the wipe',
    );
    // An incremental bundle was begun, then the mirror said it had nothing.
    expect(bundleSizes(), hasLength(2));
    expect(bundleSizes().last, greaterThan(bundleSizes().first));
  }, skip: skip);

  group('PeerLink.request', () {
    const peer = DevicePeerRecord(id: 'mac', name: 'Studio Mac', hostId: 'h');

    test('forwards to a connected peer', () async {
      final session = FakePeerSession(
        (request) => const HostSyncStart(alreadyAt: true),
      );
      final link = PeerLink(
        peer: peer,
        connect: (_, _) async => session,
        pairing: () async => fakePairing(),
      )..start();
      addTearDown(link.close);
      await link.firstOutcome;
      final start = await link.request(
        HostRunsSyncBegin(project: 'p', snapshot: 'a' * 40, size: 0),
      );
      expect(start.alreadyAt, isTrue);
      expect(session.requests.last, isA<HostRunsSyncBegin>());
    });

    test('refuses an offline peer in its words', () async {
      final link = PeerLink(
        peer: peer,
        connect: (_, _) async => throw const _Unreachable('nothing answered'),
        pairing: () async => fakePairing(),
        redialDelays: const [Duration(hours: 1)],
      )..start();
      addTearDown(link.close);
      await link.firstOutcome;
      await expectLater(
        link.request(
          HostRunsSyncBegin(project: 'p', snapshot: 'a' * 40, size: 0),
        ),
        throwsA(
          isA<DataRefused>()
              .having((e) => e.code, 'code', DataRefusalCode.unavailable)
              .having(
                (e) => e.message,
                'message',
                contains('nothing answered'),
              ),
        ),
      );
    });
  });
}

/// Any failure to connect leaves the peer offline with its words.
class _Unreachable implements Exception {
  const _Unreachable(this.message);
  final String message;
  @override
  String toString() => message;
}
