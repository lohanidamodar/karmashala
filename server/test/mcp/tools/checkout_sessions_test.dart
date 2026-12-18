import 'package:agent_cli/process.dart';
import 'package:karmashala_host/src/mcp/tools/checkout_sessions.dart';
import 'package:karmashala_git/repositories.dart' show Repository;
import 'package:karmashala_projects/store.dart';
import 'package:karmashala_session/session.dart';
import 'package:karmashala_session_engine/store.dart';
import 'package:karmashala_store/database.dart';
import 'package:test/test.dart';

/// Which sessions ran in a checkout — what lets a parent remove a worktree
/// only its own sub-sessions used.
void main() {
  final t0 = DateTime.utc(2026, 12, 18);
  const tree = EnvironmentPath(environmentId: 'windows', path: r'C:\src\wt');
  late AppDatabase database;

  void session(
    String id, {
    String repositoryId = 'main',
    EnvironmentPath? worktree,
    EnvironmentPath? workingDirectory,
  }) => SessionDao(database).insert(
    Session(
      id: id,
      repositoryId: repositoryId,
      agentInstallationId: 'a1',
      title: id,
      useWorktree: worktree != null,
      worktree: worktree,
      workingDirectory: workingDirectory,
      status: SessionStatus.completed,
      createdAt: t0,
    ),
  );

  setUp(() {
    database = AppDatabase.memory();
    database.execute('PRAGMA foreign_keys = OFF;');
    RepositoryDao(database).insert(
      Repository(
        id: 'wt',
        projectId: 'p',
        name: 'wt',
        path: tree,
        createdAt: t0,
      ),
    );
  });

  tearDown(() => database.close());

  test('names the sessions on it, in its directory, or attached to it', () {
    session('onIt', repositoryId: 'wt');
    session('madeIt', worktree: tree);
    session('inIt', workingDirectory: tree);
    session('attached');
    SessionRepositoryDao(database).link('attached', 'wt');
    session('elsewhere');

    expect(sessionsRecordedIn(database, 'wt')?.toSet(), {
      'onIt',
      'madeIt',
      'inIt',
      'attached',
    });
  });

  test('an unrecorded checkout is not known, and an unused one is empty', () {
    expect(sessionsRecordedIn(database, 'never'), isNull);
    expect(sessionsRecordedIn(database, 'wt'), isEmpty);
  });
}
