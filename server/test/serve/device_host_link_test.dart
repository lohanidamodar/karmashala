import 'dart:async';
import 'dart:convert';

import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_host/data.dart';
import 'package:karmashala_host/karmashala_host.dart';
import 'package:karmashala_host/src/data/data_streams.dart';
import 'package:karmashala_host/src/data/runs_work.dart';
import 'package:karmashala_remote/remote.dart'
    show AttachTier, Capability, CapabilitySet;
import 'package:karmashala_store/database.dart';
import 'package:test/test.dart';

import '../protocol/host_server_test.dart' show PipeConnection;

/// A link paired with `device_host` alone (docs/design/remote-devices.md):
/// another machine's server using this one's devices. It may say hello and
/// ask `hostDevices.*`, and is refused every other frame and data request in
/// words that say why.
void main() {
  late AppDatabase db;
  late DataService data;
  late HostServer server;
  late _Work work;

  setUp(() {
    db = AppDatabase.memory();
    data = DataService(db);
    work = _Work();
    data.hostDevicesWork = work;
    final registry = SessionRegistry(
      launcher: FakePtyLauncher(),
      backlogCapacityBytes: 4096,
      clock: () => DateTime.utc(2026, 12, 11),
    );
    server = HostServer(
      registry: registry,
      ptyLibrary: 'libc.so.6',
      clock: () => DateTime.utc(2026, 12, 11),
    )..data = data;
    server.admin = _Admin();
  });

  tearDown(() => db.close());

  // Granted every bit it asks for, the tier still takes them away.
  const deviceHost = LinkTrust.remote(
    admin: true,
    sshPrompts: true,
    transcripts: true,
    deviceHost: true,
    deviceId: 'win-box',
    label: 'studio-pc',
  );

  Future<PipeConnection> connect() async {
    final client = PipeConnection('peer');
    unawaited(server.serveConnection(client, trust: deviceHost));
    await client.send(const HelloMessage(requestId: 1, clientId: 'peer'));
    return client;
  }

  Future<Map<String, Object?>> ask(
    PipeConnection client,
    int id,
    DataRequest<Object?> request,
  ) async {
    await client.send(DataRequestMessage(DataEnvelope.request(id, request)));
    for (var i = 0; i < 20; i++) {
      final answers = [
        for (final answer in client.all<DataAnswerMessage>())
          if (DataEnvelope.answerId(answer.envelope) == id) answer.envelope,
      ];
      if (answers.isNotEmpty) {
        return jsonDecode(jsonEncode(answers.single)) as Map<String, Object?>;
      }
      await client.pump();
    }
    fail('no answer to $id');
  }

  test('the trust holds no admin, SSH prompts, transcripts or grants', () {
    expect(deviceHost.admin, isFalse);
    expect(deviceHost.sshPrompts, isFalse);
    expect(deviceHost.transcripts, isFalse);
    expect(deviceHost.may(Capability.approve), isFalse);
  });

  test('a device_host pairing attaches at its own tier', () {
    final grants = CapabilitySet.of([Capability.deviceHost]);
    expect(grants.attachTier, AttachTier.deviceHost);
    expect(grants.attachTier!.servesApp, isFalse);
    expect(
      CapabilitySet.of([
        Capability.deviceHost,
        Capability.desktopClient,
      ]).attachTier,
      AttachTier.desktop,
    );
    expect(
      CapabilitySet.of([
        Capability.deviceHost,
        Capability.phoneClient,
      ]).attachTier,
      AttachTier.phone,
    );
  });

  test('hello is welcomed and hostDevices.list is answered, for the paired '
      'device', () async {
    final client = await connect();
    expect(client.all<WelcomeMessage>(), hasLength(1));
    final json = await ask(client, 7, const HostDevicesList());
    final inventory = DataEnvelope.readAnswer(
      json,
      const HostDevicesList(),
    ).value;
    expect(inventory.host.name, 'mac-mini');
    expect(inventory.listing['devices'], isEmpty);
    expect(work.devices, ['win-box']);

    final call = await ask(
      client,
      8,
      const HostDeviceCall(tool: 'list_devices', arguments: {}),
    );
    expect(
      DataEnvelope.readAnswer(
        call,
        const HostDeviceCall(tool: 'list_devices', arguments: {}),
      ).value,
      {'ran': 'list_devices'},
    );
  });

  test('every other data request is refused in words', () async {
    final client = await connect();
    for (final (id, request) in [
      (2, const NotesList() as DataRequest<Object?>),
      (3, const SessionsList()),
      (4, const DataSubscribe()),
      (5, const DevicePeersList()),
    ]) {
      final json = await ask(client, id, request);
      expect(
        () => DataEnvelope.readAnswer(json, request),
        throwsA(
          isA<DataRefused>()
              .having((r) => r.code, 'code', DataRefusalCode.denied)
              .having(
                (r) => r.message,
                'message',
                'this pairing may only use this machine\'s devices',
              ),
        ),
        reason: request.kind,
      );
    }
    expect(work.devices, isEmpty);
  });

  test('a serverCall, a pane open, a list and an attach are refused in '
      'words', () async {
    final client = await connect();
    await client.send(
      const ServerCallMessage(requestId: 2, method: 'server.info'),
    );
    expect(client.last<ServerResultMessage>().ok, isFalse);
    expect(
      client.last<ServerResultMessage>().message,
      contains('only use this machine\'s devices'),
    );

    await client.send(
      const OpenMessage(
        requestId: 3,
        sessionId: 'x',
        argv: ['sh'],
        environment: {},
        columns: 80,
        rows: 24,
      ),
    );
    expect(client.last<ErrorMessage>().requestId, 3);
    expect(
      client.last<ErrorMessage>().message,
      contains('only use this machine\'s devices'),
    );

    await client.send(const ListMessage(4));
    expect(client.all<SessionsMessage>(), isEmpty);
    expect(client.last<ErrorMessage>().requestId, 4);

    await client.send(
      const AttachMessage(
        requestId: 5,
        sessionId: 'x',
        sinceOffset: 0,
        claimWrite: true,
      ),
    );
    expect(client.last<ErrorMessage>().requestId, 5);
    expect(
      client.last<ErrorMessage>().message,
      contains('only use this machine\'s devices'),
    );
  });

  group('streams', () {
    late _Screens screens;

    setUp(() {
      screens = _Screens();
      data.streamSources
        ..[kDeviceScreenStream] = screens
        ..[kFlutterLogsStream] = _Screens();
    });

    Future<DataStreamItems> opened(
      PipeConnection client,
      int id,
      String source,
      String key,
    ) async {
      await client.send(
        DataStreamOpenMessage(DataStreamEnvelope.open(id, source, key)),
      );
      for (var i = 0; i < 40; i++) {
        for (final message in client.all<DataStreamItemsMessage>()) {
          final batch = DataStreamEnvelope.readItems(message.envelope);
          if (batch != null && batch.streamId == id) return batch;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      fail('nothing on stream $id');
    }

    test(
      'a live screen of this machine\'s own device opens, and closes',
      () async {
        final client = await connect();
        final batch = await opened(client, 4, kDeviceScreenStream, 'emu-1');
        expect(batch.ended, isNull);
        expect(batch.items, [
          {'t': 'format', 'codec': 'h264', 'width': 4, 'height': 8},
        ]);
        expect(screens.keys, ['emu-1']);
        await client.send(DataStreamCloseMessage(DataStreamEnvelope.close(4)));
        await client.pump();
        expect(screens.cancelled, 1);
        expect(client.all<ErrorMessage>(), isEmpty);
      },
    );

    test('any other stream is refused in words', () async {
      final client = await connect();
      final batch = await opened(client, 5, 'terminal.output', 'pane-1');
      expect(batch.ended, kDeviceHostRefusal);
      expect(batch.items, isEmpty);
    });

    test('a run\'s streams need device_runs', () async {
      final client = await connect();
      final logs = await opened(client, 5, kFlutterLogsStream, 'app-1');
      expect(logs.ended, kDeviceRunsRefusal);
      final output = await opened(client, 6, kRunOutputStream, 'hosted-1');
      expect(output.ended, kDeviceRunsRefusal);
      final tunnel = await opened(client, 7, kTunnelBytesStream, 't-own');
      expect(tunnel.ended, kDeviceRunsRefusal);
    });

    test('a device on another machine is refused: nothing chains', () async {
      final client = await connect();
      final batch = await opened(client, 6, kDeviceScreenStream, 'pc/emu-1');
      expect(batch.ended, contains('another machine'));
      expect(screens.keys, isEmpty);
    });
  });

  group('with device_runs beside device_host (P3)', () {
    final runs = LinkTrust.remote(
      admin: false,
      sshPrompts: false,
      transcripts: false,
      deviceHost: true,
      grants: CapabilitySet.of([Capability.deviceHost, Capability.deviceRuns]),
      deviceId: 'win-box',
      label: 'studio-pc',
    );
    late _Runs runWork;

    setUp(() {
      runWork = _Runs();
      data
        ..hostRunsWork = runWork
        ..streamSources[kFlutterLogsStream] = _Screens()
        ..streamSources[kRunOutputStream] = _Screens();
    });

    Future<PipeConnection> connectRuns() async {
      final client = PipeConnection('peer');
      unawaited(server.serveConnection(client, trust: runs));
      await client.send(const HelloMessage(requestId: 1, clientId: 'peer'));
      return client;
    }

    Future<DataStreamItems> opened(
      PipeConnection client,
      int id,
      String source,
      String key,
    ) async {
      await client.send(
        DataStreamOpenMessage(DataStreamEnvelope.open(id, source, key)),
      );
      for (var i = 0; i < 40; i++) {
        for (final message in client.all<DataStreamItemsMessage>()) {
          final batch = DataStreamEnvelope.readItems(message.envelope);
          if (batch != null && batch.streamId == id) return batch;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      fail('nothing on stream $id');
    }

    test('the trust holds device_runs; device_host alone does not', () {
      expect(runs.deviceRuns, isTrue);
      expect(deviceHost.deviceRuns, isFalse);
    });

    test('device_host alone: hostRuns.* is refused in words', () async {
      data.hostRunsWork = runWork;
      final client = await connect();
      const request = HostRunsCall(tool: 'flutter_apps', arguments: {});
      final json = await ask(client, 3, request);
      expect(
        () => DataEnvelope.readAnswer(json, request),
        throwsA(
          isA<DataRefused>().having(
            (r) => r.message,
            'message',
            'this pairing may not run apps on this machine; pair with '
                '--grants device_host,device_runs',
          ),
        ),
      );
      expect(runWork.devices, isEmpty);
    });

    test('hostRuns.* is answered for the paired device; everything else '
        'stays refused', () async {
      final client = await connectRuns();
      const request = HostRunsCall(tool: 'flutter_apps', arguments: {});
      final json = await ask(client, 3, request);
      expect(DataEnvelope.readAnswer(json, request).value, {'ran': true});
      expect(runWork.devices, ['win-box']);

      final notes = await ask(client, 4, const NotesList());
      expect(
        () => DataEnvelope.readAnswer(notes, const NotesList()),
        throwsA(
          isA<DataRefused>().having(
            (r) => r.message,
            'message',
            kDeviceHostRefusal,
          ),
        ),
      );
    });

    test('its own run\'s output and app\'s console open; another\'s, or a '
        'prefixed key, are refused', () async {
      final client = await connectRuns();
      final own = await opened(client, 5, kRunOutputStream, 'hosted-1');
      expect(own.ended, isNull);
      final logs = await opened(
        client,
        6,
        kFlutterLogsStream,
        '127.0.0.1:5/a=',
      );
      expect(logs.ended, isNull);
      final other = await opened(client, 7, kRunOutputStream, 'hosted-2');
      expect(other.ended, contains('no run "hosted-2"'));
      final prefixed = await opened(
        client,
        8,
        kRunOutputStream,
        'mac/hosted-1',
      );
      expect(prefixed.ended, contains('another machine'));
      final strange = await opened(
        client,
        9,
        kFlutterLogsStream,
        'mac/127.0.0.1:5/a=',
      );
      expect(strange.ended, contains('not an app'));
    });

    test('its own tunnel\'s bytes open; another\'s are refused', () async {
      data.streamSources[kTunnelBytesStream] = _Screens();
      final client = await connectRuns();
      final own = await opened(client, 5, kTunnelBytesStream, 't-own');
      expect(own.ended, isNull);
      final other = await opened(client, 6, kTunnelBytesStream, 't-other');
      expect(other.ended, contains('no tunnel "t-other"'));
    });
  });

  test('pair --grants runs is device_host and device_runs', () {
    final grants = parseCapabilities('runs');
    expect(grants.has(Capability.deviceHost), isTrue);
    expect(grants.has(Capability.deviceRuns), isTrue);
    expect(grants.attachTier, AttachTier.deviceHost);
    expect(parseCapabilities('device_host,device_runs').bits, grants.bits);
    expect(CapabilitySet.all.has(Capability.deviceRuns), isFalse);
  });

  test('the data API refuses the same on its own', () {
    expect(
      deviceHostRefusal(
        const HostRunsCall(tool: 'flutter_apps', arguments: {}),
      ),
      kDeviceRunsRefusal,
    );
    expect(
      deviceHostRefusal(
        const HostRunsCall(tool: 'flutter_apps', arguments: {}),
        runs: true,
      ),
      isNull,
    );
    expect(
      deviceHostRefusal(const NotesList(), runs: true),
      kDeviceHostRefusal,
    );
    expect(deviceHostRefusal(const NotesList()), kDeviceHostRefusal);
    expect(deviceHostRefusal(const HostDevicesList()), isNull);
    expect(
      deviceHostRefusal(
        const HostDeviceCall(tool: 'device_tap', arguments: {}),
      ),
      isNull,
    );
  });
}

class _Work implements HostDevicesWork {
  final devices = <String?>[];

  @override
  Future<Object?> handle(
    HostDevicesRequest<Object?> request, {
    String? device,
  }) async {
    devices.add(device);
    return switch (request) {
      HostDevicesList() => const HostDeviceInventory(
        host: HostMachine(
          name: 'mac-mini',
          os: 'macos',
          version: '1.34.28',
          protocol: 31,
        ),
        listing: {'devices': [], 'avds': [], 'simulators': []},
      ),
      HostDeviceCall(:final tool) => {'ran': tool},
      HostDeviceTouch() => const DataAck(),
    };
  }
}

class _Runs implements HostRunsWork, HostRunFollowing {
  final devices = <String?>[];

  @override
  Future<Object?> handle(
    HostRunsRequest<Object?> request, {
    String? device,
  }) async {
    devices.add(device);
    return {'ran': true};
  }

  @override
  String? followRefusal(String device, String source, String key) =>
      device == 'win-box' &&
          (key == 'hosted-1' || key == '127.0.0.1:5/a=' || key == 't-own')
      ? null
      : source == kTunnelBytesStream
      ? 'no tunnel "$key" is yours'
      : source == kRunOutputStream
      ? 'no run "$key" was started on this machine by yours'
      : '"$key" is not an app this machine runs for yours';
}

/// A stream source that starts each key with one format item and keeps it
/// open until closed.
class _Screens implements DataStreamSource {
  final keys = <String>[];
  var cancelled = 0;

  @override
  DataStreamFeed open(String key) {
    keys.add(key);
    final live = StreamController<Object?>(onCancel: () => cancelled++);
    return DataStreamFeed(const [
      {'t': 'format', 'codec': 'h264', 'width': 4, 'height': 8},
    ], live.stream);
  }
}

class _Admin implements ServerAdmin {
  @override
  Future<Map<String, Object?>> call(
    String method,
    Map<String, Object?> arguments,
  ) async => {'name': 'droplet'};
}
