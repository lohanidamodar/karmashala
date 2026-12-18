import 'dart:io';

import 'package:agent_cli/process.dart';
import 'package:karmashala_git/git.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// Against **real git**: a peer-sync snapshot takes the working tree as it
/// stands without touching what the user sees, and bundles of it bring a
/// mirror there — in full, or only what lies past what the mirror holds.
void main() {
  final hasGit = Process.runSync('git', ['--version']).exitCode == 0;
  final skip = hasGit ? false : 'needs git';

  late Directory tmp;
  late String repo;
  late String mirror;
  final git = GitService(const LocalCommandRunner());
  const ref = 'refs/karmashala/peer-sync/mac/proj';

  String run(String dir, List<String> args) {
    final result = Process.runSync('git', [
      '-C',
      dir,
      '-c',
      'user.name=t',
      '-c',
      'user.email=t@t',
      '-c',
      'commit.gpgsign=false',
      ...args,
    ]);
    if (result.exitCode != 0) fail('git $args: ${result.stderr}');
    return (result.stdout as String).trim();
  }

  void write(String dir, String name, String text) {
    final file = File(p.join(dir, name));
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(text);
  }

  EnvironmentPath at(String path) =>
      EnvironmentPath(environmentId: 'local', path: path);

  String bundleFile(String name) => p.join(tmp.path, name);

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('ks-peer-sync');
    repo = p.join(tmp.path, 'repo');
    mirror = p.join(tmp.path, 'mirror');
    Directory(repo).createSync();
    run(repo, ['init', '-q', '-b', 'main']);
    write(repo, 'a.txt', 'a\n');
    write(repo, '.gitignore', 'build/\n');
    run(repo, ['add', '.']);
    run(repo, ['commit', '-q', '-m', 'init']);
  });

  tearDown(() => removeTempDirectory(tmp));

  test('a snapshot holds uncommitted and untracked work and changes nothing '
      'the user sees', () async {
    write(repo, 'a.txt', 'a\nedited\n');
    write(repo, 'new.txt', 'new\n');
    write(repo, 'build/out.bin', 'ignored\n');
    run(repo, ['add', 'a.txt']);
    write(repo, 'a.txt', 'a\nedited twice\n');
    final head = run(repo, ['rev-parse', 'HEAD']);
    final status = run(repo, ['status', '--porcelain=v1']);
    final stashes = run(repo, ['stash', 'list']);

    final snapshot = await git.snapshotWorkingTree(at(repo), ref);

    expect(run(repo, ['rev-parse', 'HEAD']), head);
    expect(run(repo, ['status', '--porcelain=v1']), status);
    expect(run(repo, ['stash', 'list']), stashes);
    expect(run(repo, ['rev-parse', ref]), snapshot);
    expect(run(repo, ['rev-parse', '$snapshot^']), head);
    expect(run(repo, ['show', '$snapshot:a.txt']), 'a\nedited twice');
    expect(run(repo, ['show', '$snapshot:new.txt']), 'new');
    final files = run(repo, ['ls-tree', '-r', '--name-only', snapshot]);
    expect(files, isNot(contains('build/')));
    // The same files give the same commit.
    expect(await git.snapshotWorkingTree(at(repo), ref), snapshot);
  }, skip: skip);

  test('a clean tree snapshots as HEAD itself', () async {
    final head = run(repo, ['rev-parse', 'HEAD']);
    expect(await git.snapshotWorkingTree(at(repo), ref), head);
  }, skip: skip);

  test('a full bundle makes an empty mirror; an incremental one applies on a '
      'mirror holding its base', () async {
    write(repo, 'new.txt', 'one\n');
    final first = await git.snapshotWorkingTree(at(repo), ref);
    final full = await git.bundle(
      at(repo),
      ref,
      file: bundleFile('full.bundle'),
    );
    expect(full.tip, first);
    expect(await git.mirrorHead(at(mirror)), isNull);
    expect(await git.bundleHeads(at(repo), full.path), {ref: first});

    final landed = await git.receiveBundle(
      at(mirror),
      bundleFile: full.path,
      ref: ref,
    );
    expect(landed, first);
    expect(await git.mirrorHead(at(mirror)), first);
    // Trimmed: git may check out with CRLF where autocrlf is set.
    expect(File(p.join(mirror, 'new.txt')).readAsStringSync().trim(), 'one');

    write(repo, 'new.txt', 'two\n');
    final second = await git.snapshotWorkingTree(at(repo), ref);
    expect(second, isNot(first));
    final delta = await git.bundle(
      at(repo),
      ref,
      file: bundleFile('delta.bundle'),
      base: first,
    );
    expect(
      File(delta.path).lengthSync(),
      lessThan(File(full.path).lengthSync()),
    );
    expect(
      await git.receiveBundle(at(mirror), bundleFile: delta.path, ref: ref),
      second,
    );
    expect(File(p.join(mirror, 'new.txt')).readAsStringSync().trim(), 'two');
  }, skip: skip);

  test(
    'an incremental bundle is refused by a mirror without its base',
    () async {
      final first = await git.snapshotWorkingTree(at(repo), ref);
      write(repo, 'new.txt', 'x\n');
      await git.snapshotWorkingTree(at(repo), ref);
      final delta = await git.bundle(
        at(repo),
        ref,
        file: bundleFile('delta.bundle'),
        base: first,
      );
      await expectLater(
        git.receiveBundle(at(mirror), bundleFile: delta.path, ref: ref),
        throwsA(isA<GitException>()),
      );
    },
    skip: skip,
  );

  test('nothing to bundle when the tip is the base', () async {
    final head = await git.snapshotWorkingTree(at(repo), ref);
    await expectLater(
      git.bundle(at(repo), ref, file: bundleFile('x.bundle'), base: head),
      throwsA(isA<GitException>()),
    );
  }, skip: skip);

  test('a sync removes stray untracked files but keeps ignored ones', () async {
    await git.snapshotWorkingTree(at(repo), ref);
    final full = await git.bundle(
      at(repo),
      ref,
      file: bundleFile('full.bundle'),
    );
    await git.receiveBundle(at(mirror), bundleFile: full.path, ref: ref);
    write(mirror, 'build/app.o', 'built\n');
    write(mirror, 'stray.txt', 'stray\n');
    write(mirror, 'a.txt', 'clobbered\n');

    await git.receiveBundle(at(mirror), bundleFile: full.path, ref: ref);

    expect(File(p.join(mirror, 'build', 'app.o')).existsSync(), isTrue);
    expect(File(p.join(mirror, 'stray.txt')).existsSync(), isFalse);
    expect(File(p.join(mirror, 'a.txt')).readAsStringSync().trim(), 'a');
  }, skip: skip);
}
