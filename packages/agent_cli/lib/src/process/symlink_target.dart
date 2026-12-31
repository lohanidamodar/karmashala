import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'path_translator.dart';

/// The file a write to [file] has to land on: [file] itself, or where its
/// symlink ends, so a rename-over replaces the target and keeps the link. A
/// target that does not exist yet is still answered. Throws a
/// [FileSystemException] for a link that cannot be followed.
Future<File> followSymlink(File file) async {
  var path = file.path;
  if (!await FileSystemEntity.isLink(path)) return file;
  final share = _wslShare.firstMatch(path);
  if (share != null) return _followInWsl(file, share);
  for (var hop = 0; hop < _maxHops; hop++) {
    path = p.join(p.dirname(path), await Link(path).target());
    if (!await FileSystemEntity.isLink(path)) return File(path);
  }
  throw FileSystemException('Too many symlinks to follow', file.path);
}

const _maxHops = 40;

/// The share root, the distribution, and the path inside it.
final _wslShare = RegExp(
  r'^([\\/]{2}wsl(?:\.localhost|\$)[\\/]+([^\\/]+))([\\/].*)$',
  caseSensitive: false,
);

/// Windows sees that a Linux symlink is one but cannot read or open it over
/// the share, so the distribution is asked where it goes.
Future<File> _followInWsl(File file, RegExpMatch share) async {
  final String target;
  try {
    final result = await Process.run(
      'wsl.exe',
      [
        '-d',
        share[2]!,
        '--exec',
        'readlink',
        '-fn',
        '--',
        share[3]!.replaceAll(r'\', '/'),
      ],
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    ).timeout(const Duration(seconds: 15));
    target = result.exitCode == 0 ? result.stdout as String : '';
  } on Exception catch (error) {
    throw FileSystemException('Cannot follow the symlink: $error', file.path);
  }
  if (!target.startsWith('/')) {
    throw FileSystemException('Cannot follow the symlink', file.path);
  }
  return File(
    RegExp(r'^/mnt/[a-z](/|$)').hasMatch(target)
        ? const PathTranslator().wslMountToWindowsDrive(target)
        : '${share[1]}${target.replaceAll('/', r'\')}',
  );
}
