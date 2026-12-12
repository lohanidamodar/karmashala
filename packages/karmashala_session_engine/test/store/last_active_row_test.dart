import 'package:karmashala_session/session.dart';
import 'package:karmashala_session_engine/store.dart';
import 'package:karmashala_store/database.dart';
import 'package:test/test.dart';

import '../support/store_fixtures.dart';

/// v97: when a session's agent was last seen active is kept on its row, so the
/// lists can still order a stopped or archived session by it (owner,
/// 2026-12-12).
void main() {
  late AppDatabase db;
  late SessionDao dao;

  setUp(() {
    db = AppDatabase.memory();
    dao = SessionDao(db);
    seedWorkspace(db);
    dao.insert(session());
  });
  tearDown(() => db.close());

  test('a new row has never been seen', () {
    expect(dao.getById('s1')!.lastActiveAt, isNull);
  });

  test('a reading is kept, and outlives ending and archiving', () {
    final at = testTime.add(const Duration(hours: 3));
    expect(dao.recordLastActive('s1', at), isTrue);
    dao.updateStatus('s1', SessionStatus.cancelled);
    dao.markArchived('s1', testTime.add(const Duration(hours: 4)));
    expect(dao.getById('s1')!.lastActiveAt, at);
  });

  test('only ever forward', () {
    final later = testTime.add(const Duration(hours: 2));
    dao.recordLastActive('s1', later);
    expect(
      dao.recordLastActive('s1', testTime.add(const Duration(hours: 1))),
      isFalse,
    );
    expect(dao.recordLastActive('s1', later), isFalse);
    expect(dao.getById('s1')!.lastActiveAt, later);
  });

  test('a row that is gone moves nothing', () {
    expect(dao.recordLastActive('nope', testTime), isFalse);
  });

  test('a whole-row write keeps it', () {
    final at = testTime.add(const Duration(minutes: 5));
    dao.recordLastActive('s1', at);
    dao.write(dao.getById('s1')!.copyWith(title: 'Renamed'));
    expect(dao.getById('s1')!.lastActiveAt, at);
  });

  test('it crosses the wire, and an older row reads never seen', () {
    dao.recordLastActive('s1', testTime.add(const Duration(minutes: 1)));
    final row = dao.getById('s1')!;
    expect(Session.fromJson(row.toJson()), row);
    final older = row.toJson()..remove('lastActiveAt');
    expect(Session.fromJson(older).lastActiveAt, isNull);
  });
}
