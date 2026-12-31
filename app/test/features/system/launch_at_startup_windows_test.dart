@TestOn('windows')
library;

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:launch_at_startup/windows.dart';
import 'package:win32_registry/win32_registry.dart';

const _run = AppAutoLauncherImplWindows.defaultRunKeyPath;
const _approved = AppAutoLauncherImplWindows.defaultStartupApprovedKeyPath;

/// A registry in memory, as strict as Windows' own: a write to a key that is
/// not there fails unless it is asked to make it.
class _FakeRegistry implements StartupRegistry {
  _FakeRegistry(Iterable<String> keys)
    : keys = {for (final key in keys) key: {}};

  final Map<String, Map<String, RegistryValue>> keys;

  @override
  RegistryValue? read(String path, String name) => keys[path]?[name];

  @override
  void write(
    String path,
    String name,
    RegistryValue value, {
    bool create = false,
  }) {
    if (create) keys.putIfAbsent(path, () => {});
    _key(path)[name] = value;
  }

  @override
  void remove(String path, String name) {
    if (_key(path).remove(name) == null) throw StateError('no value $name');
  }

  Map<String, RegistryValue> _key(String path) =>
      keys[path] ?? (throw StateError('no key $path'));
}

/// The registry writes behind "start Karmashala at login", against a fake:
/// never the machine's own registry.
void main() {
  const appName = 'Karmashala';
  const appPath = r'C:\Users\A B\Karmashala\karmashala.exe';

  late _FakeRegistry registry;

  setUp(() => registry = _FakeRegistry([_run, _approved]));

  AppAutoLauncherImplWindows launcher({List<String> args = const []}) =>
      AppAutoLauncherImplWindows(
        appName: appName,
        appPath: appPath,
        args: args,
        registry: registry,
      );

  RegistryValue? runValue() => registry.read(_run, appName);
  RegistryValue? approvedValue() => registry.read(_approved, appName);

  test('an app that was never enabled reads as disabled', () async {
    expect(await launcher().isEnabled(), isFalse);
  });

  test('enable writes the quoted path and marks it approved', () async {
    await launcher().enable();

    expect(runValue(), const RegistryValue.string('"$appPath"'));
    expect(
      approvedValue(),
      RegistryValue.binary(Uint8List(12)..[0] = 2),
      reason: 'an even first byte means enabled',
    );
    expect(await launcher().isEnabled(), isTrue);
  });

  test('args follow the quoted path', () async {
    await launcher(args: const ['--silent']).enable();

    expect(runValue(), const RegistryValue.string('"$appPath" --silent'));
    expect(await launcher(args: const ['--silent']).isEnabled(), isTrue);
    // The same executable under different args is a different command line.
    expect(await launcher().isEnabled(), isFalse);
  });

  test('an unquoted entry an older version wrote still counts', () async {
    registry.write(_run, appName, const RegistryValue.string(appPath));
    expect(await launcher().isEnabled(), isTrue);
    expect(await launcher(args: const ['--silent']).isEnabled(), isFalse);

    await launcher().enable();
    expect(runValue(), const RegistryValue.string('"$appPath"'));

    registry.write(_run, appName, const RegistryValue.string(appPath));
    await launcher().disable();
    expect(runValue(), isNull);
  });

  test('a profile without the approval key can be turned on and off', () async {
    registry.keys.remove(_approved);
    await launcher().disable();
    expect(await launcher().isEnabled(), isFalse);

    await launcher().enable();
    expect(await launcher().isEnabled(), isTrue);
    expect(approvedValue(), isNotNull);

    await launcher().disable();
    expect(await launcher().isEnabled(), isFalse);
  });

  test(
    'an odd approval byte reads as disabled, as Task Manager writes it',
    () async {
      await launcher().enable();
      registry.write(
        _approved,
        appName,
        RegistryValue.binary(Uint8List(12)..[0] = 3),
      );

      expect(runValue(), isNotNull, reason: 'the Run value is left alone');
      expect(await launcher().isEnabled(), isFalse);
    },
  );

  test('disable removes both values', () async {
    await launcher().enable();
    await launcher().disable();

    expect(runValue(), isNull);
    expect(approvedValue(), isNull);
    expect(await launcher().isEnabled(), isFalse);
  });

  test('disable on an app that was never enabled does nothing', () async {
    await expectLater(launcher().disable(), completion(isTrue));
    expect(runValue(), isNull);
  });

  test('the defaults are the keys Windows reads at login', () {
    expect(_run, r'Software\Microsoft\Windows\CurrentVersion\Run');
    expect(
      _approved,
      r'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run',
    );
  });
}
