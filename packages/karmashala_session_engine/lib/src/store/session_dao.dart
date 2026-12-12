import 'package:karmashala_store/database.dart';
import 'package:agent_cli/process.dart';
import 'package:karmashala_session/session.dart';
import 'package:karmashala_session/launch.dart';
import 'package:karmashala_session/lineage.dart';

import '../domain/session_reads.dart';

/// Data-access for [Session] rows. Hand-written SQL, no codegen.
class SessionDao implements SessionStatusStore {
  SessionDao(this._db);

  final AppDatabase _db;

  /// Inserts a new row. Every row is born here, so its grant to operate
  /// Karmashala is the server's setting now and [session]'s own value is
  /// ignored: no client or launch path supplies it. [write] changes it after.
  void insert(Session session) {
    final operates = _db.readMetadata(kOperateNewSessionsKey) == 'true';
    _db.execute(
      'INSERT INTO sessions '
      '(id, repository_id, agent_installation_id, title, use_worktree, '
      'worktree_environment_id, worktree_path, '
      'working_directory_environment_id, working_directory_path, '
      'status, created_at, '
      'external_session_id, parent_session_id, parent_link_kind, pane_id, '
      'surface, view, permission_mode, model_id, archived_at, worktree_removed_at, '
      'title_by_user, operator_granted) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, '
      '?, ?);',
      [
        session.id,
        session.repositoryId,
        session.agentInstallationId,
        session.title,
        intFromBool(session.useWorktree),
        session.worktree?.environmentId,
        session.worktree?.path,
        session.workingDirectory?.environmentId,
        session.workingDirectory?.path,
        session.status.name,
        isoFromDate(session.createdAt),
        session.externalSessionId,
        session.parentSessionId,
        session.parentLink?.name,
        session.paneId,
        session.surface.name,
        session.view.name,
        session.permissionMode,
        session.modelId,
        session.archivedAt == null ? null : isoFromDate(session.archivedAt!),
        _iso(session.worktreeRemovedAt),
        intFromBool(session.titleByUser),
        intFromBool(operates),
      ],
    );
  }

  /// Inserts the server's bot: [session] with its role and, always, the grant
  /// to operate Karmashala, whatever the global setting says. The store's own
  /// unique index keeps it to one unarchived row, and throws on a second. Only
  /// the bot service calls this; nothing a client sends reaches it.
  void insertBot(Session session) => _db.transaction(() {
    _insertLinked(session);
    _db.execute(
      'UPDATE sessions SET role = ?, operator_granted = 1 WHERE id = ?;',
      [kSessionRoleBot, session.id],
    );
  });

  /// Inserts [session] and links its repository as the primary one, in one
  /// transaction: a row no list can place must not be left behind.
  void insertWithPrimaryRepository(Session session) =>
      _db.transaction(() => _insertLinked(session));

  void _insertLinked(Session session) {
    insert(session);
    _db.execute(
      'INSERT INTO session_repositories (session_id, repository_id, role) '
      "VALUES (?, ?, 'primary') "
      'ON CONFLICT(session_id, repository_id) DO NOTHING;',
      [session.id, session.repositoryId],
    );
  }

  /// Writes every column a client may change — the server's write of a
  /// patched row it read a moment before, in the same synchronous step, so no
  /// newer write can fall between the read and this.
  void write(Session session) {
    _db.execute(
      'UPDATE sessions SET title = ?, title_by_user = ?, use_worktree = ?, '
      'worktree_environment_id = ?, worktree_path = ?, '
      'working_directory_environment_id = ?, working_directory_path = ?, '
      'status = ?, external_session_id = ?, pane_id = ?, view = ?, '
      'permission_mode = ?, model_id = ?, archived_at = ?, worktree_removed_at = ?, '
      'operator_granted = CASE WHEN role = ? THEN 1 ELSE ? END WHERE id = ?;',
      [
        session.title,
        intFromBool(session.titleByUser),
        intFromBool(session.useWorktree),
        session.worktree?.environmentId,
        session.worktree?.path,
        session.workingDirectory?.environmentId,
        session.workingDirectory?.path,
        session.status.name,
        session.externalSessionId,
        session.paneId,
        session.view.name,
        session.permissionMode,
        session.modelId,
        session.archivedAt == null ? null : isoFromDate(session.archivedAt!),
        _iso(session.worktreeRemovedAt),
        kSessionRoleBot,
        intFromBool(session.operatorGranted),
        session.id,
      ],
    );
    _followActiveSpan(session.id, session.externalSessionId);
  }

