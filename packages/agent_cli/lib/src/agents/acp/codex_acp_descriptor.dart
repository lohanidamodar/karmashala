import '../../permissions/permission_risk.dart';
import '../domain/agent_descriptor.dart';
import '../domain/agent_permission_support.dart';
import '../domain/agent_plan_approval.dart';

const _evidence =
    'codexAppServer bridge: modes read-only, workspace-write, '
    'agent-full-access (the codex-acp adapter\'s ids) as approval policy and '
    'sandbox on codex-cli 0.160.0 app-server, 2026-10-04; auto as '
    'on-request + workspaceWrite + approvalsReviewer auto_review '
    '(ApprovalsReviewer in its generate-ts schema, 2026-10-14). Named as '
    'Codex names them, 2026-12-02: the Codex app 26.1120 '
    'composer.permissionsDropdown "Ask for approval" (auto: workspaceWrite '
    '+ on-request), "Approve for me" (guardian-approvals: reviewer '
    'guardian_subagent), "Full access" (dangerFullAccess + never); '
    'codex-cli 0.166.0 /permissions "Read Only"; generate-ts 0.166.0 '
    'ApprovalsReviewer = user | auto_review | guardian_subagent';

/// Codex's chat: the person's own `codex app-server`, translated to ACP
/// in-process, so it shares the terminal Codex's login and threads.
/// Terminal-shaped rules are deliberately absent; the mode is set over the
/// protocol.
const codexAcpDescriptor = AgentDescriptor(
  id: 'codex-acp',
  chatFormOf: 'codex',
  displayName: 'Codex CLI · Chat',
  binaries: AgentBinaries(
    windows: ['codex'],
    posix: ['codex'],
    windowsInstallPaths: [
      r'%LOCALAPPDATA%\Programs\OpenAI\Codex\bin\codex.exe',
    ],
  ),
  store: AgentStoreSpec(
    homeDirectoryName: '.codex',
    homeVariable: 'CODEX_HOME',
  ),
  planApproval: AgentPlanApprovalSupport(
    toolKind: 'switch_mode',
    evidence:
        'read 2026-10-14: codex-cli 0.160.0 TUI strings "Implement this '
        'plan?" / "Yes, implement this plan" / "No, stay in Plan mode" and '
        'its follow-up "Implement the plan."; the app-server sends no such '
        'request, so codex_app_server_bridge.dart asks it {title "Implement '
        'this plan?", kind switch_mode, rawInput.plan} when a Plan turn ends '
        'with a plan item, its yeses the writing modes',
  ),
  acp: AcpLaunchSpec(
    arguments: ['app-server'],
    nativeBridge: AcpNativeBridge.codexAppServer,
    // Plan is offered only in the session (when collaborationMode/list
    // lists it), never at launch: a rung picks read-only before it.
    modeNames: {
      PermissionRisk.readOnly: ['read-only', 'plan'],
      PermissionRisk.ask: ['workspace-write'],
      PermissionRisk.acceptEdits: ['workspace-write'],
      PermissionRisk.autoRun: ['auto'],
      PermissionRisk.bypass: ['agent-full-access'],
    },
    // Approve for me routes Codex's asks to its own reviewer
    // (`approvalsReviewer: auto_review`); an ask that still reaches the
    // client is the person's.
    screenedModes: {'auto'},
    authCompletions: {
      'chatgpt': AcpAuthCompletion(
        how:
            'Codex gives a ChatGPT sign-in link; finish it in a browser on '
            'the machine Codex runs on, which it returns to.',
        evidence:
            'codex_app_server_bridge.dart: account/login/start answers an '
            'authUrl, said on stderr, and account/login/completed ends it '
            '(codex-cli 0.160.0, read 2026-10-12)',
      ),
    },
    terminalLogin: AcpTerminalLogin(
      name: 'Sign in with a device code',
      arguments: ['login', '--device-auth'],
      how:
          'Opens a terminal running `codex login --device-auth`: a link '
          'and a code you can use from any browser.',
      evidence: 'codex login --help, codex-cli 0.160.0, 2026-10-12',
    ),
  ),
  launch: AgentLaunchSpec(
    permission: AgentPermissionSupport.axes(
      evidence: _evidence,
      // Codex's old Agent mode (never, inside the workspace sandbox) is gone
      // from its choices; its TUI called the default "Identical to Agent
      // mode", so a session that chose it keeps its sandbox and asks.
      legacyAliases: {'mode=agent': 'mode=workspace-write'},
      axes: [
        AgentPermissionAxis(
          id: 'mode',
          label: 'Permissions',
          description: 'What Codex may do without asking you.',
          defaultValueId: 'workspace-write',
          values: [
            AgentPermissionValue(
              id: 'read-only',
              label: 'Read only',
              shortLabel: 'Read only',
              description:
                  'Reads workspace files. Asks before editing or using the '
                  'internet.',
              arguments: [],
              permits: PermissionRisk.readOnly,
              evidence: _evidence,
            ),
            AgentPermissionValue(
              id: 'workspace-write',
              label: 'Ask for approval',
              shortLabel: 'Ask',
              description:
                  'Edits and runs commands in the workspace. Asks before '
                  'editing other files or using the internet.',
              arguments: [],
              permits: PermissionRisk.acceptEdits,
              evidence: _evidence,
            ),
            AgentPermissionValue(
              id: 'auto',
              label: 'Approve for me',
              shortLabel: 'Approve for me',
              description:
                  'Same workspace limits. Codex\'s auto-reviewer approves or '
                  'denies what it would ask; only actions it finds unsafe '
                  'reach you.',
              arguments: [],
              permits: PermissionRisk.autoRun,
              evidence: _evidence,
            ),
            AgentPermissionValue(
              id: 'agent-full-access',
              label: 'Full access',
              shortLabel: 'Full access',
              description:
                  'No sandbox and no approvals: any file on the computer and '
                  'the internet.',
              arguments: [],
              permits: PermissionRisk.bypass,
              isDangerous: true,
              evidence: _evidence,
            ),
          ],
        ),
      ],
    ),
  ),
  instructionFiles: ['AGENTS.md'],
);
