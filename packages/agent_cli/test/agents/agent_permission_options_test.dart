import 'package:test/test.dart';
import 'package:agent_cli/src/agents/domain/agent_descriptor.dart';
import 'package:agent_cli/src/agents/domain/agent_ids.dart';
import 'package:agent_cli/src/agents/domain/agent_permission_options.dart';
import 'package:agent_cli/src/agents/domain/agent_permission_support.dart';
import 'package:agent_cli/src/agents/domain/agent_registry.dart';
import 'package:agent_cli/src/permissions/permission_risk.dart';

/// What a permission control is allowed to offer, per agent.
///
/// The old rule — "offer only the modes the descriptor can express" — is now
/// true by construction: every row *is* one of the agent's own modes, so there
/// is nothing left to filter. What these assertions protect is the property
/// that survived it: **a row the user cannot pick is shown, disabled, and says
/// why**, and an agent nobody has established says that rather than showing an
/// empty menu.
void main() {
  const registry = AgentRegistry.builtIn;

  test('every agent that declares modes offers its own axes, safest-first', () {
    // An agent whose modes nobody has established offers nothing and says so,
    // which is asserted on its own below.
    for (final descriptor in registry.descriptors.where(
      (d) => d.launch.permission.isKnown,
    )) {
      final axes = permissionAxisOptionsFor(descriptor);
      expect(axes, isNotEmpty, reason: descriptor.id);
      for (final axis in axes) {
        final declared = descriptor.launch.permission
            .axisFor(axis.id)!
            .values
            .map((v) => v.id);
        // The control and the launcher must not be able to disagree about
        // which modes exist: both read the same declared axes.
        expect(axis.options.map((o) => o.id), declared, reason: axis.id);
      }
    }
  });

  test('Claude Code offers six modes in one axis', () {
    final axes = permissionAxisOptionsFor(registry.byId(AgentIds.claudeCode));
    expect(axes, hasLength(1));
    expect(axes.single.options.map((o) => o.id), [
      'plan',
      'dontAsk',
      'manual',
      'acceptEdits',
      'auto',
      'bypassPermissions',
    ]);
    // All selectable: nothing here is a mode the CLI lacks.
    expect(axes.single.options.every((o) => o.isSelectable), isTrue);
    // And the default is named rather than left to the CLI, which on a
    // Pro/Max/Team account starts unflagged sessions in `auto`.
    expect(axes.single.selectedId, 'manual');
  });

  test("Codex offers its own four modes in one list, as Codex does", () {
    final axes = permissionAxisOptionsFor(registry.byId(AgentIds.codex));
    expect(axes.map((a) => a.id), ['mode']);
    expect(axes.single.options.map((o) => o.label), [
      'Read only',
      'Ask for approval',
      'Approve for me',
      'Full access',
    ]);
    expect(axes.single.selectedId, 'workspace-write');
    expect(axes.single.options.every((o) => o.isSelectable), isTrue);
  });

  test('a Codex session stored as a sandbox and approval pair shows the mode '
      'it now is', () {
    final axes = permissionAxisOptionsFor(
      registry.byId(AgentIds.codex),
      selection: const PermissionSelection({
        'sandbox': 'bypass-all',
        'approval': 'on-request',
      }),
    );
    expect(axes.single.selectedId, 'agent-full-access');
  });

  test('Antigravity offers plan mode, which the old model could not', () {
    final axes = permissionAxisOptionsFor(registry.byId(AgentIds.antigravity));
    expect(axes.single.options.map((o) => o.id), [
      'plan',
      'prompt',
      'accept-edits',
      'auto',
      'skip-permissions',
    ]);
  });

  test('a superseded axis is shown, disabled, and says what replaced it', () {
    // The disabled-with-a-reason rule, on a two-axis agent shaped like
    // Codex's old flags: the bypass flag replaces the approval policy outright, so every row on that axis is
    // greyed — shown rather than hidden, because a picker that silently
    // emptied itself would be a different kind of silence.
    final axes = permissionAxisOptionsFor(
      _twoAxes,
      selection: const PermissionSelection({
        'sandbox': 'bypass-all',
        'approval': 'on-request',
      }),
    );
    final approval = axes.firstWhere((a) => a.id == 'approval');
    expect(approval.options.every((o) => o.isSelectable), isFalse);
    for (final option in approval.options) {
      expect(option.summary, contains('Bypass approvals and sandbox'));
      expect(option.summary, contains('nothing set here is passed'));
    }
    // The sandbox axis itself stays selectable — it is the one that decided.
    final sandbox = axes.firstWhere((a) => a.id == 'sandbox');
    expect(sandbox.options.every((o) => o.isSelectable), isTrue);
  });

  test('an agent nobody has established offers nothing, and says why', () {
    // Two shapes, one answer: an agent missing from the registry, and one
    // present but with no declared modes. Both draw the single explained row
    // rather than a menu of guesses.
    const unestablished = AgentDescriptor(
      id: 'mystery',
      displayName: 'Mystery CLI',
      binaries: AgentBinaries(windows: ['m'], posix: ['m']),
      launch: AgentLaunchSpec(),
    );
    expect(permissionAxisOptionsFor(null), isEmpty);
    expect(permissionAxisOptionsFor(unestablished), isEmpty);

    final reason = unknownAgentReason('Mystery CLI');
    // The sentence names the agent, so the user reads it as a property of that
    // CLI rather than as Karmashala being broken.
    expect(reason, contains('Mystery CLI'));
    expect(reason, contains('its own default'));
    expect(reason, contains('nothing here can govern it'));
  });

  group('what a control calls a selection', () {
    test('one axis is the mode name; two are joined', () {
      final claude = registry.byId(AgentIds.claudeCode)!.launch.permission;
      expect(
        describeSelection(claude, const PermissionSelection({'mode': 'plan'})),
        'Plan mode',
      );
      final two = _twoAxes.launch.permission;
      expect(
        describeSelection(
          two,
          const PermissionSelection({
            'sandbox': 'read-only',
            'approval': 'never',
          }),
        ),
        'Read-only · Never ask',
      );
      // The chip's shorter form, for a control with a third of a window.
      expect(
        describeSelectionShort(
          two,
          const PermissionSelection({
            'sandbox': 'read-only',
            'approval': 'never',
          }),
        ),
        'Read-only · Never',
      );
      final codex = registry.byId(AgentIds.codex)!.launch.permission;
      expect(
        describeSelection(codex, const PermissionSelection({'mode': 'auto'})),
        'Approve for me',
      );
    });

    test('a superseded axis is left out of the name and the detail', () {
      final two = _twoAxes.launch.permission;
      const bypass = PermissionSelection({
        'sandbox': 'bypass-all',
        'approval': 'never',
      });
      expect(describeSelection(two, bypass), 'Bypass approvals and sandbox');
      expect(describeSelectionDetail(two, bypass), isNot(contains('Never')));
    });
  });
}

