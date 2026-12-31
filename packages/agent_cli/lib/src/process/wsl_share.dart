/// The name this process reaches each WSL distribution's files by.
///
/// Windows serves one share under two names and can lose `\\wsl.localhost`
/// (error 31) while `\\wsl$` still answers. Whoever looks at a share says what
/// it found with [use]; every path built afterwards follows.
abstract final class WslShare {
  static const _current = r'\\wsl.localhost\';
  static const _older = r'\\wsl$\';

  static final _onOlder = <String>{};

  /// Both spellings of [distribution]'s root, the preferred one first.
  static List<String> rootsOf(String distribution) => [
    '$_current$distribution',
    '$_older$distribution',
  ];

  /// The root to build [distribution]'s paths on.
  static String rootOf(String distribution) =>
      (_onOlder.contains(distribution.toLowerCase()) ? _older : _current) +
      distribution;

  /// Builds [distribution]'s paths on [root], one of [rootsOf], from here on.
  static void use(String distribution, String root) {
    final key = distribution.toLowerCase();
    root.startsWith(_older) ? _onOlder.add(key) : _onOlder.remove(key);
  }
}
