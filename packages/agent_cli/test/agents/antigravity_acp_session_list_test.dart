import 'dart:convert';
import 'dart:io';

import 'package:agent_cli/agent_cli.dart';
import 'package:agent_cli/src/agents/antigravity/antigravity_acp_session_list.dart';
import 'package:test/test.dart';

import '../support/fake_command_runner.dart';
import '../support/fixtures.dart';

/// An `agy acp` that answers `initialize` and `session/list` the way agy
/// 1.5.21 did in WSL on 2026-12-02 (raw/acp_run1.log), trimmed.
class _Agy extends FakeProcessHandle {
  _Agy({this.version = '1.5.21', this.lists = true, required this.sessions});

  final String version;
  final bool lists;
  final List<Map<String, Object?>> sessions;
  final methods = <String>[];

  @override
  void writeLine(String line) {
    super.writeLine(line);
    final request = jsonDecode(line) as Map<String, Object?>;
    final method = request['method']! as String;
    methods.add(method);
    final result = switch (method) {
      'initialize' => {
        'protocolVersion': 1,
        'agentCapabilities': {
          'loadSession': true,
          'sessionCapabilities': {
            'resume': <String, Object?>{},
            'close': <String, Object?>{},
            'load': <String, Object?>{},
            if (lists) 'list': <String, Object?>{},
          },
        },
        'agentInfo': {'name': 'Antigravity ACP Server', 'version': version},
      },
      'session/list' => {'sessions': sessions},
      _ => null,
    };
    Future(
      () => emitStdout(
        jsonEncode({'jsonrpc': '2.0', 'id': request['id'], 'result': result}),
      ),
    );
  }

  @override
  Future<void> closeStdin() async {
    await super.closeStdin();
    complete();
  }
}

/// Answers `initialize`, then no longer reads stdin.
class _GoneAfterInitialize extends _Agy {
  _GoneAfterInitialize() : super(sessions: const []);

  @override
  void writeLine(String line) {
    if (methods.isNotEmpty) throw StateError('stdin is gone');
    super.writeLine(line);
  }
}

