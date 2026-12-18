import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:riverpod/riverpod.dart';

import '../../../core/data/data_client.dart';
import '../../../core/data/data_providers.dart';

/// Every `@ask:` grant the server keeps, as it last told.
final mentionGrantsProvider = StreamProvider<List<MentionGrant>>((ref) {
  final client = ref.watch(dataClientProvider);
  return (() async* {
    yield client.mentionGrants;
    yield* client.mentionGrantChanges;
  })();
});

/// The sessions session [String]'s agent may message by a person's
/// `@ask:`, oldest grant first.
final sessionMentionGrantsProvider = Provider.autoDispose
    .family<List<MentionGrant>, String>((ref, sessionId) {
      final all = ref.watch(mentionGrantsProvider).value ?? const [];
      return [
        for (final grant in all)
          if (grant.callerId == sessionId) grant,
      ]..sort((a, b) => a.grantedAt.compareTo(b.grantedAt));
    });

/// Making and taking back `@ask:` grants. The server keeps them and tells
/// every client.
class MentionGrantActions {
  const MentionGrantActions(this._client);

  final DataClient _client;

  /// Grants session [sessionId]'s agent [targets], as the person's send
  /// goes; answers the note to put ahead of the message. Throws a
  /// [StateError] in the server's words when it refuses.
  Future<String> grant(String sessionId, List<String> targets) async {
    try {
      return await _client.write(
        SessionMentionGrant(sessionId: sessionId, targets: targets),
        domain: DataDomain.sessions,
      );
    } on DataRefused catch (refusal) {
      throw StateError(
        'Nothing was sent: the @ask: mention could not be granted — '
        '${refusal.message}',
      );
    }
  }

  /// [text] as session [sessionId]'s agent is to read it: each of [asked],
  /// the sessions its person picked with `@ask:`, granted first, and the
  /// server's note ahead of the words. Unchanged when none was picked.
  Future<String> prepare(
    String sessionId,
    String text, {
    required List<String> asked,
  }) async {
    if (asked.isEmpty) return text;
    final note = await grant(sessionId, asked);
    return '$note\n\n$text';
  }

  Future<void> revoke(String sessionId, String targetId) => _client.write(
    SessionMentionRevoke(sessionId: sessionId, targetId: targetId),
    domain: DataDomain.sessions,
  );
}

final mentionGrantActionsProvider = Provider<MentionGrantActions>(
  (ref) => MentionGrantActions(ref.watch(dataClientProvider)),
);
