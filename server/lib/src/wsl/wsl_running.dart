import 'dart:async';

import 'package:agent_cli/process.dart';
import 'package:agent_cli/read.dart' show CliStore, CliStoreLocator;

import 'wsl_helpers.dart';

/// **Whether a WSL distribution runs, so that nothing the server does on its
/// own starts one.** Any `wsl.exe -d` and any look at `\\wsl.localhost` starts
/// a stopped distribution, so a timer that makes one undoes a
/// `wsl --shutdown` within its period. What a person asks for (a session, a
/// terminal, opening a chat) does not come through here, and starts it.
///
/// Windows is asked (`wsl.exe -l --running -q`, which starts nothing, ~200 ms)
/// at most every [maxAge]; in between, a "running" stands only while the
/// [WslHelpers] seen with it live. A distribution that stops is therefore
/// known at the next question, not [maxAge] later.
class WslRunning {
  WslRunning({
    Future<CommandResult> Function(CommandRequest request)? run,
    WslHelpers Function()? helpers,
    this.maxAge = const Duration(seconds: 15),
    this.floor = const Duration(seconds: 2),
    DateTime Function()? clock,
  }) : _run = run ?? sharedProcessSpawner.run,
       _take = helpers ?? WslHelpers.take,
       _now = clock ?? DateTime.now;

  final Future<CommandResult> Function(CommandRequest request) _run;
  final WslHelpers Function() _take;
  final DateTime Function() _now;

  /// How long an answer stands at most.
  final Duration maxAge;

  /// The least time between two questions.
  final Duration floor;

  Set<String>? _names;
  WslHelpers _helpers = const NoWslHelpers();
  DateTime? _askedAt;
  DateTime? _lookedAt;
  Future<Set<String>?>? _asking;

  /// Whether [distribution] runs; null when that is not known just now.
  Future<bool?> isRunning(String distribution) async {
    final names = await _current();
    return names?.contains(distribution.toLowerCase());
  }

  /// Whether the server may, unasked, run a command or read a file in
  /// [environment]: always, but in a distribution not known to run.
  Future<bool> mayReach(ExecutionEnvironment? environment) async {
    if (environment?.kind != EnvironmentKind.wsl) return true;
    final distribution = environment!.wslDistribution;
    return distribution != null && await isRunning(distribution) == true;
  }

  /// [mayReach], for a path as this machine spells it.
  Future<bool> mayRead(String hostPath) async {
    final distribution = wslDistributionOfPath(hostPath);
    return distribution == null || await isRunning(distribution) == true;
  }

  Future<Set<String>?> _current() {
    final asking = _asking;
    if (asking != null) return asking;
    final now = _now();
    final at = _askedAt;
    if (at != null) {
      final age = now.difference(at);
      final names = _names;
      if (age < maxAge) {
        if (names == null) return Future.value();
        if (names.isEmpty) {
          if (!_startedSince(now)) return Future.value(names);
        } else if (_helpers.alive) {
          return Future.value(names);
        } else if (!_helpers.any) {
          // Nothing would tell of a stop, so that answer was for its asker.
          return Future.value();
        }
      }
      if (age < floor) return Future.value();
    }
    _askedAt = _lookedAt = now;
    return _asking = _ask().whenComplete(() => _asking = null);
  }

  /// Whether a helper runs again after "none run", looked for every [floor].
  bool _startedSince(DateTime now) {
    if (now.difference(_lookedAt!) < floor) return false;
    _lookedAt = now;
    final helpers = _take();
    final any = helpers.any;
    helpers.release();
    return any;
  }

  Future<Set<String>?> _ask() async {
    _helpers.release();
    // Before the question, so a stop while it is answered is seen too.
    _helpers = _take();
    try {
      final result = await _run(
        const CommandRequest(
          executable: 'wsl.exe',
          arguments: ['-l', '--running', '-q'],
          timeout: Duration(seconds: 20),
        ),
      );
      // Nothing running is exit 0 and no output at all: an answer.
      return _names = result.ok
          ? {
              for (final name in parseWslDistributions(result.stdout))
                name.toLowerCase(),
            }
          : null;
    } on Object {
      return _names = null;
    }
  }
}

final _wslShare = RegExp(
  r'^[\\/]{2}wsl(?:\.localhost|\$)[\\/]+([^\\/]+)',
  caseSensitive: false,
);

/// The distribution a `\\wsl.localhost\<name>\…` path is in; null for any
/// other path.
String? wslDistributionOfPath(String hostPath) =>
    _wslShare.firstMatch(hostPath)?.group(1);

/// The agents' stores without those in a distribution that is stopped, for a
/// look nobody asked for.
class RunningStoreLocator extends CliStoreLocator {
  RunningStoreLocator({
    required this.wsl,
    required super.runnerFor,
    super.registry,
    super.installations,
    super.environment,
  });

  final WslRunning wsl;

  @override
  Future<List<CliStore>> locate(List<ExecutionEnvironment> environments) async {
    final reachable = <ExecutionEnvironment>[];
    for (final environment in environments) {
      if (await wsl.mayReach(environment)) reachable.add(environment);
    }
    return super.locate(reachable);
  }
}