void main() {
  final environment = wslEnv();
  const scratch = '/tmp';
  final listed = [
    {
      'sessionId': 'c1',
      'cwd': '/home/me/src/shop',
      'title': 'Speed up the cart',
      'updatedAt': '2026-12-01T10:00:00Z',
    },
    // An old conversation that recorded no workspace: agy fills in where its
    // server was started.
    {'sessionId': 'c2', 'cwd': scratch, 'title': 'Old one'},
  ];

  StoreServerLaunch launch({String? version = '1.5.21'}) => StoreServerLaunch(
    environment: environment,
    executable: '/home/me/.local/bin/agy',
    acpListing: AcpStoreListing(
      arguments: const ['acp'],
      since: '1.5.15',
      version: version,
    ),
  );

  test('lists over ACP: initialize, then session/list, from a scratch folder '
      'whose own entries are left out; asked once while fresh', () async {
    final started = <(String, List<String>)>[];
    _Agy? agy;
    var now = DateTime.utc(2026, 12, 2, 12);
    final list = AntigravityAcpSessionList(
      connect: (launch, directory) async {
        started.add((directory, launch.acpListing!.arguments));
        return agy = _Agy(sessions: listed);
      },
      now: () => now,
    );

    final sessions = (await list.list(launch()))!;
    expect(started.single.$1, scratch);
    expect(started.single.$2, ['acp']);
    expect(agy!.methods, ['initialize', 'session/list']);
    expect(agy!.stdinClosed, isTrue);
    expect(sessions.map((s) => s.sessionId), ['c1']);
    expect(sessions.single.cwd, '/home/me/src/shop');
    expect(sessions.single.updatedAt, DateTime.utc(2026, 12, 1, 10));

    now = now.add(const Duration(minutes: 5));
    await list.list(launch());
    expect(list.asked, 1, reason: 'inside freshFor the last list answers');
    now = now.add(const Duration(minutes: 6));
    await list.list(launch());
    expect(list.asked, 2);
  });

  test('an agy gone after the handshake is a failure, and raises nothing '
      'behind the caller', () async {
    final list = AntigravityAcpSessionList(
      connect: (_, _) async => _GoneAfterInitialize(),
    );
    // The test zone fails on an error nobody awaited.
    expect(await list.list(launch()), isNull);
    await Future<void>.delayed(Duration.zero);
    expect(
      list.lastFailureByEnvironment[environment.id],
      contains('stdin is gone'),
    );
  });

  test('an agy older than 1.5.15 is never started, and says why', () async {
    final list = AntigravityAcpSessionList(
      connect: (_, _) async => fail('started an old agy'),
    );
    expect(await list.list(launch(version: '1.5.14')), isNull);
    expect(await list.list(launch(version: null)), isNull);
    expect(list.asked, 0);
    expect(
      list.lastFailureByEnvironment[environment.id],
      contains('older than 1.5.15'),
    );
  });

  test('a server reporting an old release, or no session/list, is not '
      'listed, and not asked again until the backoff', () async {
    var now = DateTime.utc(2026, 12, 2, 12);
    final old = AntigravityAcpSessionList(
      connect: (_, _) async => _Agy(version: '1.5.10', sessions: listed),
      now: () => now,
    );
    expect(await old.list(launch()), isNull);
    expect(old.lastFailureByEnvironment[environment.id], contains('1.5.10'));
    now = now.add(const Duration(minutes: 20));
    await old.list(launch());
    expect(old.asked, 1);

    final noList = AntigravityAcpSessionList(
      connect: (_, _) async => _Agy(lists: false, sessions: listed),
    );
    expect(await noList.list(launch()), isNull);
    expect(
      noList.lastFailureByEnvironment[environment.id],
      contains('session/list'),
    );
  });

  test('the store reader answers from the ACP list, the title only as a '
      'preview; with no list it reads the store', () async {
    final home = Directory.systemTemp.createTempSync('agy_store');
    addTearDown(() => home.deleteSync(recursive: true));
    Directory('${home.path}/conversations').createSync();
    File('${home.path}/conversations/c1.pb').writeAsStringSync('');

    final reader = AntigravityStoreSessions(
      acpList: AntigravityAcpSessionList(
        connect: (_, _) async => _Agy(sessions: listed),
      ),
    );
    final detected = await reader.read(
      home.path,
      environment.id,
      storeServer: launch(),
    );
    final session = detected.single;
    expect(session.cli, AgentIds.antigravity);
    expect(session.sessionId, 'c1');
    expect(session.cwd.path, '/home/me/src/shop');
    expect(session.title, isNull);
    expect(session.preview, 'Speed up the cart');
    expect(session.filePath, endsWith('c1.pb'));

    // No launch, or one that cannot list: the store, read-only.
    expect(await reader.read(home.path, environment.id), isEmpty);
  });

  test('a terminal Antigravity install is listed through agy acp; a Codex one '
      'keeps its app-server and no listing', () async {
    final locator = CliStoreLocator(
      runnerFor: (_) => FakeCommandRunner(),
      installations: [
        agentInstallation(
          id: 'g1',
          agentId: AgentIds.antigravity,
          path: r'C:\Users\me\.local\bin\agy.exe',
          version: '1.5.21',
        ),
        agentInstallation(
          id: 'x1',
          agentId: AgentIds.codex,
          path: r'C:\bin\codex.exe',
        ),
      ],
      environment: {'USERPROFILE': r'C:\Users\me'},
    );
    final store = (await locator.locate([windowsEnv()])).single;
    final agy = store.storeServerFor(AgentIds.antigravity)!;
    expect(agy.executable, r'C:\Users\me\.local\bin\agy.exe');
    expect(agy.acpListing!.arguments, ['acp']);
    expect(agy.acpListing!.since, '1.5.15');
    expect(agy.acpListing!.version, '1.5.21');
    expect(store.storeServerFor(AgentIds.codex)!.acpListing, isNull);
  });
}
