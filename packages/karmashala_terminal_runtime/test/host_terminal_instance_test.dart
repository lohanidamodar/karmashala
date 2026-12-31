import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala_host_protocol/host_access.dart';
import 'package:karmashala_host_protocol/protocol.dart';
import 'package:karmashala_terminal_core/pane_lifecycle.dart';
import 'package:karmashala_terminal_runtime/host_link.dart';
import 'package:karmashala_terminal_runtime/instances.dart';

import 'host_pane_link_test.dart' show ScriptedChannel, ascii, attachedWith;

/// A machine whose host answers every link the same way.
class _Access implements HostSessionAccess {
  final channels = <ScriptedChannel>[];
  Object? deploymentError;

  /// What an attach is answered with; null leaves it waiting.
  HostMessage? Function(AttachMessage) onAttach = (request) =>
      attachedWith(requestId: request.requestId);

  @override
  String get address => 'fake.example';

  @override
  Stream<void> get reconnected => const Stream.empty();

  @override
  Future<HostDeployment> deployment() async {
    final error = deploymentError;
    if (error != null) throw error;
    return ready;
  }

  final ready = HostDeployment(
    status: HostDeploymentStatus.ready,
    observedAt: DateTime.utc(2026),
    reason: 'answering',
  );

  @override
  Future<RemoteChannel> exec(String command) async {
    final channel = ScriptedChannel();
    channel.answer = (request) => switch (request) {
      HelloMessage(:final requestId) => WelcomeMessage(
        requestId: requestId,
        protocolVersion: kProtocolVersion,
        hostVersion: '0.1.0',
        operatingSystem: 'linux',
        architecture: 'x64',
        ptyLibrary: 'libc.so.6',
        pid: 7,
        startedAt: DateTime.utc(2026),
        observedAt: DateTime.utc(2026),
      ),
      AttachMessage() => onAttach(request),
      _ => null,
    };
    channels.add(channel);
    return channel;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Access access;
  setUp(() {
    access = _Access();
    addTearDown(() => SharedHostLinks.drop(access));
  });

  HostTerminalInstance paneOn() {
    final pane = HostTerminalInstance(
      id: 'p1',
      title: 'Local',
      profileId: 'sh',
      access: access,
      sessionId: 'karmashala_h1_p1',
      redialDelays: const [],
    );
    addTearDown(pane.dispose);
    return pane;
  }

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 80));

  test('a pane closed while attaching lets go of what it is given', () async {
    AttachMessage? asked;
    access.onAttach = (request) {
      asked = request;
      return null;
    };
    final errors = <Object>[];
    await runZonedGuarded(() async {
      final pane = paneOn();
      await settle();
      expect(asked, isNotNull);
      pane.dispose();
      access.channels.single.push(attachedWith(requestId: asked!.requestId));
      await settle();
    }, (error, _) => errors.add(error));

    expect(errors, isEmpty);
    expect(access.channels.single.only<DetachMessage>().sessionRef, 4);
  });

  test(
    'a reading that throws while reconnecting is not the end of it',
    () async {
      final errors = <Object>[];
      await runZonedGuarded(() async {
        final pane = paneOn();
        await settle();
        await access.channels.single.drop();
        await settle();

        access.deploymentError = StateError('no answer');
        await SharedHostLinks.linkTo(access, deployment: access.ready);
        await settle();
        access.deploymentError = null;
        await access.channels.last.drop();
        await settle();
        await SharedHostLinks.linkTo(access, deployment: access.ready);
        await settle();

        expect(access.channels.last.all<AttachMessage>(), hasLength(1));
        expect(pane.liveness.value, PaneLiveness.live);
      }, (error, _) => errors.add(error));
      expect(errors, isEmpty);
    },
  );
}
