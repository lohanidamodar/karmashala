/// Which SFTP channel a browser uses, and what a failed call is said to be —
/// against a fake session, since neither needs a server.
library;

import 'dart:async';

import 'package:agent_cli/process.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:karmashala_ssh/connection.dart';
import 'package:karmashala_ssh/files.dart';
import 'package:test/test.dart';

import 'support.dart';

class _FakeSftp implements SftpClient {
  /// Thrown by every call once set.
  Object? failure;
  var closed = false;
  SftpFileOpenMode? openedWith;

  @override
  Future<String> absolute(String path) async {
    if (failure case final failure?) throw failure;
    return '/home/dev';
  }

  @override
  Future<List<SftpName>> listdir(String path) async {
    if (failure case final failure?) throw failure;
    return const [];
  }

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async =>
      throw failure ?? SftpStatusError(SftpStatusCode.noSuchFile, 'no');

  @override
  Future<SftpFile> open(
    String path, {
    SftpFileOpenMode mode = SftpFileOpenMode.read,
  }) async {
    openedWith = mode;
    throw SftpStatusError(SftpStatusCode.failure, 'exists');
  }

  @override
  Future<void> close() async => closed = true;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSession implements SSHClient {
  final opened = <_FakeSftp>[];

  @override
  Future<SftpClient> sftp() async {
    await Future<void>.delayed(Duration.zero);
    final channel = _FakeSftp();
    opened.add(channel);
    return channel;
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeConnection extends SshConnection {
  _FakeConnection()
    : super(
        host: _host,
        verifier: SshHostKeyVerifier(
          knownHosts: MemoryKnownHosts(),
          host: _host.host,
          port: _host.port,
          clock: FixedClock(testTime),
        ),
      );

  var session = _FakeSession();

  @override
  bool get isConnected => true;

  @override
  Future<SSHClient> client() async => session;
}

final _host = SshHost(
  id: 'h1',
  name: 'box',
  host: '127.0.0.1',
  port: 1,
  username: 'dev',
  authMethod: SshAuthMethod.password,
  createdAt: testTime,
);

EnvironmentPath _at(String path) =>
    EnvironmentPath(environmentId: 'ssh:h1', path: path);

void main() {
  late _FakeConnection connection;
  late RemoteFileBrowser browser;

  setUp(() {
    connection = _FakeConnection();
    browser = RemoteFileBrowser(
      connection: connection,
      environmentId: 'ssh:h1',
    );
  });

  test('a session replaced by a reconnect takes its channel with it', () async {
    await browser.home();
    final old = connection.session;
    old.opened.single.failure = SftpAbortError('SFTP channel closed');
    // Something else on the pooled connection reconnected it first.
    connection.session = _FakeSession();

    expect((await browser.home()).path, '/home/dev');
    expect(connection.session.opened, hasLength(1));
  });

  test('calls made together share one channel', () async {
    await Future.wait([browser.home(), browser.home(), browser.home()]);

    expect(connection.session.opened, hasLength(1));
    await browser.close();
    expect(connection.session.opened.single.closed, isTrue);
  });

  test(
    'a channel that ended alone is unreachable once, then reopened',
    () async {
      await browser.home();
      connection.session.opened.single.failure = SftpAbortError('closed');

      await expectLater(
        browser.list(_at('/srv')),
        throwsA(isA<RemoteUnreachableException>()),
      );
      expect(await browser.list(_at('/srv')), isEmpty);
      expect(connection.session.opened, hasLength(2));
    },
  );

  test(
    'only a missing file is nothing there; a refusal is a refusal',
    () async {
      expect(await browser.kindOf(_at('/srv/gone')), isNull);

      connection.session.opened.single.failure = SftpStatusError(
        SftpStatusCode.permissionDenied,
        'denied',
      );
      await expectLater(
        browser.kindOf(_at('/root/secret')),
        throwsA(isA<RemoteBrowseException>()),
      );
    },
  );

  test('a new file is opened exclusively, so one that appeared meanwhile is '
      'not taken for it', () async {
    await expectLater(
      browser.makeFile(_at('/srv/new')),
      throwsA(isA<RemoteBrowseException>()),
    );
    expect(
      connection.session.opened.single.openedWith!.flag &
          SftpFileOpenMode.exclusive.flag,
      isNot(0),
    );
  });
}
