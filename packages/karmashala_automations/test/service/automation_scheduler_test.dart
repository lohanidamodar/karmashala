import 'dart:async';

import 'package:karmashala_automations/karmashala_automations.dart';
import 'package:karmashala_automations/store.dart';
import 'package:karmashala_store/database.dart';
import 'package:test/test.dart';

import 'service_fixtures.dart';

class _RecordingFiring implements AutomationFiring {
  _RecordingFiring(this.dao, this.now);
  final AutomationDao dao;
  final DateTime Function() now;
  final fired = <({String id, DateTime due, String? queuedId})>[];
  Object? failWith;
  void Function()? onFire;
  var next = 0;

  @override
  Future<void> fire(
    Automation automation,
    DateTime scheduledFor, {
    String note = '',
    AutomationRun? queued,
  }) async {
    if (failWith case final error?) throw error;
    fired.add((id: automation.id, due: scheduledFor, queuedId: queued?.id));
    onFire?.call();
    final run =
        (queued ??
                AutomationRun(
                  id: 'fired-${next++}',
                  automationId: automation.id,
                  scheduledFor: scheduledFor,
                  firedAt: now(),
                  state: AutomationRunState.running,
                  reason: note,
                ))
            .copyWith(state: AutomationRunState.running);
    queued == null ? dao.insertRun(run) : dao.updateRun(run);
  }
}

class _NoResumes implements ScheduledResumeFiring {
  final fired = <String>[];
  @override
  Future<void> fire(ScheduledResume resume, {String note = ''}) async =>
      fired.add(resume.id);
}

void main() {
  // A 03:00 cron occurrence, in the machine's own zone.
  final due = DateTime(2026, 9, 25, 3);
  late AppDatabase db;
  late AutomationDao dao;
  late DateTime now;
  late ManualAutomationTimer timer;
  late _RecordingFiring firing;

  var ids = 0;

  AutomationScheduler scheduler() => AutomationScheduler(
    automations: dao,
    resumes: ScheduledResumeDao(db),
    sessionOf: (_) => null,
    firing: firing,
    resumeFiring: _NoResumes(),
    timer: timer,
    now: () => now,
    newId: () => 'id-${++ids}',
  );

  setUp(() {
    db = fixtureDatabase();
    dao = AutomationDao(db);
    timer = ManualAutomationTimer();
    firing = _RecordingFiring(dao, () => now);

    dao.insert(
      fixtureAutomation(
        armedAt: due.subtract(const Duration(hours: 1)).toUtc(),
      ),
    );
  });
  tearDown(() => db.close());

  group('the missed-run rule, applied when the scheduler starts', () {
    test('inside the grace the occurrence fires once', () async {
      now = due.add(const Duration(minutes: 10)).toUtc();
      await scheduler().start();
      expect(firing.fired.single.due, due.toUtc());
      await scheduler().reconcile();
      expect(firing.fired, hasLength(1));
    });

    test('beyond the grace it is a missed row with its reason', () async {
      now = due.add(kMissedFireGrace + const Duration(minutes: 1)).toUtc();
      await scheduler().start();
      expect(firing.fired, isEmpty);
      final missed = dao.runsFor('auto1').single;
      expect(missed.state, AutomationRunState.missed);
      expect(missed.scheduledFor, due.toUtc());
      expect(missed.reason, contains('was not running'));
    });

    test('"skip" never catches up an occurrence it was down for', () async {
      dao.update(
        fixtureAutomation(
          armedAt: due.subtract(const Duration(hours: 1)).toUtc(),
          latePolicy: AutomationLatePolicy.skip,
        ),
      );
      now = due.add(const Duration(minutes: 5)).toUtc();
      await scheduler().start();
      expect(firing.fired, isEmpty);
      expect(dao.runsFor('auto1').single.state, AutomationRunState.missed);
    });

    test('"run" catches up however late', () async {
      dao.update(
        fixtureAutomation(
          armedAt: due.subtract(const Duration(hours: 1)).toUtc(),
          latePolicy: AutomationLatePolicy.run,
        ),
      );
      now = due.add(const Duration(hours: 5)).toUtc();
      await scheduler().start();
      expect(firing.fired.single.due, due.toUtc());
    });
  });

  test(
    'a run another process queued starts once its checkout is free',
    () async {
      now = due.subtract(const Duration(hours: 2)).toUtc();
      dao.insertRun(
        AutomationRun(
          id: 'queued-by-the-app',
          automationId: 'auto1',
          scheduledFor: now,
          firedAt: now,
          state: AutomationRunState.queued,
          reason: 'Because "Work" finishes a turn.',
          eventSessionId: 's1',
        ),
      );
      await scheduler().reconcile();
      expect(firing.fired.single.queuedId, 'queued-by-the-app');
    },
  );

  test('a look that throws is tried again in a minute', () async {
    now = due.subtract(const Duration(minutes: 1)).toUtc();
    await scheduler().start();
    now = due.toUtc();
    firing.failWith = StateError('database is locked');
    await runZonedGuarded(() async {
      timer.fire();
      await pumpEventQueue();
    }, (_, _) {});
    expect(timer.armedFor, const Duration(minutes: 1));
    firing.failWith = null;
    now = now.add(const Duration(minutes: 1));
    timer.fire();
    await pumpEventQueue();
    expect(firing.fired.single.due, due.toUtc());
  });

  test('one paused while another was starting does not fire', () async {
    dao.insert(
      fixtureAutomation(
        id: 'auto2',
        armedAt: due.subtract(const Duration(hours: 1)).toUtc(),
      ).copyWith(repositoryId: 'r2'),
    );
    firing.onFire = () => dao.setEnabled('auto2', enabled: false);
    now = due.toUtc();
    await scheduler().start();
    expect(firing.fired.map((f) => f.id), ['auto1']);
  });

  test('a one-shot that had to queue is over too', () async {
    dao
      ..delete('auto1')
      ..insert(
        fixtureAutomation(
          schedule: AutomationSchedule.once(due.toUtc()),
          armedAt: due.subtract(const Duration(hours: 1)).toUtc(),
        ),
      )
      ..insert(fixtureAutomation(id: 'busy', armedAt: due.toUtc()))
      ..insertRun(
        AutomationRun(
          id: 'busy-run',
          automationId: 'busy',
          scheduledFor: due.toUtc(),
          firedAt: due.toUtc(),
          state: AutomationRunState.running,
          reason: '',
        ),
      );
    now = due.toUtc();
    await scheduler().start();
    expect(dao.runsFor('auto1').single.state, AutomationRunState.queued);
    expect(dao.getById('auto1')!.enabled, isFalse);
  });

  test('a stopped scheduler arms nothing and fires nothing', () async {
    now = due.add(const Duration(minutes: 5)).toUtc();
    final stopped = scheduler()..stop();
    await stopped.reconcile();
    stopped.arm();
    expect(firing.fired, isEmpty);
    expect(timer.isArmed, isFalse);
  });
}
