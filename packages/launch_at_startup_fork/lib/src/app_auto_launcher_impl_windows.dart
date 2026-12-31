import 'dart:io';
import 'dart:typed_data';

import 'package:launch_at_startup/src/app_auto_launcher.dart';
import 'package:launch_at_startup/src/startup_registry.dart';
import 'package:win32_registry/win32_registry.dart';

bool isRunningInMsix(String packageName) {
  final String resolvedExecutable = Platform.resolvedExecutable;
  final bool isMsix =
      resolvedExecutable.contains('WindowsApps') &&
      resolvedExecutable.contains(packageName);
  return isMsix;
}

class AppAutoLauncherImplWindows extends AppAutoLauncher {
  AppAutoLauncherImplWindows({
    required super.appName,
    required String appPath,
    List<String> args = const [],
    this.registry = const StartupRegistry(),
  }) : super(appPath: appPath, args: args) {
    final tail = args.isEmpty ? '' : ' ${args.join(' ')}';
    _registryValue = '"$appPath"$tail';
    _unquotedValue = '$appPath$tail';
  }

  static const String defaultRunKeyPath =
      r'Software\Microsoft\Windows\CurrentVersion\Run';
  static const String defaultStartupApprovedKeyPath =
      r'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run';

  final StartupRegistry registry;

  late String _registryValue;

  /// What upstream, and this app before it quoted the path, wrote: it still
  /// starts the app, so it still counts as enabled.
  late String _unquotedValue;

  static const int _startupApprovedRegKeyBytesLength = 12;

  @override
  Future<bool> isEnabled() async {
    final value = switch (registry.read(defaultRunKeyPath, appName)) {
      StringValue(:final value) || UnexpandedStringValue(:final value) => value,
      _ => null,
    };
    return (value == _registryValue || value == _unquotedValue) &&
        _isStartupApproved();
  }

  @override
  Future<bool> enable() async {
    registry.write(
      defaultRunKeyPath,
      appName,
      RegistryValue.string(_registryValue),
      create: true,
    );

    final bytes = Uint8List(_startupApprovedRegKeyBytesLength);
    // "2" as a first byte in this register means that the autostart is enabled
    bytes[0] = 2;

    registry.write(
      defaultStartupApprovedKeyPath,
      appName,
      RegistryValue.binary(bytes),
      // A new Windows profile has no such key until something is approved.
      create: true,
    );

    return true;
  }

  @override
  Future<bool> disable() async {
    _removeValue(defaultRunKeyPath);
    _removeValue(defaultStartupApprovedKeyPath);
    return true;
  }

  // https://renenyffenegger.ch/notes/Windows/registry/tree/HKEY_CURRENT_USER/Software/Microsoft/Windows/CurrentVersion/Explorer/StartupApproved/Run/index
  // Odd first byte will prevent the app from autostarting
  // Empty or any other value will allow the app to autostart
  bool _isStartupApproved() =>
      switch (registry.read(defaultStartupApprovedKeyPath, appName)) {
        BinaryValue(:final value) when value.isNotEmpty => value[0].isEven,
        _ => true,
      };

  void _removeValue(String path) {
    if (registry.read(path, appName) != null) registry.remove(path, appName);
  }
}

class AppAutoLauncherImplWindowsMsix extends AppAutoLauncher {
  AppAutoLauncherImplWindowsMsix({
    required super.appName,
    required super.appPath,
    required this.packageName,
    super.args,
  });

  final String packageName;

  File get _shortcutFile {
    return File(
      '${Platform.environment['APPDATA']}\\Microsoft\\Windows\\Start Menu\\Programs\\Startup\\$appName.lnk',
    );
  }

  @override
  Future<bool> isEnabled() async {
    return _shortcutFile.existsSync();
  }

  @override
  Future<bool> enable() async {
    final String script =
        '''
    \$TargetPath = "$appPath"
    \$ShortcutFile = "\$env:APPDATA\\Microsoft\\Windows\\Start Menu\\Programs\\Startup\\$appName.lnk"
    \$WScriptShell = New-Object -ComObject WScript.Shell
    \$Shortcut = \$WScriptShell.CreateShortcut(\$ShortcutFile)
    \$Shortcut.TargetPath = \$TargetPath
    \$Shortcut.Arguments = "${args.join(' ')}"
    \$Shortcut.Save()
  ''';
    final result = Process.runSync('powershell', ['-Command', script]);
    if (result.stderr != null && result.stderr!.isNotEmpty) {
      throw Exception('Failed to create shortcut: ${result.stderr}');
    }
    return _shortcutFile.existsSync();
  }

  @override
  Future<bool> disable() async {
    if (_shortcutFile.existsSync()) {
      final String script =
          '''
    Remove-Item -Path "\$env:APPDATA\\Microsoft\\Windows\\Start Menu\\Programs\\Startup\\$appName.lnk"
  ''';
      final result = Process.runSync('powershell', ['-Command', script]);
      if (result.stderr != null && result.stderr!.isNotEmpty) {
        throw Exception('Failed to delete shortcut: ${result.stderr}');
      }
    }
    return !_shortcutFile.existsSync();
  }
}
