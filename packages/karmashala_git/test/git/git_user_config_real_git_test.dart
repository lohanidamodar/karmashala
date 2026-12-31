import 'dart:io';

import 'package:agent_cli/process.dart';
import 'package:karmashala_git/git.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// Against **real git**: what a person's own git config, and a file name git
/// reads as a pattern, must not change about what this app reads and deletes.
void main() {
  final hasGit = Process.runSync('git', ['--version']).exitCode == 0;

  late Directory tmp;
  late String repo;
  late EnvironmentPath at;
  const service = LocalCommandRunner();

  String git(List<String> args) {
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
    return result.stdout as String;
  }

  File file(String name) => File(p.joinAll([repo, ...name.split('/')]));

  void write(String name, String text) {
    file(name).parent.createSync(recursive: true);
    file(name).writeAsStringSync(text);
  }

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('ks-git-config');
    repo = p.join(tmp.path, 'repo');
    Directory(repo).createSync();
    at = EnvironmentPath(environmentId: 'local', path: repo);
    git(['init', '-q', '-b', 'main']);
    git(['config', 'core.autocrlf', 'false']);
    write('a.txt', 'a\n');
    git(['add', '.']);
    git(['commit', '-q', '-m', 'init']);
  });

  tearDown(() => removeTempDirectory(tmp));

  const plain =
      'diff --git a/a.txt b/a.txt\n'
      'index 7898192..422c2b7 100644\n'
      '--- a/a.txt\n'
      '+++ b/a.txt\n'
      '@@ -1 +1,2 @@\n'
      ' a\n'
      '+b\n';

  for (final (key, value) in [
    ('diff.external', 'echo'),
    ('diff.noprefix', 'true'),
    ('diff.mnemonicPrefix', 'true'),
    ('color.ui', 'always'),
  ]) {
    test('$key does not reach a diff this app reads', () async {
      git(['config', key, value]);
      write('a.txt', 'a\nb\n');

      expect(await GitService(service).diff(at), plain);
      expect(await GitService(service).diffObjects(at, from: 'HEAD'), plain);
    }, skip: hasGit ? false : 'no git');
  }

  test('discarding one path leaves the others its name would match', () async {
    write('[ab].txt', 'new\n');
    write('b.txt', 'keep\n');

    await GitService(service).deleteUntracked(at, ['[ab].txt']);

    expect(file('[ab].txt').existsSync(), isFalse);
    expect(file('b.txt').existsSync(), isTrue);
  }, skip: hasGit ? false : 'no git');

  test('staging one path leaves the others its name would match', () async {
    write('[ab].txt', 'new\n');
    write('b.txt', 'not yet\n');

    await GitService(service).stage(at, ['[ab].txt']);

    expect(git(['diff', '--cached', '--name-only']).trim(), '[ab].txt');
  }, skip: hasGit ? false : 'no git');

  test('untracked work is seen where the config hides it', () async {
    git(['config', 'status.showUntrackedFiles', 'no']);
    write('only copy.txt', 'work\n');

    final contents = await GitService(service).contents(at);

    expect(contents.changes, ['only copy.txt']);
  }, skip: hasGit ? false : 'no git');
}
