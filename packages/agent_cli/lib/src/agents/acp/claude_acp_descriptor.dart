import '../../permissions/permission_risk.dart';
import '../domain/agent_descriptor.dart';
import '../domain/agent_permission_support.dart';
import '../domain/agent_plan_approval.dart';

const _evidence =
    'Claude Code 2.1.287 in stream-json mode (claude -p --input-format '
    'stream-json --output-format stream-json): the set_permission_mode '
    'control answered plan, default, acceptEdits and, launched with '
    '--allow-dangerously-skip-permissions, bypassPermissions — read off live '
    'processes 2026-10-04';

const _autoEvidence =
    'Claude Code 2.1.296 in stream-json mode, read 2026-10-14: launched with '
    '--permission-mode auto, initialize answered current_permission_mode '
    'auto and system init permissionMode auto; set_permission_mode auto '
    'answered {"mode":"auto"} and a status permissionMode auto; on Haiku 4.5 '
    'it refused "auto mode unavailable for this model" (auto_mode_model), '
    'and a bad mode was refused "must be one of acceptEdits, auto, '
    'bypassPermissions, default, dontAsk, plan"';

/// Claude Code as chat: the person's own `claude` in its stream-json mode
/// (the protocol its Agent SDK speaks), translated to ACP in-process.
///
/// Nothing terminal-shaped is declared — no hooks, screen rules or menus — the
/// protocol carries status, approvals and the conversation. The mode is set
/// over the protocol too, so no permission value puts anything on argv.
const claudeAcpDescriptor = AgentDescriptor(
  id: 'claude-acp',
  chatFormOf: 'claudeCode',
  displayName: 'Claude Code · Chat',
  binaries: AgentBinaries(
    windows: ['claude'],
    posix: ['claude'],
    windowsInstallPaths: [r'%USERPROFILE%\.local\bin\claude.exe'],
  ),
  // The same binary and home as Claude Code in a terminal, so a conversation
  // started in either resumes in the other.
  store: AgentStoreSpec(
    homeDirectoryName: '.claude',
    homeVariable: 'CLAUDE_CONFIG_DIR',
  ),
  // By kind, not title: the adapter and the stream-json bridge title it
  // differently. Either's reject on it is "No, keep planning"; which allow
  // approves is the server's rung rule (AcpLaunchSpec.rungOfOption).
  planApproval: AgentPlanApprovalSupport(
    toolKind: 'switch_mode',
    evidence:
        'read 2026-10-04: claude-agent-acp 0.85.1 ExitPlanModeReporter '
        '{title "Approve Plan", kind switch_mode} and '
        'buildExitPlanModePermissionOptions (allows, then reject "No, keep '
        'planning"); feat/claude-native claude_stream_json_bridge.dart '
        '_canUseTool for ExitPlanMode {title "Ready to code?", kind '
        'switch_mode, rawInput.plan} offering acceptEdits/default/plan',
  ),
  acp: AcpLaunchSpec(
    nativeBridge: AcpNativeBridge.claudeStreamJson,
    // Print mode over stream-json both ways, permission prompts sent to the
    // client on the control channel, streamed text, and bypassPermissions
    // allowed as a mode a person may choose.
    arguments: [
      '-p',
      '--input-format',
      'stream-json',
      '--output-format',
      'stream-json',
      '--verbose',
      '--include-partial-messages',
      '--permission-prompt-tool',
      'stdio',
      '--allow-dangerously-skip-permissions',
    ],
    // MCP servers offer their apps only to a client that can show them;
    // read live from 2.1.346, which advertised the extension with this set
    // and not without.
    environment: {'CLAUDE_CODE_MCP_APPS_HOST': '1'},
    // Hook runs, so a hook's failure or message reaches the chat as a note.
    versionedArguments: [
      AcpVersionedArgument(
        since: '2.1.287',
        arguments: ['--include-hook-events'],
        evidence:
            'claude --help of 2.1.287, read 2026-10-06: "--include-hook-events '
            'Include all hook lifecycle events in the output stream (only '
            'works with --output-format=stream-json)"; the stream then carries '
            'system hook_started/hook_progress/hook_response',
      ),
    ],
    // The adapter's plan-exit ids (0.85.1, PERMISSION_OPTION_ID). The
    // clear-context ones are left out: they also drop the conversation. The
    // stream-json bridge's ids are its mode ids, so it needs none.
    optionModes: {
      'exit-plan-default': 'default',
      'exit-plan-accept-edits': 'acceptEdits',
      'exit-plan-auto': 'auto',
      'exit-plan-bypass': 'bypassPermissions',
    },
    modeNames: {
      PermissionRisk.readOnly: ['plan', 'dontAsk'],
      PermissionRisk.ask: ['default'],
      PermissionRisk.acceptEdits: ['acceptEdits'],
      PermissionRisk.autoRun: ['auto'],
      PermissionRisk.bypass: ['bypassPermissions'],
    },
    // Auto mode's reviewer model screens each action; an ask that gets past
    // it must reach the person, not be allowed by the rung.
    screenedModes: {'auto'},
    authCompletions: {
      'claude-login': AcpAuthCompletion(
        how:
            'Opens a terminal running `claude auth login`; it prints a '
            'sign-in link and finishes when you have signed in.',
        evidence:
            'claude_stream_json_bridge.dart advertises claude-login as a '
            'terminal method running `claude auth login`, and refuses '
            'authenticate (read 2026-10-12)',
      ),
    },
  ),
  launch: AgentLaunchSpec(
    permission: AgentPermissionSupport.axes(
      evidence: _evidence,
      axes: [
        AgentPermissionAxis(
          id: 'mode',
          label: 'Permission mode',
          description: 'How much Claude may do without asking.',
          defaultValueId: 'default',
          values: [
            AgentPermissionValue(
              id: 'plan',
              label: 'Plan mode',
              shortLabel: 'Plan',
              description: 'Plan the work rather than carry it out.',
              arguments: [],
              permits: PermissionRisk.readOnly,
              evidence: _evidence,
            ),
            AgentPermissionValue(
              id: 'dontAsk',
              label: "Don't ask",
              shortLabel: "Don't ask",
              description: 'Anything that would ask is refused instead.',
              arguments: [],
              permits: PermissionRisk.readOnly,
              evidence: _autoEvidence,
            ),
            AgentPermissionValue(
              id: 'default',
              label: 'Ask every time',
              shortLabel: 'Ask',
              description: 'Claude asks before edits and commands.',
              arguments: [],
              permits: PermissionRisk.ask,
              evidence: _evidence,
            ),
            AgentPermissionValue(
              id: 'acceptEdits',
              label: 'Accept edits',
              shortLabel: 'Accept edits',
              description: 'Edits apply without asking; commands still ask.',
              arguments: [],
              permits: PermissionRisk.acceptEdits,
              evidence: _evidence,
            ),
            AgentPermissionValue(
              id: 'auto',
              label: 'Automatic',
              shortLabel: 'Automatic',
              description:
                  'No routine prompts; a reviewer model screens actions. '
                  'Not every model offers it.',
              arguments: [],
              permits: PermissionRisk.autoRun,
              evidence: _autoEvidence,
            ),
            AgentPermissionValue(
              id: 'bypassPermissions',
              label: 'Bypass (full autonomy)',
              shortLabel: 'Bypass',
              description: 'No prompts at all.',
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
  instructionFiles: ['CLAUDE.md'],
);
