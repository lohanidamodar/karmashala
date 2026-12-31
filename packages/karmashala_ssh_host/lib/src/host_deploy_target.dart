import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:karmashala_host_protocol/host_access.dart';

import 'package:dartssh2/dartssh2.dart';

import 'package:karmashala_ssh/connection.dart';

/// The three things deploying a host needs from a machine. A narrow interface
/// on purpose: the deployer's logic is then testable against a fake.
abstract class HostDeployTarget {
  String get address;

  Future<RemoteRun> run(String command);

  /// Writes a file and makes it executable. Overwrites.
  Future<void> upload(String remotePath, Uint8List bytes);

  Future<RemoteChannel> exec(String command);
}

/// [command] for `sh -c`, whatever the account's login shell. Everything this
/// package sends is POSIX sh (`remote_scripts_syntax_test` parses it with a
/// real `sh`), but sshd hands it to the login shell, and zsh stops a glob
/// that matches nothing ("no matches found") before the script says a word —
/// the install listing on a fresh zsh account. Quoted whole, so the login
/// shell only starts `sh`.
String posixShellCommand(String command) =>
    "sh -c '${command.replaceAll("'", r"'\''")}'";

/// A box prints what it likes — a banner, a log's last line — and one byte
/// that is not UTF-8 must not lose the rest of the answer.
const _lenientUtf8 = Utf8Decoder(allowMalformed: true);

/// [HostDeployTarget] over the app's [SshConnection]. **Untested**: it needs a
/// real sshd, and the stand-in WSL distribution does not run one.
class SshHostDeployTarget implements HostDeployTarget {
  SshHostDeployTarget(this._connection);

  final SshConnection _connection;

  @override
  String get address => _connection.host.address;

  @override
  Future<RemoteRun> run(String command) => _connection.runOnChannel((
    client,
  ) async {
    final session = await client.execute(posixShellCommand(command));
    final out = StringBuffer();
    final err = StringBuffer();
    final collecting = Future.wait([
      session.stdout
          .cast<List<int>>()
          .transform(_lenientUtf8)
          .forEach(out.write),
      session.stderr
          .cast<List<int>>()
          .transform(_lenientUtf8)
          .forEach(err.write),
    ]);
    await session.done;
    await collecting;
    // A session that ends with no status is a lost link, never a success.
    return RemoteRun(session.exitCode ?? 255, out.toString(), err.toString());
  });

  @override
  Future<void> upload(String remotePath, Uint8List bytes) =>
      _connection.runOnChannel((client) async {
        final sftp = await client.sftp();
        try {
          final file = await sftp.open(
            remotePath,
            mode:
                SftpFileOpenMode.create |
                SftpFileOpenMode.write |
                SftpFileOpenMode.truncate,
          );
          try {
            await file.write(Stream.value(bytes));
          } finally {
            await file.close();
          }
          // 0o755. Written after the bytes so a half-uploaded binary is never
          // executable, which is the shape a killed upload takes.
          await sftp.setStat(
            remotePath,
            SftpFileAttrs(
              mode: SftpFileMode(
                userRead: true,
                userWrite: true,
                userExecute: true,
                groupRead: true,
                groupExecute: true,
                otherRead: true,
                otherExecute: true,
              ),
            ),
          );
        } finally {
          unawaited(sftp.close());
        }
      });

  /// Not run through [SshConnection.runOnChannel]: this channel lives as long
  /// as its pane, and queuing it behind the command slots would deadlock them.
  @override
  Future<RemoteChannel> exec(String command) async {
    final client = await _connection.client();
    return _SshRemoteChannel(await client.execute(command));
  }
}

class _SshRemoteChannel implements RemoteChannel {
  _SshRemoteChannel(this._session);

  final SSHSession _session;

  @override
  Stream<Uint8List> get stdout => _session.stdout;

  @override
  Stream<Uint8List> get stderr => _session.stderr;

  @override
  void add(Uint8List bytes) => _session.write(bytes);

  @override
  Future<int> get exitCode async {
    await _session.done;
    return _session.exitCode ?? 255;
  }

  @override
  Future<void> close() async {
    _session.close();
    await _session.done;
  }
}
