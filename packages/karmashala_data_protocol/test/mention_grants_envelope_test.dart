import 'dart:convert';

import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:test/test.dart';

/// A person's `@ask:` mention on the wire: the grant their send makes, its
/// revoke, and every grant told whole to each client.
void main() {
  Map<String, Object?> overTheWire(Map<String, Object?> json) =>
      (jsonDecode(jsonEncode(json)) as Map).cast<String, Object?>();

  DataRequest<Object?> sent(DataRequest<Object?> request) =>
      DataEnvelope.readRequest(
        overTheWire(DataEnvelope.request(1, request)),
      ).request!;

  test('the grant names its session and each one mentioned', () {
    final grant = sent(
      const SessionMentionGrant(sessionId: 's1', targets: ['s2', 's3']),
    );
    expect(grant, isA<SessionMentionGrant>());
    grant as SessionMentionGrant;
    expect(grant.sessionId, 's1');
    expect(grant.targets, ['s2', 's3']);
    expect(
      grant.resultFromJson(
        jsonDecode(jsonEncode(grant.resultToJson('(Karmashala: …)'))),
      ),
      '(Karmashala: …)',
    );
  });

  test('a grant with no one mentioned is refused', () {
    expect(
      () => DataRequest.fromJson(SessionMentionGrant.name, {
        'sessionId': 's1',
      }),
      throwsA(isA<DataRefused>()),
    );
  });

  test('the revoke names the pair', () {
    final revoke = sent(
      const SessionMentionRevoke(sessionId: 's1', targetId: 's2'),
    );
    revoke as SessionMentionRevoke;
    expect((revoke.sessionId, revoke.targetId), ('s1', 's2'));
  });

  test('the change carries every grant whole', () {
    final at = DateTime.utc(2026, 12, 18, 9, 30);
    final change = DataChange.fromJson(
      overTheWire(
        MentionGrantsChanged([
          MentionGrant(callerId: 's1', targetId: 's2', grantedAt: at),
        ]).toJson(),
      ),
    );
    change as MentionGrantsChanged;
    expect(change.grants.single.callerId, 's1');
    expect(change.grants.single.targetId, 's2');
    expect(change.grants.single.grantedAt, at);
    final empty = DataChange.fromJson({'change': 'mentionGrantsChanged'});
    expect((empty as MentionGrantsChanged).grants, isEmpty);
  });

  test('its key is the server\'s, not a preference', () {
    expect(PreferenceKeys.isReserved(kMentionGrantsKey), isTrue);
  });
}
