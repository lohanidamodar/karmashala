import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_host/data.dart';
import 'package:karmashala_host/src/serve/server_features.dart';
import 'package:karmashala_host/src/sessions/session_mention_grants.dart';
import 'package:karmashala_remote/remote.dart' show Capability, CapabilitySet;
import 'package:karmashala_session/session.dart';
import 'package:karmashala_store/database.dart';
import 'package:test/test.dart';

/// **`@ask:` grants**: made only by a person's own send, through
/// `sessions.mentions.grant`; kept per (caller, target) under a server key;
/// told to every client; counted while both sessions exist and neither is
/// archived; taken back by `sessions.mentions.revoke`.
void main() {
  final now = DateTime.utc(2026, 12, 18, 9);
  late AppDatabase db;
  late DataService service;
  late DataSession app;
  late List<DataChanges> told;
  late SessionMentionGrants grants;

  void seedWorkspace() {
    const at = '2026-01-01T00:00:00.000Z';
    db.execute(
      'INSERT INTO execution_environments (id, kind, name, created_at) '
      "VALUES ('windows', 'windowsNative', 'Windows', ?);",
      [at],
    );
    db.execute(
      'INSERT INTO projects (id, name, root_environment_id, root_path, '
      "created_at) VALUES ('p1', 'Demo', 'windows', 'C:\\src\\p1', ?);",
      [at],
    );
    db.execute(
      'INSERT INTO repositories (id, project_id, name, environment_id, path, '
      "created_at) VALUES ('r1', 'p1', 'r1', 'windows', 'C:\\src\\r1', ?);",
      [at],
    );
    db.execute(
      'INSERT INTO agent_installations '
      '(id, agent_kind, environment_id, executable_path, created_at) '
      "VALUES ('a1', 'claude-code', 'windows', 'claude', ?);",
      [at],
    );
  }

  void add(String id, String title) => app.handle(
    SessionCreate(
      Session(
        id: id,
        repositoryId: 'r1',
        agentInstallationId: 'a1',
        title: title,
        useWorktree: false,
        status: SessionStatus.completed,
        createdAt: now,
      ),
    ),
  );

  List<DataChange> greeting() {
    final greeted = <DataChanges>[];
    service.open(greeted.add).handle(const DataSubscribe());
    return [for (final batch in greeted) ...batch.changes];
  }

  setUp(() {
    db = AppDatabase.memory();
    seedWorkspace();
    service = DataService(db, clock: () => now);
    app = service.open((_) {});
    told = [];
    service.open(told.add).handle(const DataSubscribe());
    add('me', 'Asker');
    add('far', 'Build fixes');
    add('other', 'Docs');
    grants = SessionMentionGrants(db);
  });
  tearDown(() => db.close());

  test('a client\'s send grants the pair, answers the note the agent reads, '
      'and every client is told', () {
    final note = app
        .handle(
          const SessionMentionGrant(sessionId: 'me', targets: ['far', 'far']),
        )
        .value;

    expect(grants.allows('me', 'far'), isTrue);
    expect(grants.allows('far', 'me'), isFalse);
    expect(grants.allows('me', 'other'), isFalse);
    expect(note, contains('"Build fixes"'));
    expect(note, contains('sessionId: far'));
    expect(note, contains('session_send'));
    expect(note, contains('comes back'));
    final changed = told
        .expand((b) => b.changes)
        .whereType<MentionGrantsChanged>()
        .last;
    expect(
      [for (final g in changed.grants) (g.callerId, g.targetId, g.grantedAt)],
      [('me', 'far', now)],
    );
    expect(greeting(), contains(isA<MentionGrantsChanged>()));
  });

  test('nothing granted, a subscriber hears nothing', () {
    expect(greeting(), isNot(contains(isA<MentionGrantsChanged>())));
  });

  test('a session it cannot name is refused, and nothing is kept', () {
    for (final request in const [
      SessionMentionGrant(sessionId: 'me', targets: []),
      SessionMentionGrant(sessionId: 'me', targets: ['me']),
      SessionMentionGrant(sessionId: 'me', targets: ['far', 'gone']),
      SessionMentionGrant(sessionId: 'gone', targets: ['far']),
    ]) {
      expect(
        () => app.handle(request),
        throwsA(isA<DataRefused>()),
        reason: '${request.sessionId} → ${request.targets}',
      );
    }
    expect(db.readMetadata(kMentionGrantsKey), isNull);
  });

  test('revoked, it no longer counts, and every client is told', () {
    app.handle(const SessionMentionGrant(sessionId: 'me', targets: ['far']));
    app.handle(const SessionMentionRevoke(sessionId: 'me', targetId: 'far'));
    expect(grants.allows('me', 'far'), isFalse);
    expect(
      told.expand((b) => b.changes).whereType<MentionGrantsChanged>().last,
      isA<MentionGrantsChanged>().having((c) => c.grants, 'grants', isEmpty),
    );
  });

  test('it counts only while both sessions exist and neither is archived', () {
    app.handle(const SessionMentionGrant(sessionId: 'me', targets: ['far']));
    app.handle(const SessionsArchive(['far']));
    expect(grants.allows('me', 'far'), isFalse);
    app.handle(const SessionsUnarchive(['far']));
    expect(grants.allows('me', 'far'), isTrue);
    app.handle(const SessionDelete('far'));
    expect(grants.allows('me', 'far'), isFalse);
    expect(grants.all(), isEmpty);
  });

  test('is not a preference a client can write', () {
    expect(
      () => app.handle(PreferenceSet(kMentionGrantsKey, '[]')),
      throwsA(
        isA<DataRefused>().having(
          (r) => r.code,
          'code',
          DataRefusalCode.reserved,
        ),
      ),
    );
  });

  test('a phone needs what starting a session needs to grant, nothing to '
      'revoke', () {
    const grant = SessionMentionGrant(sessionId: 'me', targets: ['far']);
    expect(
      phoneRefusal(grant, grants: CapabilitySet.none),
      contains('start_session'),
    );
    expect(
      phoneRefusal(grant, grants: CapabilitySet.of([Capability.startSession])),
      isNull,
    );
    expect(
      phoneRefusal(
        const SessionMentionRevoke(sessionId: 'me', targetId: 'far'),
        grants: CapabilitySet.none,
      ),
      isNull,
    );
  });

  test('the server announces it', () {
    expect(kServerFeatures, contains(SessionMentionGrant.feature));
  });
}
