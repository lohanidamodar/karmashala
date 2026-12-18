import 'package:karmashala_git/repositories.dart' show Checkout;
import 'package:karmashala_projects/store.dart' show RepositoryDao;
import 'package:karmashala_session_engine/store.dart'
    show SessionDao, SessionRepositoryDao;
import 'package:karmashala_store/database.dart';

/// The sessions recorded in the checkout [repositoryId], archived ones too:
/// on it, in its directory as their worktree or working directory, or with it
/// attached. Null when no such checkout is recorded.
List<String>? sessionsRecordedIn(AppDatabase database, String repositoryId) {
  final checkout = RepositoryDao(database).getById(repositoryId);
  if (checkout == null) return null;
  final here = Checkout(checkout.path);
  final links = SessionRepositoryDao(database).all();
  return [
    for (final session in SessionDao(database).getAll())
      if (session.repositoryId == repositoryId ||
          (session.worktree != null && Checkout(session.worktree!) == here) ||
          (session.workingDirectory != null &&
              Checkout(session.workingDirectory!) == here) ||
          (links[session.id]?.any((l) => l.repositoryId == repositoryId) ??
              false))
        session.id,
  ];
}
