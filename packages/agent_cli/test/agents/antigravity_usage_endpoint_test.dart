import 'package:agent_cli/descriptors.dart' show AgentIds, AgentRegistry;
import 'package:agent_cli/process.dart' show CommandResult;
import 'package:agent_cli/src/agents/adapter/agent_usage_endpoint.dart';
import 'package:agent_cli/usage.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/fake_http_client.dart';
import '../support/fakes.dart';

/// `agy -p "/usage" --output-format json`, as agy 1.5.21 printed it in WSL on
/// 2026-12-02. It named no account; the conversation id is agy's own empty
/// one, because the command runs no turn.
const _captured =
    '{"conversation_id":"","status":"SUCCESS","response":"Gemini Models\\t'
    'Weekly Limit Remaining\\t100%\\t2026-12-09T00:44:39Z\\nGemini Models\\t'
    'Five Hour Limit Remaining\\t100%\\t2026-12-02T05:44:39Z\\n","duration_'
    'seconds":0,"num_turns":0,"usage":{"input_tokens":0,"output_tokens":0,'
    '"thinking_tokens":0,"cache_read_tokens":0,"total_tokens":0},"command":'
    '{"name":"usage","data":{"description":"Within each group, models share '
    'a weekly limit and a 5-hour limit.","groups":[{"name":"Gemini Models",'
    '"description":"Models within this group: Gemini 4 Neon","buckets":[{"id":'
    '"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly",'
    '"remaining_fraction":0.75,"reset_time":"2026-12-09T00:44:39Z"},{"id":'
    '"gemini-5h","name":"Five Hour Limit Remaining","window":"5h",'
    '"remaining_fraction":1,"reset_time":"2026-12-02T05:44:39Z"}]},{"name":'
    '"Claude and GPT models","description":"Models within this group: Claude '
    'Opus 5.5","buckets":[{"id":"3p-weekly","name":"Weekly Limit Remaining",'
    '"window":"weekly","remaining_fraction":0.4},{"id":"3p-5h","name":"Five '
    'Hour Limit Remaining","window":"5h","remaining_fraction":0,"reset_time":'
    '"2026-12-02T05:44:39Z"}]}]}}}';

/// Fails any request: the endpoint asks `agy`, never the network.
class _NoNetwork extends UsageHttp {
  _NoNetwork()
    : super(
        newClient: FakeHttpClient.new,
        clock: FixedClock(DateTime.utc(2026, 12, 2)),
      );

  @override
  Future<Map<String, dynamic>> postJson(
    Uri url,
    Map<String, String> headers,
    Object body,
  ) async => fail('asked the network: $url');

  @override
  Future<Map<String, dynamic>> postFormJson(
    Uri url,
    Map<String, String> fields, {
    Map<String, String> headers = const {},
  }) async => fail('asked the network: $url');

  @override
  Future<Map<String, dynamic>> getJson(
    Uri url,
    Map<String, String> headers,
  ) async => fail('asked the network: $url');
}

