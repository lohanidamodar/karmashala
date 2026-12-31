import 'package:win32_registry/win32_registry.dart';

/// The few HKEY_CURRENT_USER calls the Windows launcher makes. A seam, so a
/// test never touches the machine's registry.
class StartupRegistry {
  const StartupRegistry();

  /// Null when the key or the value is not there.
  RegistryValue? read(String path, String name) =>
      CURRENT_USER.getValue(name, path: path);

  /// Throws when the key is not there, unless [create].
  void write(
    String path,
    String name,
    RegistryValue value, {
    bool create = false,
  }) => _withKey(path, create, (key) => key.setValue(name, value));

  /// Throws when the key or the value is not there.
  void remove(String path, String name) =>
      _withKey(path, false, (key) => key.removeValue(name));

  /// Upstream opened every key with `KEY_ALL_ACCESS`, which also asks for
  /// WRITE_DAC and WRITE_OWNER, and never closed the handle it opened.
  void _withKey(String path, bool create, void Function(RegistryKey) body) {
    final key = CURRENT_USER.open(
      path,
      config: RegistryOpenConfig(
        access: RegistryAccess.readWrite,
        create: create,
      ),
    );
    try {
      body(key);
    } finally {
      key.close();
    }
  }
}
