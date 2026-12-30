import 'dart:async';

import 'package:agent_cli/process.dart';
import 'package:riverpod/riverpod.dart';

import '../../../core/capabilities/capabilities.dart';
import '../../../core/process/command_runner_providers.dart';
import '../../../core/util/clock_provider.dart';
import '../data/environments_data.dart';

/// This machine's WSL distributions, as Windows has them: which run, and the
/// one way to stop one. Neither question starts a distribution.
class WslDistributions {
  WslDistributions({required this.host, required this.now});

  final CommandRunner host;
  final DateTime Function() now;

  /// How long an answer serves the next asker, so a screenful of folders
  /// asks once.
  static const reuse = Duration(seconds: 2);

  Future<Set<String>?>? _asked;
  DateTime? _askedAt;

  /// The running ones' names, lower case; null when Windows did not say.
  Future<Set<String>?> running({bool fresh = false}) {
    final at = _askedAt;
    final asked = _asked;
    if (!fresh && asked != null && now().difference(at!) < reuse) return asked;
    _askedAt = now();
    return _asked = _ask();
  }

  Future<Set<String>?> _ask() async {
    try {
      final result = await host.run(
        const CommandRequest(
          executable: 'wsl.exe',
          arguments: ['-l', '--running', '-q'],
          timeout: Duration(seconds: 20),
        ),
      );
      // Nothing running is exit 0 and no output at all: an answer.
      if (!result.ok) return null;
      return {
        for (final name in parseWslDistributions(result.stdout))
          name.toLowerCase(),
      };
    } on Object {
      return null;
    }
  }

  /// Stops [distribution] and everything in it. Throws a [StateError] in
  /// WSL's own words when it would not.
  Future<void> stop(String distribution) async {
    final CommandResult result;
    try {
      result = await host.run(
        CommandRequest(
          executable: 'wsl.exe',
          arguments: ['--terminate', distribution],
          timeout: const Duration(seconds: 60),
        ),
      );
    } on Object catch (error) {
      throw StateError('$error');
    } finally {
      _asked = null;
    }
    if (result.ok) return;
    final said = '${result.stderr}${result.stdout}'
        .replaceAll('\u0000', '')
        .trim();
    throw StateError(said.isEmpty ? 'wsl.exe gave no reason.' : said);
  }
}

final wslDistributionsProvider = Provider<WslDistributions>(
  (ref) => WslDistributions(
    host: ref.watch(hostCommandRunnerProvider),
    now: ref.watch(clockProvider).nowUtc,
  ),
);

/// Whether a read nobody asked for (the window coming back to the front) may
/// look in environment [String]: any look inside a stopped distribution
/// starts it. Answered at once for everything that is not this machine's WSL.
final mayReadUnaskedProvider =
    Provider<FutureOr<bool> Function(String environmentId)>((ref) {
      return (environmentId) {
        final environment = ref
            .read(environmentsDataProvider)
            .getById(environmentId);
        final distribution = environment?.wslDistribution;
        if (environment?.kind != EnvironmentKind.wsl ||
            distribution == null ||
            !ref.read(capabilitiesProvider).readsServerDisk) {
          return true;
        }
        return ref
            .read(wslDistributionsProvider)
            .running()
            .then(
              (names) => names?.contains(distribution.toLowerCase()) ?? false,
            );
      };
    });

/// Runs [read] when [mayReadUnaskedProvider]'s [answer] is yes: at once when
/// it is already known.
void whenItMay(FutureOr<bool> answer, void Function() read) {
  if (answer is bool) {
    if (answer) read();
    return;
  }
  unawaited(
    answer.then((may) {
      if (may) read();
    }),
  );
}
