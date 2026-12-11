import 'package:karmashala_session/session.dart';
import 'package:karmashala_session_engine/store.dart';
import 'package:karmashala_store/database.dart';
import 'package:test/test.dart';

import '../support/store_fixtures.dart';

/// v96: a session whose idle agent the server put to sleep says so, in the
/// store and on the wire, until it runs again.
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

  test('a new row is awake', () {
    expect(dao.getById('s1')!.asleepAt, isNull);
    expect(dao.getById('s1')!.isAsleep, isFalse);
  });

  test('markAsleep is read back, and an ending status keeps it', () {
    dao.markAsleep('s1', testTime);
    dao.updateStatus('s1', SessionStatus.completed);
    final row = dao.getById('s1')!;
    expect(row.asleepAt, testTime);
    expect(row.status, SessionStatus.completed);
  });

  test('running again wakes it', () {
    dao.markAsleep('s1', testTime);
    dao.updateStatus('s1', SessionStatus.running);
    expect(dao.getById('s1')!.asleepAt, isNull);
  });

  test('a whole-row write does not wake it', () {
    dao.markAsleep('s1', testTime);
    dao.write(dao.getById('s1')!.copyWith(title: 'Renamed'));
    expect(dao.getById('s1')!.asleepAt, testTime);
  });

  test('the mark crosses the wire, and an older row reads awake', () {
    dao.markAsleep('s1', testTime);
    final row = dao.getById('s1')!;
    expect(Session.fromJson(row.toJson()), row);
    final older = row.toJson()..remove('asleepAt');
    expect(Session.fromJson(older).asleepAt, isNull);
  });
}
