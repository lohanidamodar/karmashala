import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:karmashala_host/karmashala_host.dart';
import 'package:test/test.dart';

/// The record beside the ring, on a real filesystem. Everything is counted —
/// bytes, offsets, records surviving the bound — and nothing waits.
void main() {
  late Directory root;
  setUp(() => root = Directory.systemTemp.createTempSync('karmashala-store'));
  tearDown(() {
    try {
      root.deleteSync(recursive: true);
    } on FileSystemException {
      // A handle can still be held on Windows; nothing here depends on it.
    }
  });

  SessionStore storeOf({
    int capacityBytes = 4096,
    int keepEndedSessions = 16,
    String owner = _owner,
  }) => SessionStore(
    Directory('${root.path}/sessions'),
    owner: owner,
    capacityBytes: capacityBytes,
    keepEndedSessions: keepEndedSessions,
  )..ensureDirectory();

  const request = PtySpawnRequest(
    argv: ['cmd.exe', '/k'],
    workingDirectory: r'C:\work',
    environment: {'TERM': 'xterm-256color'},
    columns: 100,
    rows: 30,
  );
  final startedAt = DateTime.utc(2026, 9, 9, 12);

  test('a record that cannot be opened is a no-op, never a throw', () {
    // A file where the sessions directory should be: every create under it fails.
    File('${root.path}/blocked').writeAsStringSync('');
    final store = SessionStore(
      Directory('${root.path}/blocked'),
      owner: _owner,
    );

    final record = store.open('pane-a', request, startedAt);
    expect(record.isRecording, isFalse);
    record
      ..record(_bytes('lost'))
      ..ended(SessionExited(0, startedAt))
      ..close();
    expect(store.restore(), isEmpty);
  });

  test('a vault value is never written to the record, its name only '
      'withheld', () {
    final store = storeOf();
    store
        .open(
          'pane-v',
          const PtySpawnRequest(
            argv: ['/bin/sh'],
            environment: {'TERM': 'xterm-256color', 'API_TOKEN': 's3cret'},
            unrecorded: {'API_TOKEN'},
          ),
          startedAt,
        )
        .close();
    final metas = Directory('${root.path}/sessions')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('meta.json'))
        .toList();
    expect(metas, hasLength(1));
    expect(metas.single.readAsStringSync(), isNot(contains('s3cret')));
    expect(
      storeOf().restore().single.request.environment,
      {'TERM': 'xterm-256color'},
    );
  });

  test('a session that ended is answered for exactly, code and all', () {
    final store = storeOf();
    store.open('pane-a', request, startedAt)
      ..record(_bytes('hello '))
      ..record(_bytes('world'))
      ..ended(SessionExited(7, DateTime.utc(2026, 9, 9, 12, 5)))
      ..close();

    final restored = storeOf().restore();
    expect(restored, hasLength(1));
    final session = restored.single;
    expect(session.id, 'pane-a');
    expect(session.request.argv, ['cmd.exe', '/k']);
    expect(session.request.workingDirectory, r'C:\work');
    expect(session.request.environment, {'TERM': 'xterm-256color'});
    expect(session.request.columns, 100);
    expect(session.startedAt, startedAt);
    expect(session.wasRunning, isFalse);
    expect(session.lifecycle, isA<SessionExited>());
    expect(session.lifecycle.exitCode, 7);
    expect(session.backlog.totalBytes, 11);
    expect(_text(session.backlog.since(0)), 'hello world');
    expect(_text(session.backlog.since(6)), 'world');
  });

  test(
    'a session that was running is lost, and the record says so in words',
    () {
      final store = storeOf();
      // No `ended`: this is a host that stopped while the session was alive.
      store.open('pane-b', request, startedAt)
        ..record(_bytes('half a build'))
        ..close();

      final session = storeOf().restore().single;
      expect(session.wasRunning, isTrue);
      // Never a zero: the process did not exit, it died with the host.
      expect(session.lifecycle, isA<SessionEndedWithoutCode>());
      expect(session.lifecycle.exitCode, isNull);
      expect(
        (session.lifecycle as SessionEndedWithoutCode).reason,
        SessionEndedWithoutCode.hostStoppedWhileRunning,
      );
      expect(_text(session.backlog.since(0)), 'half a build');
    },
  );

  test(
    'the loss is written back, so every later restart reports the same end',
    () {
      storeOf().open('pane-b', request, startedAt)
        ..record(_bytes('half a build'))
        ..close();

      final first = storeOf().restore().single;
      final record = Directory(
        '${root.path}/sessions',
      ).listSync().whereType<Directory>().single;
      final meta =
          jsonDecode(File('${record.path}/meta.json').readAsStringSync())
              as Map<String, dynamic>;
      expect(meta['state'], 'ended');
      expect(meta['exitCode'], isNull);
      expect(meta['reason'], SessionEndedWithoutCode.hostStoppedWhileRunning);
      expect(meta['endedAt'], isA<int>());

      final second = storeOf().restore().single;
      expect(second.lifecycle.endedAt, first.lifecycle.endedAt);
      expect(second.lifecycle.exitCode, isNull);
      expect(
        second.wasRunning,
        isTrue,
        reason: 'still a session that was lost',
      );
      expect(_text(second.backlog.since(0)), 'half a build');
    },
  );

  test('a record ended in its own words reads as it was written', () {
    final dir = Directory('${root.path}/sessions/old')
      ..createSync(recursive: true);
    File('${dir.path}/meta.json').writeAsStringSync(
      jsonEncode({
        'version': 2,
        'store': _owner,
        'id': 'old',
        'argv': ['/bin/sh'],
        'workingDirectory': null,
        'environment': <String, String>{},
        'columns': 80,
        'rows': 24,
        'startedAt': startedAt.microsecondsSinceEpoch,
        'firstOffset': 0,
        'state': 'ended',
        'exitCode': null,
        'reason':
            'the host that owned this session stopped while it was '
            'running, so the process did not survive',
        'endedAt': startedAt.microsecondsSinceEpoch,
      }),
    );
    final session = storeOf().restore().single;
    expect(session.lifecycle.exitCode, isNull);
    expect(session.lifecycle.endedAt, startedAt);
    expect(
      (session.lifecycle as SessionEndedWithoutCode).reason,
      contains('did not survive'),
    );
  });

  test(
    'the record is bounded the way the ring is, and says what it dropped',
    () async {
      final store = storeOf(capacityBytes: 1024);
      final record = store.open('pane-c', request, startedAt);
      // Past the rotation point twice over, in chunks the rotation has to survive.
      for (var i = 0; i < 40; i++) {
        record.record(Uint8List.fromList(List.filled(100, 0x41 + (i % 26))));
        await record.rotating;
      }
      record
        ..ended(SessionExited(0, DateTime.utc(2026, 9, 9, 13)))
        ..close();

      final onDisk = File(
        '${store.directory.path}/${_only(store.directory)}/out.bin',
      ).lengthSync();
      expect(
        onDisk,
        lessThanOrEqualTo(store.rotateAboveBytes),
        reason: 'a session costs no more on disk than it does in the ring',
      );

      final session = storeOf(capacityBytes: 1024).restore().single;
      expect(
        session.backlog.totalBytes,
        4000,
        reason: 'the absolute count is what it always was',
      );
      expect(session.backlog.heldBytes, lessThanOrEqualTo(1024));
      expect(
        session.backlog.firstAvailableOffset,
        4000 - session.backlog.heldBytes,
      );

      // A client from before the rotation is told how much it lost.
      final slice = session.backlog.since(0);
      expect(slice.droppedBytes, session.backlog.firstAvailableOffset);
      expect(slice.offset, session.backlog.firstAvailableOffset);

      // And the tail really is the tail: the last chunk written is the last read.
      expect(_text(session.backlog.since(3990)), List.filled(10, 'N').join());
    },
  );

  test('a rewrite never runs in the turn that recorded the output', () async {
    // That turn relays every other terminal too.
    final store = storeOf(capacityBytes: 1024);
    final record = store.open('pane-r', request, startedAt);
    addTearDown(record.close);
    final out = File(
      '${store.directory.path}/${_only(store.directory)}/out.bin',
    );

    record.record(Uint8List.fromList(List.filled(1300, 0x41)));
    expect(out.lengthSync(), 1300, reason: 'nothing rewritten yet');
    // What arrives while the copy runs belongs in the new file, in order.
    record.record(_bytes('during'));
    await record.rotating;
    record.record(_bytes(' after'));

    expect(out.lengthSync(), 1024 + 'during after'.length);
    final restored = storeOf(capacityBytes: 1024).restore().single;
    expect(restored.backlog.totalBytes, 1300 + 'during after'.length);
    expect(_text(restored.backlog.since(1298)), 'AAduring after');
    expect(File('${out.parent.path}/out.bin.new').existsSync(), isFalse);
  });

  test('a session that ends during a rewrite keeps every byte', () async {
    final store = storeOf(capacityBytes: 1024);
    final record = store.open('pane-e', request, startedAt)
      ..record(Uint8List.fromList(List.filled(1300, 0x41)));
    final rewrite = record.rotating;
    record
      ..record(_bytes('last'))
      ..ended(SessionExited(3, DateTime.utc(2026, 9, 9, 13)))
      ..close();
    await rewrite;

    final restored = storeOf(capacityBytes: 1024).restore().single;
    expect(restored.lifecycle.exitCode, 3);
    expect(restored.backlog.totalBytes, 1304);
    expect(_text(restored.backlog.since(1300)), 'last');
  });

  test('a record forgotten during a rewrite leaves nothing behind', () async {
    final store = storeOf(capacityBytes: 1024);
    final record = store.open('pane-f', request, startedAt)
      ..record(Uint8List.fromList(List.filled(1300, 0x41)));
    final rewrite = record.rotating;
    // The rewrite has its files open by now, which Windows will not delete.
    await Future<void>.delayed(Duration.zero);
    record.close();
    store.forget('pane-f');
    await rewrite;
    expect(store.directory.listSync(), isEmpty);
  });

  test('a record that was forgotten is gone', () {
    final store = storeOf();
    store.open('pane-d', request, startedAt)
      ..record(_bytes('x'))
      ..close();
    expect(storeOf().restore(), hasLength(1));
    store.forget('pane-d');
    expect(storeOf().restore(), isEmpty);
  });

  test(
    'only the newest ended records are kept; running ones are never pruned',
    () {
      final store = storeOf(keepEndedSessions: 2);
      for (var i = 0; i < 4; i++) {
        store.open('ended-$i', request, startedAt)
          ..record(_bytes('$i'))
          ..ended(SessionExited(i, DateTime.utc(2026, 9, 9, 12, i)))
          ..close();
      }
      // Opened and left running: the host's job is to hold it.
      store.open('alive', request, startedAt).record(_bytes('still going'));

      final ids = storeOf(
        keepEndedSessions: 2,
      ).restore().map((s) => s.id).toSet();
      expect(ids, contains('alive'));
      expect(ids, containsAll(['ended-2', 'ended-3']));
      expect(ids, isNot(contains('ended-0')));
      expect(ids, isNot(contains('ended-1')));
    },
  );

  test('a half-written record costs its own session and no other', () {
    final store = storeOf();
    store.open('good', request, startedAt)
      ..record(_bytes('kept'))
      ..ended(SessionExited(0, DateTime.utc(2026, 9, 9, 12, 1)))
      ..close();
    store.open('torn', request, startedAt)
      ..record(_bytes('lost'))
      ..close();
    // A power cut during the metadata write is what this looks like.
    final torn = Directory('${store.directory.path}/torn-${_hashOf('torn')}');
    File('${torn.path}/meta.json').writeAsStringSync('{"version":1,"id":"to');

    final restored = storeOf().restore();
    expect(restored.map((s) => s.id), ['good']);
  });

  test('two ids that sanitise the same way do not share a record', () {
    final store = storeOf();
    store.open('pane/one', request, startedAt)
      ..record(_bytes('first'))
      ..close();
    store.open(r'pane\one', request, startedAt)
      ..record(_bytes('second'))
      ..close();

    final restored = storeOf().restore();
    expect(restored.map((s) => s.id).toSet(), {'pane/one', r'pane\one'});
  });

  group('records belong to one server', () {
    test('a server restores its own records and never another\'s', () {
      storeOf(owner: '/home/me/.karmashala').open('desktop', request, startedAt)
        ..record(_bytes('the app host'))
        ..ended(SessionExited(0, DateTime.utc(2026, 9, 9, 12, 1)))
        ..close();
      storeOf().open('mine', request, startedAt)
        ..record(_bytes('this server'))
        ..ended(SessionExited(0, DateTime.utc(2026, 9, 9, 12, 2)))
        ..close();

      expect(storeOf().restore().map((s) => s.id), ['mine']);
      expect(
        storeOf(owner: '/home/me/.karmashala').restore().map((s) => s.id),
        ['desktop'],
      );
    });

    test('another server\'s running record is not marked lost by this one', () {
      storeOf(
        owner: '/home/me/.karmashala',
      ).open('theirs', request, startedAt).record(_bytes('still going'));

      expect(storeOf().restore(), isEmpty);
      final dir = Directory(
        '${root.path}/sessions/theirs-${_hashOf('theirs')}',
      );
      final meta =
          jsonDecode(File('${dir.path}/meta.json').readAsStringSync())
              as Map<String, dynamic>;
      expect(meta['state'], 'running');
      expect(meta['store'], '/home/me/.karmashala');
    });

    test('a record that names no server is nobody\'s here', () {
      final dir = Directory('${root.path}/sessions/unowned')
        ..createSync(recursive: true);
      File('${dir.path}/meta.json').writeAsStringSync(
        jsonEncode({
          'version': 1,
          'id': 'unowned',
          'argv': ['/bin/sh'],
          'workingDirectory': null,
          'environment': <String, String>{},
          'columns': 80,
          'rows': 24,
          'startedAt': startedAt.microsecondsSinceEpoch,
          'firstOffset': 0,
          'state': 'exited',
          'exitCode': 0,
          'reason': null,
          'endedAt': startedAt.microsecondsSinceEpoch,
        }),
      );
      expect(storeOf().restore(), isEmpty);
    });

    test('pruning counts and deletes only this server\'s ended records', () {
      final theirs = storeOf(owner: '/home/me/.karmashala');
      for (var i = 0; i < 3; i++) {
        theirs.open('theirs-$i', request, startedAt)
          ..ended(SessionExited(0, DateTime.utc(2026, 9, 9, 11, i)))
          ..close();
      }
      final mine = storeOf(keepEndedSessions: 1);
      for (var i = 0; i < 3; i++) {
        mine.open('mine-$i', request, startedAt)
          ..ended(SessionExited(0, DateTime.utc(2026, 9, 9, 12, i)))
          ..close();
      }

      expect(storeOf().restore().map((s) => s.id), ['mine-2']);
      expect(
        storeOf(
          owner: '/home/me/.karmashala',
        ).restore().map((s) => s.id).toSet(),
        {'theirs-0', 'theirs-1', 'theirs-2'},
      );
    });

    test('a server names its data directory the same way however it is '
        'spelled', () {
      final data = Directory('${root.path}/data')..createSync();
      final link = Link('${root.path}/linked')..createSync(data.path);
      expect(storeOwnerOf(link.path), storeOwnerOf(data.path));
      expect(storeOwnerOf('${data.path}/'), storeOwnerOf(data.path));
    }, skip: Platform.isWindows ? 'a link needs privileges there' : null);
  });
}

const _owner = '/data/this-server';

Uint8List _bytes(String s) => Uint8List.fromList(utf8.encode(s));
String _text(BacklogSlice slice) =>
    utf8.decode(slice.bytes, allowMalformed: true);

String _only(Directory directory) => directory
    .listSync()
    .whereType<Directory>()
    .single
    .uri
    .pathSegments
    .where((s) => s.isNotEmpty)
    .last;

/// The same FNV-1a the store names directories with, so a test can reach one
/// without the store exposing its naming.
String _hashOf(String id) {
  var hash = 0x811c9dc5;
  for (final unit in id.codeUnits) {
    hash = ((hash ^ unit) * 0x01000193) & 0xFFFFFFFF;
  }
  return hash.toRadixString(16).padLeft(8, '0');
}
