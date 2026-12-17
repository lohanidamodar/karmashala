import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// **No process here may exit with a unix socket's disconnect pending**: on
/// Windows that bugchecks the machine (`local_ipc/lib/orderly_close.dart`).
/// Each rule below is one way it has happened, or nearly.
void main() {
  // Every shipped Dart file but local_ipc's own, as repository-relative paths.
  final sources = <String, String>{
    for (final root in [
      '../app/lib',
      '../server/lib',
      '../server/bin',
      for (final package in Directory('../packages').listSync())
        if (package is Directory && p.basename(package.path) != 'local_ipc')
          for (final part in ['lib', 'bin']) '${package.path}/$part',
    ])
      if (Directory(root).existsSync())
        for (final file in Directory(root).listSync(recursive: true))
          if (file is File && file.path.endsWith('.dart'))
            p.posix.joinAll(p.split(p.relative(file.path, from: '..'))): file
                .readAsStringSync()
                .replaceAll(RegExp(r'^\s*//.*$', multiLine: true), ''),
  };

  List<String> using(Pattern pattern) => [
    for (final MapEntry(:key, :value) in sources.entries)
      if (value.contains(pattern)) key,
  ]..sort();

  test('the scan reaches the code it guards', () {
    expect(using('OrderlySocket('), [
      'packages/karmashala_terminal_runtime/lib/src/local_host_access.dart',
      'server/lib/src/serve/attach_command.dart',
      'server/lib/src/serve/client_command.dart',
      'server/lib/src/transport/socket_transport.dart',
    ]);
  });

  test('only local_ipc dials a unix socket', () {
    expect(
      using(RegExp(r'InternetAddressType\.unix|localSocketAddress\(')),
      // The host's listener. What it accepts becomes an OrderlySocket.
      ['server/lib/src/transport/socket_transport.dart'],
      reason:
          'Use connectUnixSocket and wrap the result in an OrderlySocket. '
          'A plain Socket is closed with its disconnect left pending.',
    );
    expect(
      sources['server/lib/src/transport/socket_transport.dart'],
      isNot(contains('Socket.connect(')),
    );
  });

  test('every dialled unix socket is wrapped in the file that dials it', () {
    final wrapped = RegExp(
      r'OrderlySocket\(|SocketHostConnection\(|SocketRemoteChannel\(',
    );
    expect([
      for (final path in using('connectUnixSocket('))
        if (!sources[path]!.contains(wrapped)) path,
    ], isEmpty);
  });

  test('nothing exits without settling its sockets first', () {
    expect(
      using(RegExp(r'(?<![\w.])(?:io\.)?exit\(')),
      isEmpty,
      reason: 'Use exitAfterSocketsSettle.',
    );
  });

  test('the Windows runner ends the process and never the engine', () {
    String code(String file) => File('windows/runner/$file')
        .readAsStringSync()
        .replaceAll('\r\n', '\n')
        .replaceAll(RegExp(r'^\s*//.*$', multiLine: true), '');

    final afterLoop = code('main.cpp').split('DispatchMessage(&msg);').last;
    expect(afterLoop, contains('ExitProcess(EXIT_SUCCESS)'));
    expect(
      afterLoop,
      isNot(contains('Destroy()')),
      reason:
          'An engine teardown runs dart:io finalizers, which close every '
          'open unix socket with the exit right behind them.',
    );

    final onDestroy = code(
      'flutter_window.cpp',
    ).split('void FlutterWindow::OnDestroy() {').last.split('\n}\n').first;
    expect(onDestroy, contains('ExitProcess(EXIT_SUCCESS)'));
    expect(onDestroy, isNot(contains('flutter_controller_ = nullptr')));
  });
}
