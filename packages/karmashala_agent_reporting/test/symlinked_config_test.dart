import 'dart:convert';
import 'dart:io';

import 'package:agent_cli/descriptors.dart';
import 'package:agent_cli/process.dart';
import 'package:karmashala_agent_reporting/hooks.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/temp_directory.dart';

/// A config kept in a dotfiles repository and linked into the agent's home is
/// edited where it lives: the link stays a link.
void main() {
  const endpoint = AgentHookEndpoint(port: 4242, token: 'tok');
  final claude = AgentRegistry.builtIn.byId('claudeCode')!;
  final antigravity = AgentRegistry.builtIn.byId('antigravity')!;
  final entry = karmashalaMcpEntry(
    kind: EnvironmentKind.windowsNative,
    bridgePath: r'C:\Karmashala\karmashala_mcp.exe',
  );

  Future<bool> installHooks(String storeHome) =>
      AgentHookInstaller(restrict: (_, _) async => true).install(
        descriptor: claude,
        storeHome: storeHome,
        endpoint: endpoint,
        environment: EnvironmentKind.windowsNative,
      );

  group('on this machine', () {
    late Directory temp;
    late File target;
    setUp(() {
      temp = Directory.systemTemp.createTempSync('karmashala_link_');
      target = File(p.join(temp.path, 'dotfiles', 'config.json'));
      target.parent.createSync();
    });
    tearDown(() => removeTempDirectory(temp));

    /// False, with the test skipped, where Windows refuses to make a link.
    bool link(String path, String to) {
      Directory(p.dirname(path)).createSync(recursive: true);
      try {
        Link(path).createSync(to);
        return true;
      } on FileSystemException catch (error) {
        markTestSkipped('this machine will not create a symlink: $error');
        return false;
      }
    }

    test('hooks land in the file a linked config points at', () async {
      final home = p.join(temp.path, 'home');
      final config = p.join(home, 'settings.json');
      target.writeAsStringSync('{"model": "opus"}');
      if (!link(config, target.path)) return;

      expect(await installHooks(home), isTrue);

      expect(FileSystemEntity.isLinkSync(config), isTrue);
      final json = jsonDecode(target.readAsStringSync()) as Map;
      expect(json['model'], 'opus');
      expect(json['hooks'], isA<Map>());
      expect(target.parent.listSync(), hasLength(1), reason: 'nothing staged');
    });

    test('a link to a file that is not there yet creates that file', () async {
      final home = p.join(temp.path, 'home');
      final config = p.join(home, 'settings.json');
      if (!link(config, p.join('..', 'dotfiles', 'config.json'))) return;

      expect(await installHooks(home), isTrue);

      expect(FileSystemEntity.isLinkSync(config), isTrue);
      expect(target.readAsStringSync(), contains('"hooks"'));
    });

    test('the MCP entry lands in the file a linked config points at', () async {
      final store = p.join(temp.path, '.gemini', 'antigravity-cli');
      Directory(store).createSync(recursive: true);
      final config = p.join(temp.path, '.gemini', 'config', 'mcp_config.json');
      target.writeAsStringSync('{"other": true}');
      if (!link(config, target.path)) return;
      const installer = AgentMcpEntryInstaller();

      expect(
        await installer.install(antigravity, store, entry),
        KarmashalaMcpEntryState.current,
      );

      expect(FileSystemEntity.isLinkSync(config), isTrue);
      final json = jsonDecode(target.readAsStringSync()) as Map;
      expect(json['other'], isTrue);
      expect(json['mcpServers'], {'karmashala': entry});
    });
  });

  // A Linux symlink cannot be followed over the share: it reads as absent, so
  // the person's settings would be replaced by a file holding only our hooks.
  test('a config linked inside a WSL distribution is written through', () async {
    const distribution = 'archlinux';
    String? made;
    if (Platform.isWindows) {
      try {
        final result = await Process.run('wsl.exe', [
          '-d',
          distribution,
          '--exec',
          'sh',
          '-c',
          r'd=$(mktemp -d /tmp/karmashala_link.XXXXXX) && mkdir "$d/home" '
              r'"$d/dot" && printf %s "{\"model\": \"opus\"}" > "$d/dot/s.json" '
              r'&& ln -s ../dot/s.json "$d/home/settings.json" && printf %s "$d"',
        ]);
        if (result.exitCode == 0) made = '${result.stdout}'.trim();
      } on ProcessException {
        // No WSL here.
      }
    }
    if (made == null || !made.startsWith('/tmp/karmashala_link.')) {
      return markTestSkipped('no $distribution distribution here');
    }
    final linuxDir = made;
    addTearDown(
      () => Process.run('wsl.exe', [
        '-d',
        distribution,
        '--exec',
        'rm',
        '-rf',
        '--',
        linuxDir,
      ]),
    );
    final inside = linuxDir.replaceAll('/', r'\');
    final root = WslShare.rootsOf(
      distribution,
    ).where((root) => _answers('$root$inside')).firstOrNull;
    if (root == null) return markTestSkipped('the WSL share does not answer');

    expect(await installHooks('$root$inside\\home'), isTrue);

    expect(
      FileSystemEntity.isLinkSync('$root$inside\\home\\settings.json'),
      isTrue,
    );
    final target = File('$root$inside\\dot\\s.json');
    final json = jsonDecode(target.readAsStringSync()) as Map;
    expect(json['model'], 'opus');
    expect(json['hooks'], isA<Map>());
  });
}

/// Whether [directory] is there; `wsl.localhost` can fail outright instead.
bool _answers(String directory) {
  try {
    return Directory(directory).existsSync();
  } on FileSystemException {
    return false;
  }
}
