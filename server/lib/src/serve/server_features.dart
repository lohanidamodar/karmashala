import 'package:karmashala_data_protocol/karmashala_data_protocol.dart'
    show
        AgentsToolAccessSet,
        AgentsTrustRegisteredProjectsSet,
        BotOpen,
        McpAppOpen,
        SessionMentionGrant,
        SessionsOperateByDefaultSet;

/// What this server announces in `welcome.features`, the one place a client
/// learns what it serves beyond the protocol number (spec §3.2 rule 3).
///
/// Additive and named: a feature is added here in the same commit that serves
/// it, and never removed while a deployed client may still ask for it.
const Set<String> kServerFeatures = <String>{
  // `sessions.transcript` pages, `.watch`/`.unwatch` and the
  // `transcriptChanged` notice (Stage 0 step 5).
  'sessions.transcript',
  // A switched companion link whose socket dropped is kept for
  // `kHostLinkResumeGrace` and taken back by a `link.resume` (Stage 0 step 16).
  'link.resume',
  // A switched link may `link.resume` onto a second socket while the first
  // still carries it — relay to LAN, make-before-break — and what was in
  // flight on the first is taken or dropped as a copy (Stage 0 step 18).
  'link.promote',
  // An empty sealed frame on a switched link is answered with one, so an
  // idle desktop can tell a half-open socket from a quiet one (step 18).
  'link.keepalive',
  // `sessions.transcript.subagent`: a delegate's turns (Stage 0 step 6).
  'sessions.transcript.subagent',
  // ...named by a background agent's id (`agentId`), for a client with no
  // path for it.
  'sessions.transcript.subagent.agentId',
  // Readers of a record's raw lines, run on the server (Stage 0 step 7).
  'sessions.rewindPoints',
  // `sessions.rewind`: a session put back to before one of the person's
  // messages — its files, its conversation, or both (round 64).
  'sessions.rewind',
  'sessions.changedFiles',
  'sessions.openQuestion',
  // `sessions.transcript` answers `digest` when asked (the plan and open
  // calls before a client's window), and `sessions.transcript.turns` pages a
  // record's turns as text only, for export and recap (Stage 0 step 8).
  'sessions.transcript.digest',
  'sessions.transcript.turns',
  // `sessions.stats`: sessions' counts in one batched request, and an agent's
  // lifetime totals (Stage 0 step 9).
  'sessions.stats',
  // `sessions.media`: a session's pictures, extracted here; their bytes come
  // through `files.read` (Stage 0 step 10).
  'sessions.media',
  // `files.upload.abort`: a cancelled upload's staged part is deleted at
  // once, not when the link closes.
  'files.upload.abort',
  // An approval may carry `ask`, the prompt it answers, and is refused when
  // the prompt open now is another (Stage 2 step 1).
  'prompt.answer.ask',

  // `sessions.send` and `sessions.interrupt`: a client's chat sends and Stop,
  // typed here as host keys, once per `requestId` (Stage 2 step 2).
  'sessions.send',
  'sessions.interrupt',
  // `sessions.detach`: a sub-session unlinked from its parent, nothing
  // delivered between them after.
  'sessions.detach',
  // `sessions.attach`: a top-level session linked under a parent, reporting
  // to it when it finishes.
  'sessions.attach',

  // `quickAccess.*`: folders pinned to every file browser, kept here for
  // every client and greeted with `quickAccessChanged`.
  'quickAccess',

  // Sessions whose agent speaks ACP: the server owns the process and the
  // conversation, which `sessions.transcript` serves from its own rows
  // (ACP design, C3).
  'acpSessions',
  // `sessions.send` to an ACP session nothing runs resumes it here and sends
  // the message as its first turn, answering `resumed` and any notice.
  'sessions.send.resumes',
  // `sessions.send` while a turn runs is queued here and delivered one per
  // turn; `sessions.queue.*` lists, edits and cancels, told by
  // `sessionQueueChanged`.
  'sessions.queue',
  // `sessions.queue.sendNext`, a pause after Stop or End, and the hold told
  // on each queued message.
  'sessions.queue.control',
  // `sessions.queue.sendNow`, `.sendAll` and `.pause`: one message or all of
  // them sent at once, and the queue paused at a person's word.
  'sessions.queue.manage',
  // `sessions.setMode` and `.setConfigOption`: an ACP session's mode and
  // options, as its agent announces them.
  'sessions.setMode',
  'sessions.setConfigOption',
  // `sessions.setModel`: a session's model, recorded and — where this server
  // runs it in a terminal — typed into it at its prompt, or after its turn.
  'sessions.setModel',
  // `acpAgents.list`, `.put`, `.delete`: the ACP agents a person adds;
  // `acpAgents.install`: one the registry ships as an archive, installed here.
  'acpAgents',
  'acpAgents.install',
  // `acpAuth.*`: an ACP agent's login methods, chosen and remembered here.
  'acpAuth',
  // `sessions.subagents`: a session's subagents and child sessions, each
  // with its state, timing, tokens and last answer.
  'sessions.subagents',
  // Each child session entry carries its own child sessions (`children`):
  // the lineage as a tree.
  'sessions.subagents.tree',
  // `sessions.switchAgent`: a session's agent switched in place, the same row
  // and chat, told as `sessionAgentChanged`; its transcript tags each row's
  // agent and marks each switch with an `agentSwitch` row.
  'sessions.switchAgent',
  // `sessions.switchForm`: a session moved between its agent's terminal and
  // chat on the same row and conversation, told as `sessionAgentChanged`.
  'sessions.switchForm',
  // `artifacts.*`: what agents showed in their threads, their revisions
  // and content, and the `artifactChanged` change.
  'artifacts',
  // `terminals.running` and `terminals.stopProcess`: what the server runs,
  // with its ports, and stopping a process a pane started.
  'terminals.running',
  // Webhooks: an automation started by a call to its relay URL, saved with
  // `automations.save`; `webhooks.rotate`, `webhooks.status` and the
  // `webhookCallRecorded` change.
  'automations.webhooks',
  // `automations.runNow` and `automationRuns.cancel`: a run a person starts
  // or stops, gated like any other and recorded as started by Run now.
  'automations.runNow',
  // `automationRuns.page`: runs older than a client's copy, a page at a time.
  'automations.runsPage',
  // An automation's `command` first step and its `folder`, a run's
  // `exitCode` and `output`, and `automations.tryCommand`.
  'automations.commands',
  // `projects.createFromFolder` takes `createFolder`, `initGit` and
  // `scan: false`: a missing folder made, and the root recorded alone.
  'projects.createFolder',
  // `activity.range` and `activityAppended`: the log the Timeline draws.
  'activity',
  // Concurrency limits: `sessions.capacity`, `sessions.waitStartAnyway`,
  // `sessions.waitCancel`, `capacityChanged`, and a start's `wait`.
  'sessions.capacity',
  // `sessions.operateByDefault.set` and `operateByDefaultChanged`: the server's
  // "Let new sessions operate Karmashala", applied as each row is inserted.
  SessionsOperateByDefaultSet.feature,
  // `agents.trustRegisteredProjects.set` and `trustRegisteredProjectsChanged`:
  // the server's "Trust registered projects for agents", on by default.
  AgentsTrustRegisteredProjectsSet.feature,
  // `agents.toolAccess.set` and `toolAccessChanged`: which operator tool
  // groups a session may use without Operate Karmashala, globally and per
  // project.
  AgentsToolAccessSet.feature,
  // `sessions.mentions.grant`, `.revoke` and `mentionGrantsChanged`: a
  // person's `@ask:` mention lets the session they sent it to message the
  // session named, and hear its answers back (PROJECT.md §24).
  SessionMentionGrant.feature,
  // `bot.*` and the `bot…Changed` changes: the server's one hidden
  // conversation, its agent, Clear conversation and its approvals. A session
  // it started reaches a client with no parent and `viaBot` (PROJECT.md §26).
  BotOpen.feature,
  // `mcpApps.open`: the MCP App a finished chat call offers (a transcript
  // tool's `app`), served on loopback for this machine's browser.
  McpAppOpen.feature,
};
