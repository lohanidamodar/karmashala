import 'dart:io';

import 'package:agent_cli/src/process/command_runner.dart';
import 'package:agent_cli/src/process/process_spawner.dart';
import 'package:agent_cli/src/process/wsl_command_runner.dart';
import 'package:agent_cli/src/environments/environment_path.dart';
import 'package:test/test.dart';

void main() {
  group('buildWslInvocation', () {
    test('wraps a simple command for a distribution', () {
      final inv = buildWslInvocation(
        'Ubuntu',
        const CommandRequest(executable: 'git', arguments: ['status']),
      );
      expect(inv.executable, 'wsl.exe');
      expect(inv.arguments, ['-d', 'Ubuntu', '--', 'git', 'status']);
    });

    test('passes the working directory via --cd', () {
      final inv = buildWslInvocation(
        'Ubuntu',
        const CommandRequest(
          executable: 'ls',
          arguments: ['-la'],
          workingDirectory: EnvironmentPath(
            environmentId: 'wsl:Ubuntu',
            path: '/home/me/app',
          ),
        ),
      );
      expect(inv.arguments, [
        '-d',
        'Ubuntu',
        '--cd',
        '/home/me/app',
        '--',
        'ls',
        '-la',
      ]);
    });

    test('a request that ends as a tree runs in its own session and reaps '
        'it, in both modes', () {
      for (final exec in [false, true]) {
        final args = buildWslInvocation(
          'Ubuntu',
          const CommandRequest(
            executable: 'agy',
            arguments: ['models'],
            removedEnvironment: {'GEMINI_API_KEY'},
            endsAsTree: true,
          ),
          exec: exec,
        ).arguments;
        final at = args.indexOf(exec ? '--exec' : '--');
        expect(args.sublist(at + 1, at + 3), ['sh', '-c'], reason: '$exec');
        final script = args[at + 3];
        // Under `--` the user's shell reads the line first, in double quotes.
        expect(
          script,
          exec ? kWslReapScript : kWslReapScript.replaceAll(r'$', r'\$'),
        );
        expect(kWslReapScript, contains('setsid'));
        expect(kWslReapScript, contains(r'kill -TERM -- "-$p"'));
        expect(kWslReapScript, isNot(matches(r"['`\\]")));
        expect(args.sublist(at + 4), [
          'sh',
          'env',
          '-u',
          'GEMINI_API_KEY',
          'agy',
          'models',
        ]);
      }
      // Without it, the command line is unchanged.
      expect(
        buildWslInvocation(
          'Ubuntu',
          const CommandRequest(executable: 'agy', arguments: ['models']),
        ).arguments,
        ['-d', 'Ubuntu', '--', 'agy', 'models'],
      );
    });

    test('runner exposes its environment id', () {
      const runner = WslCommandRunner(
        environmentId: 'wsl:Ubuntu',
        distribution: 'Ubuntu',
      );
      expect(runner.environmentId, 'wsl:Ubuntu');
    });

    test('stdin text reaches the wsl.exe request, never its arguments', () {
      const secret = 'SYNTHETIC-stdin-payload';
      final host = buildWslInvocation(
        'Ubuntu',
        const CommandRequest(executable: 'cat', stdinText: secret),
      ).hostRequest;
      expect(host.stdinText, secret);
      expect(
        [host.executable, ...host.arguments].join(' '),
        isNot(contains(secret)),
      );
    });

    test('the timeout reaches the wsl.exe request in both modes', () async {
      for (final exec in [false, true]) {
        final spawner = _RecordingSpawner();
        await WslCommandRunner(
          environmentId: 'wsl:Ubuntu',
          distribution: 'Ubuntu',
          spawner: spawner,
          exec: exec,
        ).run(const CommandRequest(executable: 'git', timeout: kProbeTimeout));
        expect(spawner.requests.single.timeout, kProbeTimeout, reason: '$exec');
      }
    });

    test(
      'a request without stdin is the same host request as before',
      () async {
        final spawner = _RecordingSpawner();
        final runner = WslCommandRunner(
          environmentId: 'wsl:Ubuntu',
          distribution: 'Ubuntu',
          spawner: spawner,
        );
        await runner.run(
          const CommandRequest(
            executable: 'git',
            arguments: ['status'],
            timeout: kProbeTimeout,
            runInShell: true,
          ),
        );
        final host = spawner.requests.single;
        expect(host.executable, 'wsl.exe');
        expect(host.arguments, ['-d', 'Ubuntu', '--', 'git', 'status']);
        // runInShell is the Windows shell's, and wsl.exe needs none.
        expect(host.stdinText, isNull);
        expect(host.timeout, kProbeTimeout);
        expect(host.runInShell, isFalse);
      },
    );
  });

  group('against a real WSL distribution', () {
    String? distribution;
    late IsolateProcessSpawner spawner;

    setUpAll(() async {
      if (!Platform.isWindows) return;
      try {
        final r = await Process.run('wsl.exe', [
          '-e',
          'sh',
          '-c',
          r'printf %s "$WSL_DISTRO_NAME"',
        ]);
        final name = (r.stdout as String).trim();
        if (r.exitCode == 0 && name.isNotEmpty) distribution = name;
      } on ProcessException {
        distribution = null;
      }
    });

    setUp(() => spawner = IsolateProcessSpawner());
    tearDown(() => spawner.shutdown());

    WslCommandRunner? runner() {
      if (distribution == null) {
        markTestSkipped('No WSL distribution to run against.');
        return null;
      }
      return WslCommandRunner(
        environmentId: 'wsl:$distribution',
        distribution: distribution!,
        spawner: spawner,
      );
    }

    test('cat receives the stdin text, sees end-of-file and exits', () async {
      final wsl = runner();
      if (wsl == null) return;
      const payload = 'SYNTHETIC line one\nzwei — drei ✓\n';
      final result = await wsl
          .run(const CommandRequest(executable: 'cat', stdinText: payload))
          .timeout(const Duration(seconds: 60));
      expect(result.exitCode, 0, reason: result.stderr);
      expect(result.stdout, payload);
    });

    test('an empty stdin text is an immediate end-of-file', () async {
      final wsl = runner();
      if (wsl == null) return;
      final result = await wsl
          .run(
            // No `$` anywhere: `wsl.exe --` hands the line to the user's
            // shell, which would expand it first.
            const CommandRequest(
              executable: 'wc',
              arguments: ['-c'],
              stdinText: '',
            ),
          )
          .timeout(const Duration(seconds: 60));
      expect(result.exitCode, 0, reason: result.stderr);
      expect(result.stdout.trim(), '0');
    });

    // Opt-in: these start real processes in the distribution and wait on a
    // kill.
    final live = Platform.environment['KARMASHALA_LIVE_WSL'] == '1'
        ? null
        : 'set KARMASHALA_LIVE_WSL=1 to run against WSL';

    for (final exec in [false, true]) {
      test('a variable with \$, ;, spaces and quotes reaches the command '
          'unchanged (exec: $exec)', () async {
        final wsl = runner();
        if (wsl == null) return;
        const value =
            r'a b;$HOME "q" '
            "'"
            r'$(id)`x` \ end';
        final result =
            await WslCommandRunner(
              environmentId: wsl.environmentId,
              distribution: wsl.distribution,
              spawner: spawner,
              exec: exec,
            ).run(
              const CommandRequest(
                executable: 'printenv',
                arguments: ['KARMASHALA_PROBE_VALUE'],
                environment: {'KARMASHALA_PROBE_VALUE': value},
                timeout: Duration(seconds: 60),
              ),
            );
        expect(result.exitCode, 0, reason: result.stderr);
        expect(result.stdout, '$value\n');
      }, skip: live);
    }

    test('a command that outlives its timeout is killed', () async {
      final wsl = runner();
      if (wsl == null) return;
      final started = DateTime.now();
      await expectLater(
        wsl.run(
          const CommandRequest(
            executable: 'sleep',
            arguments: ['60'],
            timeout: Duration(seconds: 3),
          ),
        ),
        throwsA(isA<CommandException>()),
      );
      expect(
        DateTime.now().difference(started),
        lessThan(const Duration(seconds: 30)),
      );
    }, skip: live);

    // What a one-shot `agy models` did (2026-12-01): agy starts its MCP
    // servers, exits, and a Windows one's interop stub — which ignores
    // SIGHUP — outlived it, holding a Relay and a wslhost.exe; 130 of them,
    // about 1.7 GB, after nine days.
    for (final exec in [false, true]) {
      test('a request that ends as a tree takes its leftovers with it, and '
          'keeps stdin, stdout and the exit code (exec: $exec)', () async {
        final wsl = runner();
        if (wsl == null) return;
        final tag =
            'karmashala-leftover-${DateTime.now().microsecondsSinceEpoch}';
        final script = '/tmp/$tag.sh';
        // `--exec` throughout, so no shell expands a word, and pgrep is not
        // a shell whose own line holds the tag.
        final direct = WslCommandRunner(
          environmentId: wsl.environmentId,
          distribution: wsl.distribution,
          spawner: spawner,
          exec: true,
        );
        final write = await direct.run(
          CommandRequest(
            executable: 'sh',
            arguments: ['-c', 'cat > $script'],
            // A child that ignores the hang-up, as the stub does, then the
            // command's own output from stdin and a failing exit.
            // With KARMASHALA_PROBE_HANG set it hangs instead, to be killed.
            stdinText:
                'sh -c \'trap "" HUP; sleep 300; :\' $tag &\n'
                'if [ -n "\$KARMASHALA_PROBE_HANG" ]; then sleep 60; fi\n'
                'cat\n'
                'exit 3\n',
          ),
        );
        expect(write.exitCode, 0, reason: write.stderr);
        try {
          final result =
              await WslCommandRunner(
                environmentId: wsl.environmentId,
                distribution: wsl.distribution,
                spawner: spawner,
                exec: exec,
              ).run(
                CommandRequest(
                  executable: 'sh',
                  arguments: [script],
                  stdinText: 'SYNTHETIC through\n',
                  endsAsTree: true,
                  timeout: const Duration(seconds: 60),
                ),
              );
          expect(result.exitCode, 3, reason: result.stderr);
          expect(result.stdout, 'SYNTHETIC through\n');
          final left = await direct.run(
            CommandRequest(executable: 'pgrep', arguments: ['-f', tag]),
          );
          expect(left.stdout.trim(), isEmpty, reason: 'left running');

          // Killed on its timeout: `wsl.exe` dies, WSL hangs the command up,
          // and the child that ignores it lived on — the leak's real path.
          await expectLater(
            WslCommandRunner(
              environmentId: wsl.environmentId,
              distribution: wsl.distribution,
              spawner: spawner,
              exec: exec,
            ).run(
              CommandRequest(
                executable: 'sh',
                arguments: [script],
                stdinText: null,
                environment: const {'KARMASHALA_PROBE_HANG': '1'},
                endsAsTree: true,
                timeout: const Duration(seconds: 4),
              ),
            ),
            throwsA(isA<CommandException>()),
          );
          // The hang-up reaches the distribution a moment after the kill.
          await Future<void>.delayed(const Duration(seconds: 2));
          final killed = await direct.run(
            CommandRequest(executable: 'pgrep', arguments: ['-f', tag]),
          );
          expect(killed.stdout.trim(), isEmpty, reason: 'left after a kill');
        } finally {
          await direct.run(
            CommandRequest(executable: 'pkill', arguments: ['-f', tag]),
          );
          await direct.run(
            CommandRequest(executable: 'rm', arguments: ['-f', script]),
          );
        }
      }, skip: live);
    }

    test('without stdin text, stdin is still closed at once', () async {
      final wsl = runner();
      if (wsl == null) return;
      final result = await wsl
          .run(const CommandRequest(executable: 'cat'))
          .timeout(const Duration(seconds: 60));
      expect(result.exitCode, 0, reason: result.stderr);
      expect(result.stdout, isEmpty);
    });
  });
}

class _RecordingSpawner implements ProcessSpawner {
  final List<CommandRequest> requests = [];

  @override
  Future<CommandResult> run(CommandRequest request) async {
    requests.add(request);
    return const CommandResult(exitCode: 0, stdout: '', stderr: '');
  }

  @override
  Future<void> shutdown() async {}
}
