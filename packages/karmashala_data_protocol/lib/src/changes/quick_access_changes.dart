part of '../data_change.dart';

// The quick-access pins, whole: a short list, told after every change and to
// a client that subscribes, so every browser on every client shows the same.

DataChange? _quickAccessChangeFromJson(
  String name,
  Map<String, Object?> json,
) => switch (name) {
  'quickAccessChanged' => QuickAccessChanged([
    for (final item in json['pins']! as List)
      QuickAccessPin.fromJson((item as Map).cast<String, Object?>()),
  ]),
  'operateByDefaultChanged' => OperateByDefaultChanged(
    enabled: json['enabled'] == true,
  ),
  'trustRegisteredProjectsChanged' => TrustRegisteredProjectsChanged(
    enabled: json['enabled'] != false,
  ),
  'toolAccessChanged' => ToolAccessChanged(switch (json['policy']) {
    final Map<Object?, Object?> policy => policy.cast<String, Object?>(),
    _ => const {},
  }),
  'mentionGrantsChanged' => MentionGrantsChanged([
    if (json['grants'] case final List<Object?> grants)
      for (final grant in grants)
        if (grant is Map) MentionGrant.fromJson(grant.cast<String, Object?>()),
  ]),
  _ => null,
};

/// Every `@ask:` grant the server keeps, whole. A client that subscribes is
/// told them only when there are some: silence means none.
final class MentionGrantsChanged extends DataChange {
  const MentionGrantsChanged(this.grants);

  final List<MentionGrant> grants;

  @override
  Map<String, Object?> toJson() => {
    'change': 'mentionGrantsChanged',
    'grants': [for (final grant in grants) grant.toJson()],
  };
}

/// The agent tool access settings, whole, as `McpToolAccessPolicy`'s JSON. A
/// client that subscribes is told them only when something is set: silence
/// means the defaults.
final class ToolAccessChanged extends DataChange {
  const ToolAccessChanged(this.policy);

  final Map<String, Object?> policy;

  @override
  Map<String, Object?> toJson() => {
    'change': 'toolAccessChanged',
    'policy': policy,
  };
}

/// "Trust registered projects for agents" as it now stands. A client that
/// subscribes is told it only while it is off: silence means on.
final class TrustRegisteredProjectsChanged extends DataChange {
  const TrustRegisteredProjectsChanged({required this.enabled});

  final bool enabled;

  @override
  Map<String, Object?> toJson() => {
    'change': 'trustRegisteredProjectsChanged',
    'enabled': enabled,
  };
}

/// "Let new sessions operate Karmashala" as it now stands. A client that
/// subscribes is told it only while it is on: silence means off.
final class OperateByDefaultChanged extends DataChange {
  const OperateByDefaultChanged({required this.enabled});

  final bool enabled;

  @override
  Map<String, Object?> toJson() => {
    'change': 'operateByDefaultChanged',
    'enabled': enabled,
  };
}

/// Every pinned folder, in order, as it now stands.
final class QuickAccessChanged extends DataChange {
  const QuickAccessChanged(this.pins);

  final List<QuickAccessPin> pins;

  @override
  Map<String, Object?> toJson() => {
    'change': 'quickAccessChanged',
    'pins': [for (final pin in pins) pin.toJson()],
  };
}