  /// Updates the mutable fields of a session (title, worktree, status).
  void update(Session session) {
    _db.execute(
      'UPDATE sessions SET title = ?, use_worktree = ?, '
      'worktree_environment_id = ?, worktree_path = ?, status = ? '
      'WHERE id = ?;',
      [
        session.title,
        intFromBool(session.useWorktree),
        session.worktree?.environmentId,
        session.worktree?.path,
        session.status.name,
        session.id,
      ],
    );
  }

  /// Records the directory this session's agent runs in. Its own statement so
  /// it can never touch `worktree`, which drives the archive service's remove.
  void updateWorkingDirectory(String id, EnvironmentPath? directory) {
    _db.execute(
      'UPDATE sessions SET working_directory_environment_id = ?, '
      'working_directory_path = ? WHERE id = ?;',
      [directory?.environmentId, directory?.path, id],
    );
  }

  /// Renames session [id]. [byUser] records that the *user* chose this name,
  /// which is what stops the CLI rename sync ever replacing it.
  void updateTitle(String id, String title, {bool byUser = false}) {
    _db.execute(
      'UPDATE sessions SET title = ?, title_by_user = ? WHERE id = ?;',
      [title, intFromBool(byUser), id],
    );
  }

  /// Updates only the [status] of session [id].
  @override
  void updateStatus(String id, SessionStatus status) {
    // A row that runs again is awake: every start writes a live status here.
    _db.execute(
      status.claimsLive
          ? 'UPDATE sessions SET status = ?, asleep_at = NULL WHERE id = ?;'
          : 'UPDATE sessions SET status = ? WHERE id = ?;',
      [status.name, id],
    );
  }

  /// Records that the server put this session's idle agent to sleep at [at]
  /// ([Session.asleepAt]); its next start clears it ([updateStatus]).
  void markAsleep(String id, DateTime at) {
    _db.execute('UPDATE sessions SET asleep_at = ? WHERE id = ?;', [
      isoFromDate(at),
      id,
    ]);
  }

  /// Records that session [id]'s agent was seen active at [at]
  /// ([Session.lastActiveAt]). Only ever forward: an older reading — a source
  /// that lags, a status replayed after a restart — leaves the row alone.
  /// Whether the row moved.
  bool recordLastActive(String id, DateTime at) {
    final current = getById(id);
    if (current == null) return false;
    final known = current.lastActiveAt;
    if (known != null && !at.isAfter(known)) return false;
    _db.execute('UPDATE sessions SET last_active_at = ? WHERE id = ?;', [
      isoFromDate(at),
      id,
    ]);
    return true;
  }

  /// Records which pane a session's PTY is in. Separate from [update] because
  /// it is written once, when the pane is created, and never as part of an edit.
  void updatePaneId(String id, String? paneId) {
    _db.execute('UPDATE sessions SET pane_id = ? WHERE id = ?;', [paneId, id]);
  }

  /// Flips which of the two views a session is drawn in. Deliberately its own
  /// statement: a view change must never be able to touch anything else.
  void updateView(String id, SessionView view) {
    _db.execute('UPDATE sessions SET view = ? WHERE id = ?;', [view.name, id]);
  }

  static String? _iso(DateTime? at) => at == null ? null : isoFromDate(at);

  /// Records that this session was archived (hidden). Nothing here deletes.
  void markArchived(String id, DateTime at) {
    _db.execute('UPDATE sessions SET archived_at = ? WHERE id = ?;', [
      isoFromDate(at),
      id,
    ]);
  }

  /// Records the permission mode chosen for this session. Null is a *value*
  /// here, not a missing argument: a user must be able to go back to it.
  void updatePermissionMode(String id, String? mode) {
    _db.execute('UPDATE sessions SET permission_mode = ? WHERE id = ?;', [
      mode,
      id,
    ]);
  }

  /// Records the model chosen for this session, or `null` to follow the
  /// default. `''` normalises to null — only one of them reads back as "none".
  void updateModel(String id, String? modelId) {
    _db.execute('UPDATE sessions SET model_id = ? WHERE id = ?;', [
      modelId == null || modelId.isEmpty ? null : modelId,
      id,
    ]);
  }

  /// The parent of [id], or `null` for a root session or an unknown id. One
  /// column, one row — this is the read `SessionDepth` walks, so it stays cheap.
  @override
  String? parentOf(String id) {
    final rows = _db.query(
      'SELECT parent_session_id FROM sessions WHERE id = ?;',
      [id],
    );
    return rows.isEmpty ? null : rows.first['parent_session_id'] as String?;
  }

