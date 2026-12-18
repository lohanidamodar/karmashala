import 'package:karmashala_host/data.dart' show DataService;
import 'package:karmashala_host/src/mcp/tools/server_tool_context.dart';
import 'package:karmashala_host/src/mcp/tools/session_archive_tool_set.dart';
import 'package:karmashala_host/src/mcp/tools/session_liveness.dart';
import 'package:karmashala_host/src/mcp/tools/session_tool_schemas.dart';
import 'package:karmashala_session/session.dart';
import 'package:karmashala_session_engine/store.dart';
import 'package:karmashala_store/database.dart';
import 'package:test/test.dart';

/// `session_archive` and `session_unarchive`: an agent tidies up the sessions
/// it spawned — its children and their descendants, once they have ended —
/// and nothing else.
void main() {
  final t0 = DateTime.utc(2026, 10, 6, 12);
  late AppDatabase database;
  late ServerToolContext context;
  late SessionArchiveToolSet tools;
  late Set<String> running;

  void insert(
    String id, {
    String? parent,
    SessionStatus status = SessionStatus.completed,
  }) => SessionDao(database).insert(
    Session(
      id: id,
      repositoryId: 'r1',
      agentInstallationId: 'a1',
      title: 'Work $id',
      useWorktree: false,
      status: status,
      createdAt: t0,
      parentSessionId: parent,
    ),
  );

  Session row(String id) => SessionDao(database).getById(id)!;

  Future<Object?> call(String tool, String target, String? caller) =>
      tools.call(tool, {'sessionId': target}, caller)!;

  setUp(() {
    database = AppDatabase.memory();
    database.execute('PRAGMA foreign_keys = OFF;');
    running = {};
    context = ServerToolContext(
      database: database,
      data: DataService(
        database,
        clock: () => t0,
        runsSession: running.contains,
      ),
      dataDirectory: '/nowhere',
      clock: () => t0,
    );
    tools = SessionArchiveToolSet(
      context,
      liveness: SessionLiveness(running.contains),
    );
    insert('lead', status: SessionStatus.running);
    insert('child', parent: 'lead');
    insert('grandchild', parent: 'child');
    insert('busy', parent: 'lead', status: SessionStatus.running);
    insert('stranger');
  });

  tearDown(() {
    context.close();
    database.close();
  });

  test('serves both tools with sessionId required', () {
    final names = {for (final s in tools.schemas) s['name']};
    expect(names, {'session_archive', 'session_unarchive', 'session_delete'});
    for (final schema in tools.schemas) {
      final input = schema['inputSchema']! as Map<String, Object?>;
      expect(input['required'], ['sessionId']);
    }
  });

  test('archives an ended child and its ended descendants', () async {
    final answer = await call('session_archive', 'child', 'lead') as Map;
    expect(answer['archived'], ['child', 'grandchild']);
    expect(answer['leftLive'], isEmpty);
    expect(row('child').isArchived, isTrue);
    expect(row('grandchild').isArchived, isTrue);
  });

  test('a descendant further down counts as the caller\'s own', () async {
    await call('session_archive', 'grandchild', 'lead');
    expect(row('grandchild').isArchived, isTrue);
  });

  test('a live child is refused with the reason, and nothing is archived', () {
    expect(
      call('session_archive', 'busy', 'lead'),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('still running'),
        ),
      ),
    );
    expect(row('busy').isArchived, isFalse);
  });

  test('a session the server runs is live whatever its row says', () {
    running.add('child');
    expect(call('session_archive', 'child', 'lead'), throwsStateError);
    expect(row('child').isArchived, isFalse);
  });

  test('a session that is not the caller\'s is refused', () {
    expect(
      call('session_archive', 'stranger', 'lead'),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('not one you started'),
        ),
      ),
    );
    expect(call('session_archive', 'lead', 'child'), throwsStateError);
    expect(row('stranger').isArchived, isFalse);
    expect(row('lead').isArchived, isFalse);
  });

  test('a caller cannot archive itself, nor act without a session', () {
    expect(call('session_archive', 'child', 'child'), throwsStateError);
    expect(call('session_archive', 'child', null), throwsStateError);
    expect(
      tools.call('session_archive', const {}, 'lead'),
      throwsArgumentError,
    );
  });

  test('an unknown session is refused', () {
    expect(call('session_archive', 'never', 'lead'), throwsStateError);
  });

  test(
    'unarchive follows the same rules and restores the descendants',
    () async {
      await call('session_archive', 'child', 'lead');
      expect(call('session_unarchive', 'child', 'stranger'), throwsStateError);

      final answer = await call('session_unarchive', 'child', 'lead') as Map;
      expect(answer['unarchived'], ['child', 'grandchild']);
      expect(row('child').isArchived, isFalse);
    },
  );

  test('session_end says a parent ends its child once the work is merged or '
      'handed back, then archives it — ending is not archiving', () {
    final end = sessionControlToolSchemas.firstWhere(
      (s) => s['name'] == 'session_end',
    );
    final description = end['description']! as String;
    expect(description, contains('merged or handed back'));
    expect(description, contains('then archives it with session_archive'));
  });
  group('session_delete', () {
    bool gone(String id) => SessionDao(database).getById(id) == null;

    test(
      'deletes an ended sub-session it started, and only that row',
      () async {
        insert('leaf', parent: 'lead');
        final answer = await call('session_delete', 'leaf', 'lead') as Map;
        expect(answer['sessionId'], 'leaf');
        expect(answer['deleted'], isTrue);
        expect(gone('leaf'), isTrue);
        expect(gone('lead'), isFalse);
        expect(gone('child'), isFalse);
      },
    );

    test('a descendant further down counts as the caller\'s own', () async {
      await call('session_delete', 'grandchild', 'lead');
      expect(gone('grandchild'), isTrue);
    });

    test('a sub-session with sub-sessions of its own is refused', () {
      expect(
        call('session_delete', 'child', 'lead'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains('grandchild'), contains('Nothing was done')),
          ),
        ),
      );
      expect(gone('child'), isFalse);
    });

    test('a live or unfinished sub-session is refused: end it first', () {
      insert('waiting', parent: 'lead', status: SessionStatus.created);
      for (final id in ['busy', 'waiting']) {
        expect(
          call('session_delete', id, 'lead'),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('session_end'),
            ),
          ),
          reason: id,
        );
        expect(gone(id), isFalse, reason: id);
      }
    });

    test('a session the server runs is live whatever its row says', () {
      running.add('grandchild');
      expect(call('session_delete', 'grandchild', 'lead'), throwsStateError);
      expect(gone('grandchild'), isFalse);
    });

    test('a session that is not the caller\'s is refused', () {
      expect(
        call('session_delete', 'stranger', 'lead'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('not one you started'),
          ),
        ),
      );
      expect(call('session_delete', 'lead', 'child'), throwsStateError);
      expect(call('session_delete', 'child', 'child'), throwsStateError);
      expect(call('session_delete', 'grandchild', null), throwsStateError);
      expect(
        tools.call('session_delete', const {}, 'lead'),
        throwsArgumentError,
      );
      expect(gone('stranger'), isFalse);
      expect(gone('lead'), isFalse);
    });

    test('says it is permanent', () {
      final schema = tools.schemas.firstWhere(
        (s) => s['name'] == 'session_delete',
      );
      expect(schema['description'], contains('no undo'));
    });
  });
}
