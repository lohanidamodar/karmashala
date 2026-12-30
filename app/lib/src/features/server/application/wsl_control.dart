import 'package:agent_cli/process.dart';
import 'package:flutter/foundation.dart';
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:logging/logging.dart';
import 'package:riverpod/riverpod.dart';

import '../../agents/data/agents_data.dart';
import '../../environments/application/wsl_distributions.dart';
import '../../environments/data/environments_data.dart';
import '../../sessions/application/host_lifecycle/host_lifecycle_providers.dart';
import '../../sessions/data/sessions_client.dart';
import '../../sessions/application/session_providers.dart';
import '../../terminal/data/terminals_client.dart';
import 'server_overview.dart';

final _log = Logger('wsl.control');

/// One WSL distribution on this machine, as the controls name it.
typedef StoppableWsl = ({String environmentId, String distribution});

/// The WSL distributions this window can stop: the ones Karmashala knows on
/// this machine, and none while it is a client of another machine's server.
final stoppableWslProvider = Provider<List<StoppableWsl>>((ref) {
  final overview = ref.watch(serverOverviewProvider).value;
  if (overview == null || overview.controlsRefusal != null) return const [];
  return [
    for (final environment in ref.watch(environmentsDataProvider).getAll())
      if (environment.kind == EnvironmentKind.wsl)
        if (environment.wslDistribution case final distribution?)
          (environmentId: environment.id, distribution: distribution),
  ];
});

/// Whether distribution [String] runs, read when it is looked at; null when
/// Windows did not say.
final wslRunsProvider = FutureProvider.autoDispose.family<bool?, String>((
  ref,
  distribution,
) async {
  final names = await ref.read(wslDistributionsProvider).running(fresh: true);
  return names?.contains(distribution.toLowerCase());
});

/// What stopping a distribution ends in Karmashala.
@immutable
class WslHeld {
  const WslHeld({this.sessions = const {}, this.terminals = const {}});

  /// Titles by id.
  final Map<String, String> sessions;
  final Map<String, String> terminals;

  int get count => sessions.length + terminals.length;
}

/// Reads and stops one distribution.
class WslControl {
  WslControl(this._ref);

  final Ref _ref;

  /// The live sessions and terminals in [wsl].
  Future<WslHeld> heldBy(StoppableWsl wsl) async {
    final terminals = {
      for (final terminal in await _ref.read(terminalsClientProvider).list())
        if (terminal.isLive) terminal.sessionId: terminal,
    };
    final installations = _ref.read(agentInstallationsDataProvider);
    final running = _ref.read(sessionRunningOnHostProvider);
    final rows = _ref.read(sessionsDataProvider).getAll();
    final sessions = {
      for (final row in rows)
        if (row.status.claimsLive &&
            (running(row.id) ||
                terminals.containsKey(
                  terminalSessionId(paneId: '', agentSessionId: row.id),
                )) &&
            installations
                    .getById(row.agentInstallationId)
                    ?.executable
                    .environmentId ==
                wsl.environmentId)
          row.id: row.title,
    };
    return WslHeld(
      sessions: sessions,
      terminals: {
        for (final terminal in terminals.values)
          // An agent's own terminal is its session's, counted above.
          if (paneIdOfTerminalSession(terminal.sessionId) != null &&
              (terminal.environmentId == wsl.environmentId ||
                  terminal.profileId == wsl.environmentId))
            terminal.sessionId: terminal.title,
      },
    );
  }

  /// Ends what [held] names, so each is recorded as ended rather than lost
  /// and nothing resumes it, then stops [wsl]. One
  /// that will not end does not keep the distribution running.
  Future<void> stop(StoppableWsl wsl, WslHeld held) async {
    Future<void> end(Future<void> Function() ending) async {
      try {
        await ending().timeout(const Duration(seconds: 15));
      } on Object catch (error, stack) {
        _log.warning('Not ended before WSL was stopped.', error, stack);
      }
    }

    await Future.wait([
      for (final id in held.sessions.keys)
        end(() => _ref.read(sessionsClientProvider).end(id)),
      for (final id in held.terminals.keys)
        end(() => _ref.read(terminalsClientProvider).close(id)),
    ]);
    await _ref.read(wslDistributionsProvider).stop(wsl.distribution);
  }
}

final wslControlProvider = Provider<WslControl>(WslControl.new);
