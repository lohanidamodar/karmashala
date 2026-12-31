import 'dart:io';

import 'package:agent_cli/process.dart';
import 'package:agent_cli/read.dart';
import 'package:karmashala_host/src/sessions/launch/conversation_presence.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  const conversation = 'e082b9a2-7653-4f90-bded-3bab58595a7d';
  late Directory tmp;

  setUp(() => tmp = Directory.systemTemp.createTempSync('presence_test_'));
  tearDown(() => tmp.deleteSync(recursive: true));

  /// A Claude home for [environment], with [conversation] filed under [cwd].
  CliStore store(String environment, {String? cwd}) {
    final home = p.join(tmp.path, environment, '.claude');
    Directory(p.join(home, 'projects')).createSync(recursive: true);
    if (cwd != null) {
      File(
          p.join(
            home,
            'projects',
            claudeStoreDirectoryName(cwd),
            '$conversation.jsonl',
          ),
        )
        ..createSync(recursive: true)
        ..writeAsStringSync('{}\n');
    }
    return CliStore(
      environmentId: environment,
      homesByAgentId: {'claudeCode': home},
    );
  }

  /// A home that is not there to list, as a dead `\\wsl.localhost` share is.
  CliStore unreadable(String environment) => CliStore(
    environmentId: environment,
    homesByAgentId: {'claudeCode': p.join(tmp.path, 'gone', '.claude')},
  );

  Future<ConversationPresence> ask(List<CliStore> stores, String environment) =>
      ConversationPresenceReader(
        locator: _Located(stores),
        environmentsHere: () => const [],
      ).presenceOf('claudeCode', conversation, environment);

  test("another environment's store cannot call a conversation absent when "
      'its own could not be read', () async {
    expect(
      await ask([store('windows'), unreadable('wsl')], 'wsl'),
      ConversationPresence.unknown,
    );
  });

  test('a store that was not located at all is "could not tell"', () async {
    expect(await ask([store('windows')], 'wsl'), ConversationPresence.unknown);
  });

  test("its own store read to the end without it is absent, whatever "
      'another could not say', () async {
    expect(
      await ask([unreadable('windows'), store('wsl')], 'wsl'),
      ConversationPresence.absent,
    );
    expect(
      await ask([store('wsl'), unreadable('windows')], 'wsl'),
      ConversationPresence.absent,
    );
  });

  test('a conversation any store holds is present', () async {
    expect(
      await ask([store('windows', cwd: r'C:\src\app'), store('wsl')], 'wsl'),
      ConversationPresence.present,
    );
  });

  for (final (cwd, folder) in [
    (
      '/mnt/c/Users/me/projects/games/nepaligames.com',
      '-mnt-c-Users-me-projects-games-nepaligames-com',
    ),
    (
      r'C:\Users\me\projects\personal\gyanihatti.com',
      'C--Users-me-projects-personal-gyanihatti-com',
    ),
    ('/home/me/.config/my_app v2', '-home-me--config-my-app-v2'),
    (r'C:\My Projects\snake_case', 'C--My-Projects-snake-case'),
  ]) {
    test('$cwd is found, filed under $folder', () async {
      expect(claudeStoreDirectoryName(cwd), folder);
      expect(
        await ask([store('windows'), store('wsl', cwd: cwd)], 'wsl'),
        ConversationPresence.present,
      );
    });
  }
}

class _Located extends CliStoreLocator {
  _Located(this.stores) : super(runnerFor: (_) => throw UnimplementedError());

  final List<CliStore> stores;

  @override
  Future<List<CliStore>> locate(
    List<ExecutionEnvironment> environments,
  ) async => stores;
}
