import 'package:path/path.dart' as p;

import '../../process/command_runner.dart' show CommandResult;
import '../../util/clock.dart';
import '../claude_code/claude_auth_service.dart' show ClaudeKeychainCache;
import '../data/auth_file_io.dart';
import '../data/usage_http.dart';
import '../domain/agent_usage.dart';

/// Runs the installation's executable — the bare program, without the
/// arguments a protocol launch leads with — with [arguments] in its
/// environment, giving up after [timeout]. Answers what it printed and how it
/// exited, or null when it could not be run at all. Used by endpoints whose
/// CLI reports its own usage in a headless mode (`agy -p "/usage"`).
typedef UsageExecutableRunner =
    Future<CommandResult?> Function(
      List<String> arguments, {
      required Duration timeout,
    });

/// Everything one usage reading may need from the host.
class UsageReadContext {
  const UsageReadContext({
    required this.storeHome,
    required this.paths,
    required this.localMacHost,
    required this.http,
    required this.clock,
    required this.keychain,
    required this.io,
    this.homeFromVariable = false,
    this.executablePath,
    this.executableVersion,
    this.runExecutable,
  });

  /// The agent's store home in the installation's environment, spelled so [io]
  /// reaches it, or null when the environment has none for it — each
  /// endpoint says so in its own words.
  final String? storeHome;

  /// The path rules [storeHome] is spelled in — joining a POSIX home with the
  /// Windows context names a file that cannot exist.
  final p.Context paths;

  /// Whether the store is this machine's and this machine is a Mac, where a
  /// CLI may keep its credential in the login Keychain instead of a file.
  final bool localMacHost;

  /// Reads the files under [storeHome] wherever they are — on this host, or
  /// over the runner of the SSH host that holds them.
  final AuthFileIo io;

  /// Whether the environment moved [storeHome] with the agent's own variable
  /// (`AgentStoreSpec.homeVariable`) rather than it being the default.
  final bool homeFromVariable;

  /// The installation's executable path, when known.
  final String? executablePath;

  /// The version discovery read off [executablePath], when it read one.
  final String? executableVersion;

  /// Runs [executablePath] in the installation's environment, when available.
  final UsageExecutableRunner? runExecutable;

  final UsageHttp http;
  final Clock clock;

  /// The memo in front of the macOS Keychain, shared by every reader of it.
  final ClaudeKeychainCache keychain;
}

/// **Where an agent's usage reading comes from**: the same endpoint the
/// vendor's own app asks, authorised with the token the installation already
/// stores. Throws `UsageException` on any failure.
abstract interface class AgentUsageEndpoint {
  Future<AgentUsage> read(UsageReadContext context);
}
