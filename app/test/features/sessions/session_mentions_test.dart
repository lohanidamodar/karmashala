import 'dart:collection';
import 'dart:io';

import 'package:agent_cli/process.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/features/sessions/application/session_mention_reads.dart';
import 'package:karmashala/src/features/sessions/application/session_mentions.dart';
import 'package:karmashala/src/features/sessions/domain/composer_mentions.dart';
import 'package:karmashala_session/mentions.dart';
import 'package:path/path.dart' as p;

import '../../support/fake_data_server.dart';
import '../../support/fixtures.dart';
import '../../support/test_machine.dart';
import '../terminal/fake_instance.dart';

class _FakeReads implements MentionReads {
  List<String> files_ = const [
    'app/lib/main.dart',
    'app/lib/src/composer.dart',
    'app/build/out.txt',
    'README.md',
    'Makefile',
    'secrets.env',
  ];
  String? gitignore = 'build/\n*.env\n';
  final diffs = <String>[];
  String diffText = '--- a/x\n+++ b/x\n+new\n';
  final tails = <String, String>{'t1': 'line 1\nline 2'};

  @override
  Future<({List<String> files, String? gitignore})> files() async =>
      (files: files_, gitignore: gitignore);

  @override
  Future<String> diff(String base) async {
    diffs.add(base);
    return diffText;
  }

  @override
  List<MentionTerminal> terminals() => const [
    MentionTerminal(id: 't1', title: 'Build server', detail: '~/app'),
    MentionTerminal(id: 't2', title: 'zsh'),
  ];

  @override
  String? terminalTail(String id, int lines) => tails[id];

  List<MentionSession> sessionList = const [
    MentionSession(id: 's2', title: 'Fix login'),
    MentionSession(id: 's3', title: 'Release notes'),
  ];

  @override
  List<MentionSession> sessions() => sessionList;

  @override
  List<MentionSession> subagents() => const [
    MentionSession(id: 's4', title: 'round 1'),
  ];

  @override
  Future<String?> lastAnswer(String id) async => 'answer of $id';
}

/// Counts how often the files are walked.
class _CountedFiles extends ListBase<String> {
  _CountedFiles(this._files);

  final List<String> _files;
  int walks = 0;

  @override
  Iterator<String> get iterator {
    walks++;
    return _files.iterator;
  }

  @override
  int get length => _files.length;
  @override
  set length(int value) => throw UnsupportedError('fixed');
  @override
  String operator [](int index) => _files[index];
  @override
  void operator []=(int index, String value) => throw UnsupportedError('fixed');
}

List<String> _inserts(List<ComposerMentionOption> options) => [
  for (final o in options) o.insert,
];

