import 'dart:async';

import 'package:karmashala_host/src/git/shared_reads.dart';
import 'package:test/test.dart';

/// Repeats of one checkout read while it runs: an environment that stopped
/// answering must hold one process, not one per ask.
void main() {
  late SharedReads reads;
  late List<Completer<Object?>> started;

  Future<Object?> ask([String key = 'status']) => reads.run(key, () {
    final read = Completer<Object?>();
    started.add(read);
    return read.future;
  });

  setUp(() {
    reads = SharedReads();
    started = [];
  });

  test('asks made while a read hangs start nothing more', () async {
    for (var i = 0; i < 20; i++) {
      unawaited(ask());
    }
    await pumpEventQueue();
    expect(started, hasLength(1));
  });

  test('asks made during a read share one read that starts after it, so '
      'none is answered with what was there before it asked', () async {
    final first = ask();
    final second = ask();
    final third = ask();
    started[0].complete('before');
    expect(await first, 'before');
    await pumpEventQueue();
    expect(started, hasLength(2));

    started[1].complete('after');
    expect(await second, 'after');
    expect(await third, 'after');
    await pumpEventQueue();
    expect(started, hasLength(2));
  });

  test(
    'a read that fails fails its own askers and lets the next run',
    () async {
      final first = expectLater(ask(), throwsStateError);
      final second = ask();
      started[0].completeError(StateError('timed out'));
      await first;
      await pumpEventQueue();
      started[1].complete('back');
      expect(await second, 'back');
    },
  );

  test('a read that throws before it waits is an answer too', () async {
    await expectLater(
      reads.run('status', () => throw StateError('no such checkout')),
      throwsStateError,
    );
    unawaited(ask());
    expect(started, hasLength(1));
  });

  test('another read is never held up', () async {
    unawaited(ask());
    unawaited(ask('diff'));
    expect(started, hasLength(2));
  });

  test('once settled, an ask reads again', () async {
    final first = ask();
    started[0].complete('one');
    await first;
    await pumpEventQueue();
    final second = ask();
    expect(started, hasLength(2));
    started[1].complete('two');
    expect(await second, 'two');
  });
}
