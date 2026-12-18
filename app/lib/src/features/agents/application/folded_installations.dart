import 'package:agent_cli/descriptors.dart';
import 'package:agent_cli/discovery.dart';

import '../../settings/domain/settings.dart';

/// **One agent's installations on one machine**, its terminal and chat forms
/// together: what New Session shows as one card.
class FoldedInstallations {
  const FoldedInstallations({
    required this.forms,
    required this.environmentId,
    required this.installations,
  });

  final AgentForms forms;
  final String environmentId;

  /// Terminal form first, each form in the order it was given.
  final List<AgentInstallation> installations;

  AgentInstallation get first => installations.first;

  /// A stable key: the id of [first].
  String get key => first.id;

  AgentInstallation? installationFor(AgentRunForm form) {
    final id = forms.idFor(form);
    return installations.where((i) => i.agentId == id).firstOrNull;
  }

  /// Whether both forms are installed here, so the card offers the choice.
  bool get offersChoice =>
      installationFor(AgentRunForm.terminal) != null &&
      installationFor(AgentRunForm.chat) != null;

  /// The installation of [form] here, else [first].
  AgentInstallation preferring(AgentRunForm form) =>
      installationFor(form) ?? first;

  bool contains(AgentInstallation? installation) =>
      installation != null && installations.any((i) => i.id == installation.id);
}

/// [installations] grouped by folded agent and machine, in the order each
/// group's first installation appears.
List<FoldedInstallations> foldInstallations(
  AgentRegistry registry,
  Iterable<AgentInstallation> installations,
) {
  final groups = <(String, String), List<AgentInstallation>>{};
  for (final install in installations) {
    final key = (registry.foldedIdOf(install.agentId), install.environmentId);
    (groups[key] ??= []).add(install);
  }
  // An agent's machines side by side, agents in the order they came.
  final agents = <String>{
    for (final (agentId, _) in groups.keys) agentId,
  }.toList();
  final ordered = groups.entries.toList()
    ..sort((a, b) => agents.indexOf(a.key.$1) - agents.indexOf(b.key.$1));
  return [
    for (final MapEntry(key: (agentId, environmentId), value: installs)
        in ordered)
      FoldedInstallations(
        forms: registry.formsOf(agentId),
        environmentId: environmentId,
        installations: [
          for (final form in AgentRunForm.values)
            ...installs.where((i) => registry.formOf(i.agentId) == form),
        ],
      ),
  ];
}

/// [installation] moved to the form chosen for its agent, when one was chosen
/// and that form is among [installations] on the same machine; else as given.
/// A form Karmashala no longer starts (`AgentLaunchSpec.withdrawn`) gives way
/// to the agent's other form on that machine, where it is installed.
AgentInstallation inChosenForm(
  AgentInstallation installation,
  Iterable<AgentInstallation> installations,
  AgentRegistry registry,
  Settings settings,
) {
  final forms = registry.formsOf(installation.agentId);
  AgentInstallation? inForm(AgentRunForm form) {
    final id = forms.idFor(form);
    if (id == null) return null;
    if (id == installation.agentId) return installation;
    return installations
        .where(
          (i) =>
              i.agentId == id && i.environmentId == installation.environmentId,
        )
        .firstOrNull;
  }

  bool withdrawn(AgentInstallation i) =>
      registry.byId(i.agentId)?.launch.isWithdrawn ?? false;

  final chosen = settings.chosenRunFormFor(forms.agentId);
  final picked = (chosen == null ? null : inForm(chosen)) ?? installation;
  if (!withdrawn(picked)) return picked;
  for (final form in AgentRunForm.values) {
    final other = inForm(form);
    if (other != null && !withdrawn(other)) return other;
  }
  return picked;
}

/// The agent a session with no project starts on when nobody picks one: the
/// first of [installations], in the form chosen for it. Null when there is none.
AgentInstallation? scratchDefaultInstallation(
  List<AgentInstallation> installations,
  AgentRegistry registry,
  Settings settings,
) {
  final first = installations.firstOrNull;
  if (first == null) return null;
  return inChosenForm(first, installations, registry, settings);
}