void main() {
  late _FakeReads reads;
  late SessionMentions mentions;

  setUp(() {
    reads = _FakeReads();
    mentions = SessionMentions(reads);
  });

  group('options', () {
    test('"@" alone offers the kinds, then files and folders', () async {
      final options = await mentions.options('');
      expect(_inserts(options).take(5), [
        '@diff',
        '@diff:',
        '@terminal:',
        '@session:',
        '@subagent:',
      ]);
      expect(options[2].continues, isTrue);
      final inserts = _inserts(options);
      expect(inserts, contains('@app/lib/main.dart'));
      expect(inserts, contains('@app/lib/'));
      expect(inserts, contains('@./Makefile'));
    });

    test('typing narrows to matching kinds and files; ignored ones never '
        'show', () async {
      final options = await mentions.options('comp');
      expect(_inserts(options), contains('@app/lib/src/composer.dart'));
      expect(_inserts(options), isNot(contains('@diff')));

      final all = _inserts(await mentions.options(''));
      expect(all.where((i) => i.contains('build')), isEmpty);
      expect(all, isNot(contains('@secrets.env')));

      expect(_inserts(await mentions.options('te')), contains('@terminal:'));
    });

    test('the files are sorted from the ignored once, not per key', () async {
      final walked = _CountedFiles(reads.files_);
      reads.files_ = walked;
      await mentions.options('c');
      final once = walked.walks;
      await mentions.options('co');
      expect(
        _inserts(await mentions.options('comp')),
        contains('@app/lib/src/composer.dart'),
      );
      expect(walked.walks, once);

      // A new answer, or a new .gitignore, is read again.
      reads.files_ = ['app/lib/composition.dart'];
      expect(_inserts(await mentions.options('comp')), [
        '@app/lib/composition.dart',
      ]);
      reads.gitignore = '*.dart\n';
      expect(_inserts(await mentions.options('comp')), isEmpty);
    });

    test('a kind lists its own entries, filtered', () async {
      expect(_inserts(await mentions.options('terminal:bui')), [
        '@terminal:"Build server"',
      ]);
      expect(_inserts(await mentions.options('session:')), [
        '@session:"Fix login"',
        '@session:"Release notes"',
      ]);
      expect(_inserts(await mentions.options('subagent:')), [
        '@subagent:"round 1"',
      ]);
      expect(_inserts(await mentions.options('diff:dev')), [
        '@diff',
        '@diff:dev',
        '@diff:main',
      ]);
      expect(_inserts(await mentions.options('diff:--output=x')), [
        '@diff',
        '@diff:main',
      ]);
    });

    test('a link is offered as itself', () async {
      final options = await mentions.options('https://example.com/a');
      expect(options.single.kind, MentionKind.url);
      expect(options.single.insert, '@https://example.com/a');
    });
  });

  group('@ask', () {
    late bool asks;

    setUp(() {
      asks = true;
      mentions = SessionMentions(reads, asks: () => asks);
    });

    test('offered only where the server keeps @ask: grants', () async {
      expect(_inserts(await mentions.options('')), contains('@ask:'));
      asks = false;
      expect(_inserts(await mentions.options('')), isNot(contains('@ask:')));
      expect(await mentions.options('ask:'), isEmpty);
    });

    test('lists every other session by title, one entry each, even when '
        'two share a title', () async {
      reads.sessionList = const [
        MentionSession(id: 's2', title: 'Fix login'),
        MentionSession(id: 's5abcdef', title: 'Docs'),
        MentionSession(id: 's6ghijkl', title: 'Docs'),
      ];
      final options = await mentions.options('ask:');
      expect(_inserts(options), [
        '@ask:"Fix login"',
        '@ask:"Docs #s5abcd"',
        '@ask:"Docs #s6ghij"',
      ]);
      expect(_inserts(await mentions.options('ask:fix')), ['@ask:"Fix login"']);
    });

    test('only a mention picked here names a session to grant', () async {
      await mentions.options('ask:');
      mentions.picked('@ask:"Fix login"');
      expect(
        mentions.asked('Ask @ask:"Fix login" and @ask:"Release notes" too'),
        ['s2'],
      );
      // Typed or pasted, never picked: nothing.
      expect(mentions.asked('@ask:"Release notes"'), isEmpty);
      // Picked, then taken out of the box: nothing.
      expect(mentions.asked('no mention left'), isEmpty);
    });

    test('a picked mention is sent as written, nothing inlined', () async {
      await mentions.options('ask:');
      mentions.picked('@ask:"Fix login"');
      expect(
        await mentions.expand('Ask @ask:"Fix login" about it'),
        'Ask @ask:"Fix login" about it',
      );
    });
  });

  group('expand', () {
    test('files and links stay as written; nothing is added', () async {
      const text = 'Look at @app/lib/main.dart and @https://x.dev';
      expect(await mentions.expand(text), text);
    });

    test(
      'a diff is the uncommitted changes, or the branch since a base',
      () async {
        final sent = await mentions.expand('Review @diff and @diff:main');
        expect(reads.diffs, ['HEAD', 'main...HEAD']);
        expect(sent, contains('@diff — uncommitted changes:\n```diff\n'));
        expect(
          sent,
          contains('@diff:main — this branch’s commits since main:'),
        );
      },
    );

    test('a terminal is its last lines; a session its last answer', () async {
      final sent = await mentions.expand(
        'See @terminal:"Build server", @session:"Fix login" and '
        '@subagent:"round 1"',
      );
      expect(
        sent,
        contains(
          '@terminal:"Build server" — last 200 lines of Build server:\n'
          '```text\nline 1\nline 2\n```',
        ),
      );
      expect(sent, contains('answer of s2'));
      expect(sent, contains('the report of sub-session round 1'));
      expect(sent, contains('answer of s4'));
      final read = splitMentionedMessage(sent);
      expect(read.sections, hasLength(3));
    });

    test('the same mention twice is sent once', () async {
      final sent = await mentions.expand('@diff then @diff again');
      expect(reads.diffs, ['HEAD']);
      expect(splitMentionedMessage(sent).sections, hasLength(1));
    });

    test('a long diff is capped and says it was cut', () async {
      reads.diffText = List.filled(5000, '+a line of the diff').join('\n');
      final sent = await mentions.expand('@diff');
      expect(sent, contains('showing the first'));
      final body = splitMentionedMessage(sent).sections.single.body;
      expect(body.length, lessThanOrEqualTo(kMentionContextCap));
    });

    test('a terminal or session that is not there refuses the send', () async {
      expect(
        () => mentions.expand('@terminal:gone'),
        throwsA(isA<StateError>()),
      );
      expect(
        () => mentions.expand('@session:"No such"'),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('GitignoreRules', () {
    test('globs, folders, anchors and negation', () {
      final rules = GitignoreRules.parse(
        '# comment\n'
        'build/\n'
        '*.log\n'
        '/top.txt\n'
        'docs/**/draft.md\n'
        '!keep.log\n',
      );
      expect(rules.ignores('app/build/x.dart'), isTrue);
      expect(rules.ignores('build'), isFalse);
      expect(rules.ignores('a/b/c.log'), isTrue);
      expect(rules.ignores('keep.log'), isFalse);
      expect(rules.ignores('top.txt'), isTrue);
      expect(rules.ignores('sub/top.txt'), isFalse);
      expect(rules.ignores('docs/a/b/draft.md'), isTrue);
      expect(rules.ignores('docs/draft.md'), isTrue);
      expect(rules.ignores('lib/main.dart'), isFalse);
    });
  });

  group('files through the server', () {
    late TestMachine db;
    late FakeDataServer server;
    late Directory disk;

    setUp(() {
      db = TestMachine();
      server = FakeDataServer()..runsOn(db);
      disk = Directory.systemTemp.createTempSync('mentions_files');
      addTearDown(() => disk.deleteSync(recursive: true));
      for (final (path, text) in [
        ('app/lib/main.dart', 'main() {}'),
        ('app/build/out.txt', 'x'),
        ('app/.gitignore', 'build/\n'),
      ]) {
        File(p.joinAll([disk.path, ...path.split('/')]))
          ..createSync(recursive: true)
          ..writeAsStringSync(text);
      }
    });

    for (final environment in ['wsl-arch', 'ssh-box']) {
      test('a checkout in $environment is listed by the server, and its '
          '.gitignore is honoured', () async {
        server.filesWork.posixAt(environment, disk.path);
        db.server.sessionRows.insert(
          session(
            workingDirectory: EnvironmentPath(
              environmentId: environment,
              path: '/app',
            ),
          ),
        );
        final container = ProviderContainer(
          overrides: [
            await server.override(),
            ...fakeTerminalOverrides(machine: db),
          ],
        );
        addTearDown(container.dispose);

        final options = await container
            .read(sessionMentionsProvider('s1'))
            .options('main');
        expect(_inserts(options), contains('@lib/main.dart'));
        final all = _inserts(
          await container.read(sessionMentionsProvider('s1')).options(''),
        );
        expect(all.where((i) => i.contains('build')), isEmpty);
        expect(server.filesWork.kinds, contains('files.index'));
        // The .gitignore is read with the walk, not at each key.
        expect(
          server.filesWork.kinds.where((kind) => kind == 'files.read'),
          hasLength(1),
        );
      });
    }
  });
}
