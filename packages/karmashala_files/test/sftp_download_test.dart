import 'dart:async';
import 'dart:io';

import 'package:agent_cli/process.dart';
import 'package:karmashala_files/karmashala_files.dart';
import 'package:karmashala_ssh/files.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/temp_directory.dart';

/// A host that sends a file's bytes slowly, as a real one does.
class _SlowBrowser implements RemoteFileBrowser {
  @override
  String get environmentId => 'ssh:box';

  @override
  Future<void> readInto(
    EnvironmentPath path,
    Sink<List<int>> sink, {
    void Function(int bytes)? onProgress,
  }) async {
    sink.add([1]);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    sink.add([2]);
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('a download this machine cannot write is a readable reason, and '
      'nothing escapes while the host is still sending', () async {
    final tmp = Directory.systemTemp.createTempSync('ks-download-');
    addTearDown(() => removeTempDirectory(tmp));
    final space = SftpFileSpace(files: _SlowBrowser(), label: 'box');

    await expectLater(
      space.copyToLocal(
        const EnvironmentPath(environmentId: 'ssh:box', path: '/srv/a.bin'),
        p.join(tmp.path, 'no such folder', 'a.bin'),
      ),
      throwsA(isA<FileSpaceException>()),
    );
  });
}
