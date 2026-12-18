import 'package:riverpod/riverpod.dart';

import 'package:karmashala_session/resume.dart';
import 'session_providers.dart';
import 'session_status_providers.dart';

/// The newest reading the app holds about session [openId], with
/// [storeModifiedAt] for a row only its CLI store file can date.
typedef SessionLastActiveLookup =
    SessionLastActive Function(String openId, {DateTime? storeModifiedAt});

/// **The one reading every session list orders by** — a map lookup, not a
/// sweep, which is what makes it affordable in Quick Open. Unknown sorts last.
///
/// The live status covers only the sessions the server is watching now; a
/// session that stopped, went quiet or was archived falls back to the time
/// the server kept on its row (`Session.lastActiveAt`) — without it, one used
/// an hour ago sorted by the day it was created (owner, 2026-12-12).
final sessionLastActiveProvider = Provider<SessionLastActiveLookup>((ref) {
  final statusOf = ref.read(sessionStatusLookupProvider);
  final rows = ref.read(sessionsDataProvider);
  return (openId, {DateTime? storeModifiedAt}) => newestLastActive(
    agentEvidenceAt: agentEvidenceAt(statusOf(openId)),
    storeModifiedAt: storeModifiedAt,
    recordedAt: rows.getById(openId)?.lastActiveAt,
  );
});
