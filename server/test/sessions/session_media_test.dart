import 'dart:convert';
import 'dart:io';

import 'package:agent_cli/descriptors.dart';
import 'package:agent_cli/read.dart';
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_host/src/sessions/session_media.dart';
import 'package:karmashala_host/src/sessions/session_records.dart';
import 'package:karmashala_session_engine/store.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'sync_fixture.dart';

const _png =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhf'
    'DwAChwGA60e6kgAAAABJRU5ErkJggg==';

void main() {
  late SyncFixture fixture;
  late Directory temp;
  late Directory mediaRoot;
  late File rollout;
  const registry = AgentRegistry.builtIn;

  setUp(() async {
    fixture = SyncFixture();
    temp = await Directory.systemTemp.createTemp('session-media-');
    mediaRoot = Directory(p.join(temp.path, 'media'));
    rollout = File(p.join(temp.path, 'rollout.jsonl'));
    fixture.db.execute(
      'INSERT INTO agent_installations '
      '(id, agent_kind, environment_id, executable_path, created_at) '
      "VALUES ('codex-chat', ?, 'windows', 'codex', ?)",
      [AgentIds.codexAcp, launchedAt.toIso8601String()],
    );
    fixture.insert(sessionRow(installation: 'a2', externalId: 'thread'));
    fixture.insert(
      sessionRow(id: 'chat', installation: 'codex-chat', externalId: 'thread'),
    );
    fixture.data.sessionMedia = SessionMedia(
      lookUp: (id) => lookUpSessionRecord(
        id,
        imported: ImportedSessionDao(fixture.db),
        sessions: fixture.sessions,
        installation: fixture.rows.installation,
        locate: (agent, thread) async =>
            agent == AgentIds.codex && thread == 'thread' ? rollout.path : null,
        registry: registry,
        forMedia: true,
      ),
      registry: registry,
      root: mediaRoot.path,
    );
  });

  tearDown(() async {
    fixture.close();
    await temp.delete(recursive: true);
  });

  Future<SessionMediaListing> list(String id, {String? known}) async {
    final request = SessionMediaRead(id, known: known);
    final connection = fixture.data.open((_) {});
    final reply = await connection.handleLater(request);
    return reply.value;
  }

  Map<String, Object?> image() => {
    'type': 'input_image',
    'image_url': 'data:image/png;base64,$_png',
  };

  Future<void> writeRollout(
    List<Map<String, Object?>> payloads,
  ) => rollout.writeAsString(
    payloads
        .map(
          (payload) =>
              '${jsonEncode({'type': 'response_item', 'timestamp': launchedAt.toIso8601String(), 'payload': payload})}\n',
        )
        .join(),
  );

  test('Codex tool media is read through the server with its bytes', () async {
    await writeRollout([
      {
        'type': 'custom_tool_call',
        'name': 'browser_screenshot',
        'call_id': 'capture',
        'input': 'take a picture',
      },
      {
        'type': 'custom_tool_call_output',
        'call_id': 'capture',
        'output': [image()],
      },
    ]);

    final listing = await list('s1');
    expect(listing.items, hasLength(1));
    final item = listing.items.single;
    expect(item.origin, SessionMediaOrigin.captured);
    expect(item.toolName, 'browser_screenshot');
    expect(item.fromAgentEnvironment, isFalse);
    expect(await File(item.path!).readAsBytes(), base64Decode(_png));
    expect((await list('s1', known: listing.stamp)).unchanged, isTrue);
  });

  test('Codex Chat media resolves the rollout behind the app-server', () async {
    await writeRollout([
      {
        'type': 'message',
        'role': 'user',
        'content': [image()],
      },
    ]);

    final listing = await list('chat');
    expect(listing.items, hasLength(1));
    final item = listing.items.single;
    expect(item.origin, SessionMediaOrigin.pasted);
    expect(await File(item.path!).readAsBytes(), base64Decode(_png));
  });

  test('a previous empty Codex media manifest is rebuilt', () async {
    await writeRollout([
      {
        'type': 'function_call_output',
        'output': [image()],
      },
    ]);

    final cache = Directory(p.join(mediaRoot.path, 's1'));
    await SessionMediaStore(cache).refresh(rollout.path, AgentIds.codex);
    final manifest = await cache
        .list()
        .where((entry) => entry is File && entry.path.endsWith('.json'))
        .cast<File>()
        .single;
    final old = jsonDecode(await manifest.readAsString()) as Map;
    old['version'] = 2;
    old['items'] = [];
    old['nextSequence'] = 0;
    await manifest.writeAsString(jsonEncode(old));

    final listing = await list('s1');
    expect(listing.items, hasLength(1));
    final item = listing.items.single;
    expect(item.origin, SessionMediaOrigin.captured);
    expect(await File(item.path!).readAsBytes(), base64Decode(_png));
  });
}
