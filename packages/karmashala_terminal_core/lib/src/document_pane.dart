/// A pane the workbench draws itself, with no process behind it. **The id is
/// the whole model**: a prefixed pane id survives being written to disk.
library;

/// The prefix every document pane id carries.
const String kDocumentPanePrefix = 'document:';

/// The one document there is: the Settings page, as a tab. A constant rather
/// than a generated id, because there is one Settings tab and finding it is
/// "is this pane it?".
const String kSettingsPaneId = '${kDocumentPanePrefix}settings';

/// What a document pane stores in `profile_id`, where a shell stores the
/// profile it would be relaunched with. Resolves to no profile on purpose:
/// restore rebuilds a document without one.
const String kDocumentProfileId = 'document';

/// Whether [paneId] names a pane the workbench draws itself.
bool isDocumentPane(String paneId) => paneId.startsWith(kDocumentPanePrefix);

/// Whether [paneId] is the Settings document.
bool isSettingsPane(String paneId) => paneId == kSettingsPaneId;

/// The Devices pane as a tab: this machine's phones and emulators. One, like
/// Settings — the devices are the machine's, not the tab's.
const String kDevicePaneId = '${kDocumentPanePrefix}device';

/// Whether [paneId] is the Devices document.
bool isDevicePane(String paneId) => paneId == kDevicePaneId;

/// The Usage page as a tab (spec §5): every account's quota over time and
/// where the tokens went. One, like Settings — it is a view of the accounts,
/// which the whole app shares, so a second tab would only disagree with it.
const String kUsagePaneId = '${kDocumentPanePrefix}usage';

/// Whether [paneId] is the Usage document.
bool isUsagePane(String paneId) => paneId == kUsagePaneId;

/// The Stores page as a tab: every app's standing on the App Store and Google
/// Play. One, like Usage — it is a view of the account's apps.
const String kStoresPaneId = '${kDocumentPanePrefix}stores';

/// Whether [paneId] is the Stores document.
bool isStoresPane(String paneId) => paneId == kStoresPaneId;

/// The live log tail as a tab: the app's own log, and this machine's server
/// log. One, like Stores — both are the machine's, not the tab's.
const String kLogsPaneId = '${kDocumentPanePrefix}logs';

/// Whether [paneId] is the Logs document.
bool isLogsPane(String paneId) => paneId == kLogsPaneId;

/// The Overview as a tab: every project's sessions at a glance, as a Board or
/// a Timeline. One, like Usage — it is a view of the whole workspace.
const String kOverviewPaneId = '${kDocumentPanePrefix}overview';

/// Whether [paneId] is the Overview document.
bool isOverviewPane(String paneId) => paneId == kOverviewPaneId;

/// Everything Karmashala runs, with its ports, as a tab. One, like Logs —
/// it is a view of the server's processes, not the tab's.
const String kRunningPaneId = '${kDocumentPanePrefix}running';

/// Whether [paneId] is the Running document.
bool isRunningPane(String paneId) => paneId == kRunningPaneId;

/// Automations as a tab: every automation, its runs and the scheduled resumes.
/// One, like Running — they are the workspace's, not the tab's.
const String kAutomationsPaneId = '${kDocumentPanePrefix}automations';

/// Whether [paneId] is the Automations document.
bool isAutomationsPane(String paneId) => paneId == kAutomationsPaneId;

/// The prefix an open file's pane id carries. The host path follows it: the id
/// is the whole model, so restore rebuilds the buffer by reading that file.
const String kEditorPanePrefix = '${kDocumentPanePrefix}file:';

/// The pane id for the file at [hostPath].
String editorPaneId(String hostPath) => '$kEditorPanePrefix$hostPath';

/// The host path [paneId] names, or null when it is not an editor pane.
String? editorPanePath(String paneId) {
  if (!paneId.startsWith(kEditorPanePrefix)) return null;
  final path = paneId.substring(kEditorPanePrefix.length);
  return path.isEmpty ? null : path;
}

/// Whether [paneId] is an open file.
bool isEditorPane(String paneId) => editorPanePath(paneId) != null;

/// The prefix a note's pane id carries. The note id follows it, so restore
/// reopens the note by reading it from the store.
const String kNotePanePrefix = '${kDocumentPanePrefix}note:';

/// The pane id for the note [noteId].
String notePaneId(String noteId) => '$kNotePanePrefix$noteId';

/// The note [paneId] shows, or null when it is not a note pane.
String? notePaneNoteId(String paneId) {
  if (!paneId.startsWith(kNotePanePrefix)) return null;
  final id = paneId.substring(kNotePanePrefix.length);
  return id.isEmpty ? null : id;
}

/// Whether [paneId] is a note.
bool isNotePane(String paneId) => notePaneNoteId(paneId) != null;

/// The prefix a diff document's pane id carries. A diff names three things —
/// which machine, which checkout, and which file inside it — so restore can
/// re-run the diff without asking anything else.
const String kDiffPanePrefix = '${kDocumentPanePrefix}diff:';

/// The three fields are joined by ␟ (U+241F, SYMBOL FOR UNIT SEPARATOR), which
/// no path may contain and which survives sqlite, JSON and being drawn.
const String kPaneFieldSeparator = '\u241F';

/// The pane id for [path] as diffed inside [checkoutPath] on [environmentId].
String diffPaneId({
  required String environmentId,
  required String checkoutPath,
  required String path,
}) =>
    '$kDiffPanePrefix$environmentId$kPaneFieldSeparator$checkoutPath'
    '$kPaneFieldSeparator$path';

