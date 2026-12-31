/// Where a file pulled off a device is put so this computer can paste it.
///
/// A device id **is not serial-shaped** — over Wi-Fi adb reports
/// `192.168.1.24:37129` — and on Windows a colon opens an **alternate data
/// stream**: every step reports success and the read-back finds an empty file.
/// So every host path built from a device id goes through
/// [DeviceTarget.fileSafeId], and this function is where that stays true.
library;

import 'dart:io';

import 'package:path/path.dart' as p;

import '../domain/device_target.dart';

/// The directory under [temporaryDirectory] that holds files staged off
/// [target]. One per device, named by [DeviceTarget.fileSafeId], never by [id].
String deviceStagingDirectory({
  required DeviceTarget target,
  required String temporaryDirectory,
}) => p.join(temporaryDirectory, kDeviceStagingFolder, target.fileSafeId);

/// Where one file staged off [target] lands. [name] is the device-side
/// basename, kept as it is wherever this host can hold it ([hostFileName]).
String deviceStagedFilePath({
  required DeviceTarget target,
  required String temporaryDirectory,
  required String name,
}) => p.join(
  deviceStagingDirectory(
    target: target,
    temporaryDirectory: temporaryDirectory,
  ),
  hostFileName(name),
);

final RegExp _windowsRefuses = RegExp(r'[<>:"/\\|?*\x00-\x1f]');
final RegExp _windowsReserved = RegExp(
  r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(?=\.|$)',
  caseSensitive: false,
);

/// A device's file [name] as this host can hold it: itself, except on Windows
/// where a character or a name Windows refuses is replaced.
String hostFileName(String name, {bool? windows}) {
  if (!(windows ?? Platform.isWindows)) return name;
  final safe = name
      .replaceAll(_windowsRefuses, '-')
      .replaceFirst(RegExp(r'[. ]+$'), '');
  if (safe.isEmpty) return 'file';
  return safe.replaceFirstMapped(_windowsReserved, (match) => '${match[0]}-');
}

/// Where to save a device's file [name] in [directory] without replacing
/// anything there: `a.txt`, else `a-2.txt`, `a-3.txt`…
String freeHostPath(String directory, String name, {bool? windows}) {
  final wanted = hostFileName(name, windows: windows);
  final base = p.basenameWithoutExtension(wanted);
  final extension = p.extension(wanted);
  var path = p.join(directory, wanted);
  for (var i = 2; _taken(path); i++) {
    path = p.join(directory, '$base-$i$extension');
  }
  return path;
}

bool _taken(String path) =>
    FileSystemEntity.typeSync(path, followLinks: false) !=
    FileSystemEntityType.notFound;

/// The one folder name every staged file lives under, so a sweep has something
/// to match on and a user has something to recognise.
const String kDeviceStagingFolder = 'karmashala-device-files';