  /// Sessions naming [id] as their parent, oldest first — spawned, handed off
  /// and forked alike; the caller reads [Session.parentLink] to tell them apart.
  @override
  List<Session> childrenOf(String id) {
    final rows = _db.query(
      'SELECT * FROM sessions WHERE parent_session_id = ? '
      'ORDER BY created_at, id;',
      [id],
    );
    return rows.map(_fromRow).toList();
  }

  /// Unlinks row [id] from its parent — a detach: it becomes a root session,
  /// and nothing on it but the link moves.
  void clearParent(String id) => _db.execute(
    'UPDATE sessions SET parent_session_id = NULL, parent_link_kind = NULL '
    'WHERE id = ?;',
    [id],
  );

  /// Links row [id] under [parentId] as [link] — an attach: nothing else on
  /// the row moves.
  void setParent(String id, String parentId, SessionLink link) => _db.execute(
    'UPDATE sessions SET parent_session_id = ?, parent_link_kind = ? '
    'WHERE id = ?;',
    [parentId, link.name, id],
  );

  /// Points row [id] at another agent and that agent's conversation (null for
  /// a new one) — a switch in place. Nothing else on the row moves.
  void switchAgent(
    String id, {
    required String installationId,
    required String? externalSessionId,
  }) {
    _db.execute(
      'UPDATE sessions SET agent_installation_id = ?, external_session_id = ? '
      'WHERE id = ?;',
      [installationId, externalSessionId, id],
    );
  }

  void updateExternalSessionId(String id, String externalSessionId) {
    _db.execute('UPDATE sessions SET external_session_id = ? WHERE id = ?;', [
      externalSessionId,
      id,
    ]);
    _followActiveSpan(id, externalSessionId);
  }

  /// A switched session's active span names the conversation its row names:
  /// an agent that announces its id after starting is learnt here.
  void _followActiveSpan(String id, String? externalSessionId) {
    if (externalSessionId == null || externalSessionId.isEmpty) return;
    _db.execute(
      'UPDATE session_agent_spans SET external_session_id = ? '
      'WHERE session_id = ? AND seq = (SELECT MAX(seq) FROM '
      'session_agent_spans WHERE session_id = ?);',
      [externalSessionId, id, id],
    );
  }

