import 'dart:convert';
import 'dart:io';

import 'package:agent_cli/process.dart';
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_git/git.dart';
import 'package:karmashala_host/src/devices/runs/host_mirrors.dart';
import 'package:karmashala_mcp/access.dart' show HandshakePermissions;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Owner-only folders, without icacls or chmod.
class AllowedPermissions extends HandshakePermissions {
  const AllowedPermissions();

  @override
  Future<bool> restrictDirectory(Directory dir, {Object? logger}) async => true;

  @override
  Future<bool> restrictFile(File file, {Object? logger}) async => true;
}

/// Against **real git**: a peer's bundle arrives in chunks, is fetched into
/// that peer's mirror and checked out there.
void main() {
  final hasGit = Process.runSync('git', ['--version']).exitCode == 0;
  final skip = hasGit ? false : 'needs git';

  late Directory tmp;
  late String repo;
  late HostMirrors mirrors;
  final git = GitService(const LocalCommandRunner());
  const ref = 'refs/karmashala/peer-sync/win/proj';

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

  EnvironmentPath at(String path) =>
      EnvironmentPath(environmentId: 'local', path: path);

  Future<({String snapshot, List<int> bytes})> bundleOf({String? base}) async {
    final snapshot = await git.snapshotWorkingTree(at(repo), ref);
    final file = p.join(tmp.path, 'b${DateTime.now().microsecondsSinceEpoch}');
    await git.bundle(at(repo), ref, file: file, base: base);
    return (snapshot: snapshot, bytes: File(file).readAsBytesSync());
  }

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('ks-host-mirrors');
    repo = p.join(tmp.path, 'repo');
    Directory(repo).createSync();
    run(['init', '-q', '-b', 'main']);
    File(p.join(repo, 'a.txt')).writeAsStringSync('a\n');
    run(['add', '.']);
    run(['commit', '-q', '-m', 'init']);
    mirrors = HostMirrors(
      dataDirectory: p.join(tmp.path, 'data'),
      permissions: const AllowedPermissions(),
    );
  });

  tearDown(() async {
    await mirrors.close();
    try {
      tmp.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows may still hold a handle.
    }
  });

  Future<HostMirror> send(
    String device,
    ({String snapshot, List<int> bytes}) bundle, {
    int chunk = 100,
  }) async {
    final start = await mirrors.begin(
      device,
      HostRunsSyncBegin(
        project: 'proj',
        snapshot: bundle.snapshot,
        size: bundle.bytes.length,
      ),
    );
    expect(start.alreadyAt, isFalse);
    for (var offset = 0; offset < bundle.bytes.length; offset += chunk) {
      final end = (offset + chunk).clamp(0, bundle.bytes.length);
      await mirrors.chunk(
        device,
        HostRunsSyncChunk(
          uploadId: start.uploadId!,
          offset: offset,
          base64: base64Encode(bundle.bytes.sublist(offset, end)),
        ),
      );
    }
    return mirrors.commit(device, HostRunsSyncCommit(start.uploadId!));
  }

  test('begin, chunks and commit bring the mirror to the snapshot', () async {
    File(p.join(repo, 'b.txt')).writeAsStringSync('untracked\n');
    final bundle = await bundleOf();

    final mirror = await send('mac book', bundle);

    expect(mirror.head, bundle.snapshot);
    expect(mirror.path, mirrors.mirrorPath('mac book', 'proj'));
    expect(
      File(p.join(mirror.path, 'b.txt')).readAsStringSync().trim(),
      'untracked',
    );
    // The upload is gone once committed.
    expect(
      Directory(p.join(tmp.path, 'data', 'host-runs', 'uploads')).listSync(),
      isEmpty,
    );

    final again = await mirrors.begin(
      'mac book',
      HostRunsSyncBegin(project: 'proj', snapshot: bundle.snapshot, size: 9),
    );
    expect(again.alreadyAt, isTrue);
    expect(again.uploadId, isNull);
    expect(again.path, mirror.path);

    // An incremental bundle lands on it.
    File(p.join(repo, 'b.txt')).writeAsStringSync('changed\n');
    final next = await bundleOf(base: bundle.snapshot);
    final moved = await send('mac book', next);
    expect(moved.head, next.snapshot);
  }, skip: skip);

  test('a size-0 begin only asks where the mirror stands', () async {
    final probe = await mirrors.begin(
      'd',
      HostRunsSyncBegin(project: 'proj', snapshot: 'a' * 40, size: 0),
    );
    expect(probe.alreadyAt, isFalse);
    expect(probe.uploadId, isNull);
    expect(probe.mirrorHead, isNull);
  }, skip: skip);

  test('a chunk at the wrong offset is refused', () async {
    final bundle = await bundleOf();
    final start = await mirrors.begin(
      'd',
      HostRunsSyncBegin(
        project: 'proj',
        snapshot: bundle.snapshot,
        size: bundle.bytes.length,
      ),
    );
    await expectLater(
      mirrors.chunk(
        'd',
        HostRunsSyncChunk(
          uploadId: start.uploadId!,
          offset: 5,
          base64: base64Encode(bundle.bytes.sublist(5, 10)),
        ),
      ),
      throwsA(
        isA<DataRefused>()
            .having((e) => e.code, 'code', DataRefusalCode.invalid)
            .having((e) => e.message, 'message', contains('byte 5')),
      ),
    );
    // Committing before every byte arrived is refused too.
    await expectLater(
      mirrors.commit('d', HostRunsSyncCommit(start.uploadId!)),
      throwsA(isA<DataRefused>()),
    );
  }, skip: skip);

  test("another device's upload is refused", () async {
    final bundle = await bundleOf();
    final start = await mirrors.begin(
      'mine',
      HostRunsSyncBegin(
        project: 'proj',
        snapshot: bundle.snapshot,
        size: bundle.bytes.length,
      ),
    );
    await expectLater(
      mirrors.chunk(
        'theirs',
        HostRunsSyncChunk(
          uploadId: start.uploadId!,
          offset: 0,
          base64: base64Encode(bundle.bytes),
        ),
      ),
      throwsA(
        isA<DataRefused>().having(
          (e) => e.code,
          'code',
          DataRefusalCode.denied,
        ),
      ),
    );
    await expectLater(
      mirrors.commit('theirs', HostRunsSyncCommit(start.uploadId!)),
      throwsA(isA<DataRefused>()),
    );
  }, skip: skip);

  test('bad requests are refused in words', () async {
    await expectLater(
      mirrors.begin(
        'd',
        const HostRunsSyncBegin(project: '../x', snapshot: 'abc', size: 1),
      ),
      throwsA(isA<DataRefused>()),
    );
    await expectLater(
      mirrors.begin(
        'd',
        const HostRunsSyncBegin(project: 'proj', snapshot: 'xyz', size: 1),
      ),
      throwsA(isA<DataRefused>()),
    );
    final small = HostMirrors(
      dataDirectory: p.join(tmp.path, 'data2'),
      maxBytes: 10,
      permissions: const AllowedPermissions(),
    );
    await expectLater(
      small.begin(
        'd',
        HostRunsSyncBegin(project: 'proj', snapshot: 'a' * 40, size: 11),
      ),
      throwsA(isA<DataRefused>()),
    );
    await expectLater(
      mirrors.chunk(
        'd',
        const HostRunsSyncChunk(uploadId: 'nope', offset: 0, base64: ''),
      ),
      throwsA(
        isA<DataRefused>().having(
          (e) => e.code,
          'code',
          DataRefusalCode.notFound,
        ),
      ),
    );
  }, skip: skip);

  test('an idle upload is dropped', () async {
    final quick = HostMirrors(
      dataDirectory: p.join(tmp.path, 'data3'),
      idle: const Duration(milliseconds: 50),
      permissions: const AllowedPermissions(),
    );
    final start = await quick.begin(
      'd',
      HostRunsSyncBegin(project: 'proj', snapshot: 'a' * 40, size: 4),
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await expectLater(
      quick.chunk(
        'd',
        HostRunsSyncChunk(
          uploadId: start.uploadId!,
          offset: 0,
          base64: base64Encode([1, 2, 3, 4]),
        ),
      ),
      throwsA(
        isA<DataRefused>().having(
          (e) => e.code,
          'code',
          DataRefusalCode.notFound,
        ),
      ),
    );
  }, skip: skip);
}