void main() {
  final now = DateTime.utc(2026, 12, 2, 1);

  UsageReadContext contextFor({
    String? executablePath = '/home/dev/.local/bin/agy',
    String? version = '1.5.21',
    UsageExecutableRunner? run,
  }) => UsageReadContext(
    storeHome: '/home/dev/.gemini/antigravity-cli',
    paths: p.posix,
    localMacHost: false,
    http: _NoNetwork(),
    clock: FixedClock(now),
    keychain: ClaudeKeychainCache(
      read: () async => fail('Antigravity has no Keychain credential'),
    ),
    io: const LocalAuthFileIo(),
    executablePath: executablePath,
    executableVersion: version,
    runExecutable: run,
  );

  test('asks agy -p "/usage" for JSON, once, with a timeout', () async {
    final asked = <List<String>>[];
    Duration? given;
    final usage = await const AntigravityUsageEndpoint().read(
      contextFor(
        run: (arguments, {required timeout}) async {
          asked.add(arguments);
          given = timeout;
          return const CommandResult(
            exitCode: 0,
            stdout: _captured,
            stderr: '',
          );
        },
      ),
    );

    expect(asked, [
      ['--print', '/usage', '--output-format', 'json'],
    ]);
    expect(given, kAntigravityUsageTimeout);
    expect(
      [for (final w in usage.windows) w.label],
      [
        'Gemini · weekly',
        'Gemini · 5-hour',
        'Claude + GPT · weekly',
        'Claude + GPT · 5-hour',
      ],
    );
    expect([for (final w in usage.windows) w.percent], [25, 0, 60, 100]);
    expect(
      [for (final w in usage.windows) w.span],
      [
        kUsageSevenDayWindow,
        kUsageFiveHourWindow,
        kUsageSevenDayWindow,
        kUsageFiveHourWindow,
      ],
    );
    expect(usage.windows[0].resetsAt, DateTime.utc(2026, 12, 9, 0, 44, 39));
    expect(usage.windows[2].resetsAt, isNull);
    expect(usage.email, isNull);
    expect(usage.fetchedAt, now);
  });

  test('a notice before the JSON is skipped', () async {
    final usage = await const AntigravityUsageEndpoint().read(
      contextFor(
        run: (_, {required timeout}) async => const CommandResult(
          exitCode: 0,
          stdout: 'A newer agy is available.\n$_captured\n',
          stderr: '',
        ),
      ),
    );
    expect(usage.windows, hasLength(4));
  });

  test('agy_acp_server is not asked', () async {
    await expectLater(
      const AntigravityUsageEndpoint().read(
        contextFor(
          executablePath: '/home/dev/karmashala/acp/agy_acp_server',
          run: (_, {required timeout}) async => fail('ran agy_acp_server'),
        ),
      ),
      throwsA(
        isA<UsageException>().having(
          (e) => e.kind,
          'kind',
          UsageFailureKind.notAsked,
        ),
      ),
    );
  });

  test('an agy too old to answer /usage in print mode is not asked, nor one '
      'whose version is unknown', () async {
    for (final version in ['1.1.10', null]) {
      await expectLater(
        const AntigravityUsageEndpoint().read(
          contextFor(
            version: version,
            run: (_, {required timeout}) async => fail('ran old agy'),
          ),
        ),
        throwsA(
          isA<UsageException>().having(
            (e) => e.kind,
            'kind',
            UsageFailureKind.notAsked,
          ),
        ),
      );
    }
  });

  test('exit 2 (an API key, no account quota) is not a failure to retry', () {
    expect(
      const AntigravityUsageEndpoint().read(
        contextFor(
          run: (_, {required timeout}) async => const CommandResult(
            exitCode: 2,
            stdout: '',
            stderr: 'Usage is not available with a Gemini API key.\n',
          ),
        ),
      ),
      throwsA(
        isA<UsageException>()
            .having((e) => e.kind, 'kind', UsageFailureKind.notAsked)
            .having(
              (e) => e.message,
              'message',
              contains('Usage is not available with a Gemini API key.'),
            ),
      ),
    );
  });

  test('agy that could not run, or answered without usage, says so', () async {
    await expectLater(
      const AntigravityUsageEndpoint().read(
        contextFor(run: (_, {required timeout}) async => null),
      ),
      throwsA(
        isA<UsageException>().having(
          (e) => e.kind,
          'kind',
          UsageFailureKind.unreachable,
        ),
      ),
    );
    for (final stdout in ['not json', '{"status":"SUCCESS","command":{}}']) {
      await expectLater(
        const AntigravityUsageEndpoint().read(
          contextFor(
            run: (_, {required timeout}) async =>
                CommandResult(exitCode: 0, stdout: stdout, stderr: ''),
          ),
        ),
        throwsA(
          isA<UsageException>().having(
            (e) => e.kind,
            'kind',
            UsageFailureKind.unusable,
          ),
        ),
      );
    }
  });

  // https://github.com/google-antigravity/antigravity-cli/issues/2053
  test('both forms read usage only when a person asks', () {
    for (final id in [AgentIds.antigravity, AgentIds.antigravityAcp]) {
      final usage = AgentRegistry.builtIn.adapterFor(id)!.usage!;
      expect(usage.onlyWhenAsked, isTrue, reason: id);
      expect(usage.endpoint, isA<AntigravityUsageEndpoint>(), reason: id);
    }
    // Nobody else is held to it.
    for (final id in [AgentIds.claudeCode, AgentIds.codex]) {
      expect(
        AgentRegistry.builtIn.adapterFor(id)!.usage!.onlyWhenAsked,
        isFalse,
        reason: id,
      );
    }
  });

  test('no runner means nothing is asked', () {
    expect(
      const AntigravityUsageEndpoint().read(contextFor()),
      throwsA(
        isA<UsageException>().having(
          (e) => e.kind,
          'kind',
          UsageFailureKind.notAsked,
        ),
      ),
    );
  });
}
