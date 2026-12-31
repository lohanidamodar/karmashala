import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:karmashala_core/util.dart';
import 'package:karmashala_ssh/connection.dart';
import 'package:karmashala_ssh_host/host.dart';
import 'package:test/test.dart';

class _Session implements SSHSession {
  _Session(this._out);

  final List<int> _out;

  @override
  Stream<Uint8List> get stdout => Stream.value(Uint8List.fromList(_out));

  @override
  Stream<Uint8List> get stderr => const Stream.empty();

  /// Ends well after its output was read, as a slow command does.
  @override
  Future<void> get done =>
      Future<void>.delayed(const Duration(milliseconds: 20));

  @override
  int? get exitCode => 0;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Client implements SSHClient {
  _Client(this._out);

  final List<int> _out;

  @override
  Object? noSuchMethod(Invocation invocation) =>
      invocation.memberName == #execute
      ? Future<SSHSession>.value(_Session(_out))
      : super.noSuchMethod(invocation);
}

class _Connection extends SshConnection {
  _Connection(this._out)
    : super(
        host: _host,
        verifier: SshHostKeyVerifier(
          knownHosts: _NoKeys(),
          host: _host.host,
          port: _host.port,
          clock: const SystemClock(),
        ),
      );

  final List<int> _out;

  @override
  Future<SSHClient> client() async => _Client(_out);
}

class _NoKeys implements KnownHostStore {
  @override
  KnownHostKey? find(String host, int port) => null;

  @override
  bool trust(KnownHostKey key) => false;
}

final _host = SshHost(
  id: 'h1',
  name: 'box',
  host: '127.0.0.1',
  port: 1,
  username: 'dev',
  authMethod: SshAuthMethod.password,
  createdAt: DateTime.utc(2026),
);

void main() {
  test('one byte that is not UTF-8 does not lose the answer', () async {
    final target = SshHostDeployTarget(
      _Connection([...'caf'.codeUnits, 0xe9, ...'\nok\n'.codeUnits]),
    );
    final result = await target.run('cat banner');
    expect(result.ok, isTrue);
    expect(result.stdout, endsWith('\nok\n'));
  });
}