/// No shipped agent has two axes any more; this one is shaped like Codex's
/// old sandbox and approval flags so the two-axis controls stay held.
const _twoAxes = AgentDescriptor(
  id: 'two-axes',
  displayName: 'Two axes',
  binaries: AgentBinaries(windows: ['t'], posix: ['t']),
  launch: AgentLaunchSpec(
    permission: AgentPermissionSupport.axes(
      evidence: 'synthetic',
      axes: [
        AgentPermissionAxis(
          id: 'sandbox',
          label: 'Sandbox',
          description: '',
          defaultValueId: 'workspace-write',
          values: [
            AgentPermissionValue(
              id: 'read-only',
              label: 'Read-only',
              shortLabel: 'Read-only',
              description: 'Cannot write.',
              arguments: ['--sandbox', 'read-only'],
              permits: PermissionRisk.readOnly,
              evidence: 'synthetic',
            ),
            AgentPermissionValue(
              id: 'workspace-write',
              label: 'Write in the workspace',
              shortLabel: 'Workspace',
              description: 'Writes in the tree.',
              arguments: ['--sandbox', 'workspace-write'],
              permits: PermissionRisk.acceptEdits,
              evidence: 'synthetic',
            ),
            AgentPermissionValue(
              id: 'bypass-all',
              label: 'Bypass approvals and sandbox',
              shortLabel: 'Bypass',
              description: 'Skips everything.',
              arguments: ['--bypass'],
              permits: PermissionRisk.bypass,
              isDangerous: true,
              supersedes: ['approval'],
              evidence: 'synthetic',
            ),
          ],
        ),
        AgentPermissionAxis(
          id: 'approval',
          label: 'Approval policy',
          description: '',
          defaultValueId: 'on-request',
          values: [
            AgentPermissionValue(
              id: 'on-request',
              label: 'Asks when it decides',
              shortLabel: 'On request',
              description: 'The model decides.',
              arguments: ['--ask', 'on-request'],
              permits: PermissionRisk.bypass,
              evidence: 'synthetic',
            ),
            AgentPermissionValue(
              id: 'never',
              label: 'Never ask',
              shortLabel: 'Never',
              description: 'Never asks.',
              arguments: ['--ask', 'never'],
              permits: PermissionRisk.bypass,
              evidence: 'synthetic',
            ),
          ],
        ),
      ],
    ),
  ),
);