  @override
  Session? getById(String id) {
    final rows = _db.query('SELECT * FROM sessions WHERE id = ?;', [id]);
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  /// Sessions hosted by any of [paneIds], oldest first. The pane index keeps
  /// this proportional to that tab's panes, not to every session ever opened.
  @override
  List<Session> getByPaneIds(Iterable<String> paneIds) {
    final ids = paneIds.toSet().toList();
    if (ids.isEmpty) return const [];
    final placeholders = List.filled(ids.length, '?').join(', ');
    final rows = _db.query(
      'SELECT * FROM sessions WHERE pane_id IN ($placeholders) '
      'ORDER BY created_at, id;',
      ids,
    );
    return rows.map(_fromRow).toList();
  }

  /// paneId → the session standing in it, for every placed row at once: one
  /// statement over the pane index, so one pane's answer cannot wake the others.
  @override
  Map<String, String> paneSessionIds() {
    final rows = _db.query(
      'SELECT id, pane_id FROM sessions WHERE pane_id IS NOT NULL '
      'ORDER BY created_at, id;',
    );
    final byPane = <String, String>{};
    for (final row in rows) {
      byPane.putIfAbsent(row['pane_id']! as String, () => row['id']! as String);
    }
    return byPane;
  }

  /// sessionId → the repository it targets, for every row at once. Taken off
  /// [getAll] it decoded twenty-one columns and an ISO date to read two.
  @override
  Map<String, String> repositoryIdsById() {
    final rows = _db.query('SELECT id, repository_id FROM sessions;');
    return {
      for (final row in rows)
        row['id']! as String: row['repository_id']! as String,
    };
  }

  /// Every row whose status still claims something is running, oldest first.
  /// The words come from [SessionStatus.claimsLive], so a seventh is swept too.
  @override
  List<Session> getClaimingLive() {
    final names = [
      for (final status in SessionStatus.values)
        if (status.claimsLive) status.name,
    ];
    final placeholders = List.filled(names.length, '?').join(', ');
    final rows = _db.query(
      'SELECT * FROM sessions WHERE status IN ($placeholders) '
      'ORDER BY created_at, id;',
      names,
    );
    return rows.map(_fromRow).toList();
  }

  /// Every row recording the CLI conversation [externalSessionId], **newest
  /// first**: the column has no `UNIQUE` constraint, so duplicates are real.
  @override
  List<Session> getAllByExternalSessionId(String externalSessionId) {
    final rows = _db.query(
      'SELECT * FROM sessions WHERE external_session_id = ? '
      'ORDER BY created_at DESC, id DESC;',
      [externalSessionId],
    );
    return rows.map(_fromRow).toList();
  }

  /// The most recently started row for [externalSessionId], or `null`. A caller
  /// that needs the *running* one must scan them all — any of them may be it.
  @override
  Session? getByExternalSessionId(String externalSessionId) {
    final rows = _db.query(
      'SELECT * FROM sessions WHERE external_session_id = ? '
      'ORDER BY created_at DESC, id DESC LIMIT 1;',
      [externalSessionId],
    );
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  @override
  List<Session> getAll() {
    final rows = _db.query('SELECT * FROM sessions ORDER BY created_at, id;');
    return rows.map(_fromRow).toList();
  }

  /// Every row a person may see, oldest first: [getAll] without the bot. A
  /// reader that lists sessions for people or agents reads this; one that
  /// keeps the server running reads [getAll], and says why it may.
  List<Session> getPublic() {
    final rows = _db.query(
      'SELECT * FROM sessions WHERE role IS NULL ORDER BY created_at, id;',
    );
    return rows.map(_fromRow).toList();
  }

  /// [getClaimingLive] without the bot, which neither holds a slot nor counts
  /// for anything unattended.
  List<Session> getClaimingLivePublic() => [
    for (final row in getClaimingLive())
      if (!row.isBot) row,
  ];

  /// The server's bot: its one unarchived row, or null before the first
  /// message and after a clear.
  Session? bot() {
    final rows = _db.query(
      'SELECT * FROM sessions WHERE role = ? AND archived_at IS NULL LIMIT 1;',
      [kSessionRoleBot],
    );
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  /// Every bot row there has been, a cleared one's too: they stay hidden.
  Set<String> botIds() => {
    for (final row in _db.query('SELECT id FROM sessions WHERE role = ?;', [
      kSessionRoleBot,
    ]))
      row['id']! as String,
  };

  /// All external session IDs currently held by active sessions. Projects one
  /// column instead of deserializing full session objects.
  @override
  Set<String> heldExternalSessionIds({String? excludingSessionId}) {
    final results = excludingSessionId == null
        ? _db.query(
            'SELECT external_session_id FROM sessions '
            "WHERE external_session_id IS NOT NULL AND external_session_id != '';",
          )
        : _db.query(
            'SELECT external_session_id FROM sessions '
            'WHERE id != ? '
            "AND external_session_id IS NOT NULL AND external_session_id != '';",
            [excludingSessionId],
          );
    return {
      for (final row in results)
        if (row['external_session_id'] is String)
          row['external_session_id'] as String,
    };
  }

  /// Active, non-archived sessions that have an external session ID and
  /// whose title was not typed by the user, waiting for title synchronization.
  @override
  List<Session> getWaitingForTitleSync() {
    final rows = _db.query(
      'SELECT * FROM sessions WHERE archived_at IS NULL AND title_by_user = 0 '
      "AND external_session_id IS NOT NULL AND external_session_id != '' "
      'ORDER BY created_at, id;',
    );
    return rows.map(_fromRow).toList();
  }

  /// Active, non-archived sessions that are still waiting for an external
  /// session ID. Never the bot: it runs over a protocol and its agent names
  /// its conversation, so a folder's history is not its to adopt.
  @override
  List<Session> getUnattributed() {
    final rows = _db.query(
      'SELECT * FROM sessions WHERE archived_at IS NULL AND role IS NULL '
      "AND (external_session_id IS NULL OR external_session_id = '') "
      'ORDER BY created_at, id;',
    );
    return rows.map(_fromRow).toList();
  }

  /// The rows named by [ids], oldest first, in one indexed query. For callers
  /// reaching for [getAll] only to build a lookup map; a scan costs every row.
  @override
  List<Session> getByIds(Iterable<String> ids) {
    final unique = ids.toSet().toList();
    if (unique.isEmpty) return const [];
    final placeholders = List.filled(unique.length, '?').join(', ');
    final rows = _db.query(
      'SELECT * FROM sessions WHERE id IN ($placeholders) '
      'ORDER BY created_at, id;',
      unique,
    );
    return rows.map(_fromRow).toList();
  }

  /// How many sessions sit under [repositoryIds], and how many are running, in
  /// **one statement that decodes no session at all**. A header never names one.
  @override
  ({int sessions, int running}) countsByRepositories(
    Iterable<String> repositoryIds,
  ) {
    final ids = repositoryIds.toSet().toList();
    if (ids.isEmpty) return (sessions: 0, running: 0);
    final placeholders = List.filled(ids.length, '?').join(', ');
    final row = _db.query(
      'SELECT COUNT(*) AS total, '
      'COALESCE(SUM(CASE WHEN status = ? THEN 1 ELSE 0 END), 0) AS running '
      'FROM sessions WHERE repository_id IN ($placeholders);',
      [SessionStatus.running.name, ...ids],
    ).first;
    return (
      sessions: (row['total'] as int?) ?? 0,
      running: (row['running'] as int?) ?? 0,
    );
  }

  /// Sessions targeting [repositoryId].
  @override
  List<Session> getByRepository(String repositoryId) {
    final rows = _db.query(
      'SELECT * FROM sessions WHERE repository_id = ? ORDER BY created_at, id;',
      [repositoryId],
    );
    return rows.map(_fromRow).toList();
  }

  void delete(String id) {
    _db.execute('DELETE FROM sessions WHERE id = ?;', [id]);
  }

  static SessionSurface _surfaceFrom(String? value) {
    for (final surface in SessionSurface.values) {
      if (surface.name == value) return surface;
    }
    return SessionSurface.external;
  }

  static SessionView _viewFrom(String? value) {
    for (final view in SessionView.values) {
      if (view.name == value) return view;
    }
    return SessionView.terminal;
  }

  /// The row's lifecycle word, or [SessionStatus.unknown] for one this build
  /// cannot read — rather than one bad word throwing the whole `SELECT` away.
  static SessionStatus _statusFrom(String? value) {
    for (final status in SessionStatus.values) {
      if (status.name == value) return status;
    }
    return SessionStatus.unknown;
  }

  Session _fromRow(Map<String, Object?> row) {
    final worktreeEnv = row['worktree_environment_id'] as String?;
    final worktreePath = row['worktree_path'] as String?;
    final cwdEnv = row['working_directory_environment_id'] as String?;
    final cwdPath = row['working_directory_path'] as String?;
    return Session(
      id: row['id']! as String,
      repositoryId: row['repository_id']! as String,
      agentInstallationId: row['agent_installation_id']! as String,
      title: row['title']! as String,
      useWorktree: boolFromInt(row['use_worktree']),
      worktree: (worktreeEnv != null && worktreePath != null)
          ? EnvironmentPath(environmentId: worktreeEnv, path: worktreePath)
          : null,
      // Both halves or nothing: half a location is not one, and a path with no
      // environment is the bare string this codebase refuses to store.
      workingDirectory: (cwdEnv != null && cwdPath != null)
          ? EnvironmentPath(environmentId: cwdEnv, path: cwdPath)
          : null,
      status: _statusFrom(row['status'] as String?),
      createdAt: dateFromIso(row['created_at']),
      externalSessionId: row['external_session_id'] as String?,
      parentSessionId: row['parent_session_id'] as String?,
      parentLink: SessionLink.parse(row['parent_link_kind'] as String?),
      paneId: row['pane_id'] as String?,
      // Parsed by name with a fallback rather than `values.byName`, which
      // throws and used to make a fourth agent's rows unreadable (Loop 30).
      surface: _surfaceFrom(row['surface'] as String?),
      view: _viewFrom(row['view'] as String?),
      // Kept verbatim rather than parsed: since v35 this is the agent's own
      // vocabulary, and a DAO that "validated" it would throw the row away.
      permissionMode: row['permission_mode'] as String?,
      modelId: row['model_id'] as String?,
      archivedAt: row['archived_at'] == null
          ? null
          : dateFromIso(row['archived_at']),
      worktreeRemovedAt: row['worktree_removed_at'] == null
          ? null
          : dateFromIso(row['worktree_removed_at']),
      titleByUser: boolFromInt(row['title_by_user']),
      operatorGranted: ((row['operator_granted'] as int?) ?? 0) != 0,
      role: row['role'] as String?,
      asleepAt: row['asleep_at'] == null ? null : dateFromIso(row['asleep_at']),
      lastActiveAt: row['last_active_at'] == null
          ? null
          : dateFromIso(row['last_active_at']),
    );
  }
}
