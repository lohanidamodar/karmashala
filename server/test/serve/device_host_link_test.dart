import 'dart:async';
import 'dart:convert';

import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_host/data.dart';
import 'package:karmashala_host/karmashala_host.dart';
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

  test('the data API refuses the same on its own', () {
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

class _Admin implements ServerAdmin {
  @override
  Future<Map<String, Object?>> call(
    String method,
    Map<String, Object?> arguments,
  ) async => {'name': 'droplet'};
}
