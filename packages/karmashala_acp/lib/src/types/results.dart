import 'package:meta/meta.dart';

import '../json.dart';
import 'capabilities.dart';
import 'session_config.dart';

@immutable
final class InitializeResult {
  const InitializeResult({
    required this.protocolVersion,
    this.agentCapabilities = const AgentCapabilities(),
    this.authMethods = const [],
    this.agentInfo,
    this.meta,
  });

  factory InitializeResult.fromJson(JsonMap json) => InitializeResult(
    meta: json.object('_meta'),
    protocolVersion: json.integer('protocolVersion'),
    agentCapabilities: AgentCapabilities.fromJson(
      json.object('agentCapabilities') ?? const {},
    ),
    authMethods: [
      for (final m in json.objects('authMethods') ?? const <JsonMap>[])
        AuthMethod.fromJson(m),
    ],
    agentInfo: switch (json.object('agentInfo')) {
      final info? => AgentInfo.fromJson(info),
      null => null,
    },
  );

  /// `null` when the agent sent none or not a number; [AcpAgentClient]
  /// treats that as a mismatch.
  final int? protocolVersion;
  final AgentCapabilities agentCapabilities;
  final List<AuthMethod> authMethods;
  final AgentInfo? agentInfo;

  /// The agent's own `_meta`: what an agent says beyond the protocol, such
  /// as whether it is logged in.
  final JsonMap? meta;

  JsonMap toJson() => withoutNulls({
    'protocolVersion': protocolVersion,
    'agentCapabilities': agentCapabilities.toJson(),
    'authMethods': [for (final m in authMethods) m.toJson()],
    'agentInfo': agentInfo?.toJson(),
    '_meta': meta,
  });
}

@immutable
final class NewSessionResult {
  const NewSessionResult({
    required this.sessionId,
    this.modes,
    this.configOptions,
  });

  factory NewSessionResult.fromJson(JsonMap json) => NewSessionResult(
    sessionId: json.requireString('sessionId'),
    modes: switch (json.object('modes')) {
      final modes? => SessionModeState.fromJson(modes),
      null => null,
    },
    configOptions: configOptionsFromJson(json.objects('configOptions')),
  );

  final String sessionId;
  final SessionModeState? modes;
  final List<ConfigOption>? configOptions;

  JsonMap toJson() => withoutNulls({
    'sessionId': sessionId,
    'modes': modes?.toJson(),
    'configOptions': switch (configOptions) {
      final options? => [for (final o in options) o.toJson()],
      null => null,
    },
  });
}

@immutable
final class LoadSessionResult {
  const LoadSessionResult({this.modes, this.configOptions});

  factory LoadSessionResult.fromJson(JsonMap json) => LoadSessionResult(
    modes: switch (json.object('modes')) {
      final modes? => SessionModeState.fromJson(modes),
      null => null,
    },
    configOptions: configOptionsFromJson(json.objects('configOptions')),
  );

  final SessionModeState? modes;
  final List<ConfigOption>? configOptions;

  JsonMap toJson() => withoutNulls({
    'modes': modes?.toJson(),
    'configOptions': switch (configOptions) {
      final options? => [for (final o in options) o.toJson()],
      null => null,
    },
  });
}

/// One session `session/list` names.
@immutable
final class AcpSessionInfo {
  const AcpSessionInfo({
    required this.sessionId,
    required this.cwd,
    this.title,
    this.updatedAt,
  });

  factory AcpSessionInfo.fromJson(JsonMap json) => AcpSessionInfo(
    sessionId: json.requireString('sessionId'),
    cwd: json.string('cwd') ?? '',
    title: json.string('title'),
    updatedAt: switch (json.string('updatedAt')) {
      final at? => DateTime.tryParse(at)?.toUtc(),
      null => null,
    },
  );

  final String sessionId;

  /// The directory the agent says the session ran in.
  final String cwd;
  final String? title;
  final DateTime? updatedAt;

  JsonMap toJson() => withoutNulls({
    'sessionId': sessionId,
    'cwd': cwd,
    'title': title,
    'updatedAt': updatedAt?.toIso8601String(),
  });
}

/// What `session/list` answered: a page of sessions, and the cursor for the
/// next page when there is one.
@immutable
final class ListSessionsResult {
  const ListSessionsResult({required this.sessions, this.nextCursor});

  factory ListSessionsResult.fromJson(JsonMap json) => ListSessionsResult(
    sessions: [
      for (final session in json.objects('sessions') ?? const <JsonMap>[])
        if (session.string('sessionId') != null)
          AcpSessionInfo.fromJson(session),
    ],
    nextCursor: json.string('nextCursor'),
  );

  final List<AcpSessionInfo> sessions;
  final String? nextCursor;
}