/// What [paneId] names, or null when it is not a diff pane or is malformed.
({String environmentId, String checkoutPath, String path})? diffPaneTarget(
  String paneId,
) {
  if (!paneId.startsWith(kDiffPanePrefix)) return null;
  final fields = paneId
      .substring(kDiffPanePrefix.length)
      .split(kPaneFieldSeparator);
  // All three or none: a half-read id would diff some other file in silence.
  if (fields.length != 3 || fields.any((field) => field.isEmpty)) return null;
  return (environmentId: fields[0], checkoutPath: fields[1], path: fields[2]);
}

/// Whether [paneId] is a file's diff.
bool isDiffPane(String paneId) => diffPaneTarget(paneId) != null;

/// The prefix the file browser's pane id carries. It names the two machines it
/// opens on and where each starts, so restore reopens the same two folders —
/// and so a second browser onto the same pair is the tab already open.
const String kFilesPanePrefix = '${kDocumentPanePrefix}files:';

/// The pane id for a browser between [leftEnvironmentId]:[leftPath] and
/// [rightEnvironmentId]:[rightPath]. An empty path means "wherever that
/// machine opens", which is its home folder.
String filesPaneId({
  required String leftEnvironmentId,
  required String rightEnvironmentId,
  String leftPath = '',
  String rightPath = '',
}) =>
    '$kFilesPanePrefix$leftEnvironmentId$kPaneFieldSeparator$leftPath'
    '$kPaneFieldSeparator$rightEnvironmentId$kPaneFieldSeparator$rightPath';

/// The two sides [paneId] names, or null when it is not a browser pane or is
/// malformed. Only the environments must be there: a side with no path opens
/// where that machine opens.
({
  String leftEnvironmentId,
  String leftPath,
  String rightEnvironmentId,
  String rightPath,
})?
filesPaneSides(String paneId) {
  if (!paneId.startsWith(kFilesPanePrefix)) return null;
  final fields = paneId
      .substring(kFilesPanePrefix.length)
      .split(kPaneFieldSeparator);
  if (fields.length != 4) return null;
  if (fields[0].isEmpty || fields[2].isEmpty) return null;
  return (
    leftEnvironmentId: fields[0],
    leftPath: fields[1],
    rightEnvironmentId: fields[2],
    rightPath: fields[3],
  );
}

/// Whether [paneId] is the file browser.
bool isFilesPane(String paneId) => filesPaneSides(paneId) != null;

/// The prefix a device's live preview carries. The device's serial follows
/// it: one tab per device, so opening a preview that is already open is that
/// tab — and two phones are two tabs, each with its own picture, controls and
/// log (owner, 2026-09-30).
const String kDevicePreviewPanePrefix = '${kDocumentPanePrefix}device-preview:';

/// The pane id for the live preview of the device with [serial].
String devicePreviewPaneId(String serial) => '$kDevicePreviewPanePrefix$serial';

/// The serial [paneId] previews, or null when it is not a device preview.
String? devicePreviewSerial(String paneId) {
  if (!paneId.startsWith(kDevicePreviewPanePrefix)) return null;
  final serial = paneId.substring(kDevicePreviewPanePrefix.length);
  return serial.isEmpty ? null : serial;
}

/// Whether [paneId] is a device's live preview.
bool isDevicePreviewPane(String paneId) => devicePreviewSerial(paneId) != null;

/// The prefix a run's output carries when the run is on another machine
/// (remote devices P3). The remote pane id `<peerId>/<paneId>` follows it:
/// one tab per run, read-only — its terminal is on the other machine.
const String kRemoteRunPanePrefix = '${kDocumentPanePrefix}remote-run:';

/// The pane id for the output of the run [remotePaneId] (`<peerId>/<paneId>`).
String remoteRunPaneId(String remotePaneId) =>
    '$kRemoteRunPanePrefix$remotePaneId';

/// The remote pane id [paneId] shows the output of, or null when it is not a
/// remote run's output.
String? remoteRunPaneKey(String paneId) {
  if (!paneId.startsWith(kRemoteRunPanePrefix)) return null;
  final key = paneId.substring(kRemoteRunPanePrefix.length);
  return key.isEmpty ? null : key;
}

/// Whether [paneId] is a remote run's output.
bool isRemoteRunPane(String paneId) => remoteRunPaneKey(paneId) != null;

/// The prefix a project's page carries. The project id follows it: one tab
/// per project, so opening a project that is already open is that tab.
const String kProjectPanePrefix = '${kDocumentPanePrefix}project:';

/// The pane id for the page of project [projectId].
String projectPaneId(String projectId) => '$kProjectPanePrefix$projectId';

/// The project [paneId]'s page shows, or null when it is not a project page.
String? projectPaneProjectId(String paneId) {
  if (!paneId.startsWith(kProjectPanePrefix)) return null;
  final id = paneId.substring(kProjectPanePrefix.length);
  return id.isEmpty ? null : id;
}

/// Whether [paneId] is a project's page.
bool isProjectPane(String paneId) => projectPaneProjectId(paneId) != null;

/// The prefix a session's **chat pane** carries: a conversation with no
/// terminal behind it, for an agent the server speaks to over a protocol and
/// runs itself. The session id follows, so restore reopens the conversation
/// and closing the pane leaves the session running where it runs.
const String kChatPanePrefix = '${kDocumentPanePrefix}chat:';

/// The pane id for the conversation of session [sessionId].
String chatPaneId(String sessionId) => '$kChatPanePrefix$sessionId';

/// The session [paneId]'s chat shows, or null when it is not a chat pane.
String? chatPaneSessionId(String paneId) {
  if (!paneId.startsWith(kChatPanePrefix)) return null;
  final id = paneId.substring(kChatPanePrefix.length);
  return id.isEmpty ? null : id;
}

/// Whether [paneId] is a session's chat pane.
bool isChatPane(String paneId) => chatPaneSessionId(paneId) != null;
