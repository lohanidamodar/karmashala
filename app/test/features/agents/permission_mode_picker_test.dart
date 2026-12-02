import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala_ui/icons.dart';
import 'package:karmashala_ui/tokens.dart';
import 'package:karmashala_ui/menus.dart';
import 'package:agent_cli/descriptors.dart';
import 'package:karmashala/src/features/agents/presentation/permission_mode_picker.dart';

void main() {
  final claude = AgentRegistry.builtIn.byId(AgentIds.claudeCode);
  final codex = AgentRegistry.builtIn.byId(AgentIds.codex);
  PermissionSelection? picked;

  Future<void> pump(
    WidgetTester tester, {
    required dynamic descriptor,
    PermissionSelection? selection,
  }) async {
    picked = null;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: PermissionModePicker(
              descriptor: descriptor,
              selection:
                  selection ?? descriptor.launch.permission.defaultSelection,
              onChanged: (s) => picked = s,
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('shows the selected mode and hands back the one picked', (
    tester,
  ) async {
    await pump(tester, descriptor: claude);
    expect(find.text('Ask'), findsOneWidget);

    await tester.tap(find.byType(PermissionModePicker));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Plan mode'));
    await tester.pumpAndSettle();

    // The whole selection comes back, not just the changed axis, so no caller
    // has to merge one itself.
    expect(picked, const PermissionSelection({'mode': 'plan'}));
  });

  testWidgets('offers all six of Claude Code\'s modes, none disabled', (
    tester,
  ) async {
    // The point of the change: three of these could not be expressed at all
    // under the shared enum, and none of them needs a disabled row now,
    // because every row is one of the CLI's own modes.
    await pump(tester, descriptor: claude);
    await tester.tap(find.byType(PermissionModePicker));
    await tester.pumpAndSettle();

    // Each row is the CLI's own word, with the rung's familiar name in front
    // of it where that reads better. "Plan mode" keeps its own name — Claude
    // Code already says the word — and the bypass rung was left alone.
    for (final label in [
      'Plan mode',
      "Plan · Don't ask",
      'Ask every time',
      'Build · Accept edits',
      'Build · Automatic',
      'Bypass (full autonomy)',
    ]) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    expect(
      tester
          .widgetList<DesktopMenuDetailItem<PermissionAxisChoice>>(
            find.byType(DesktopMenuDetailItem<PermissionAxisChoice>),
          )
          .every((item) => item.enabled),
      isTrue,
    );
  });

  testWidgets("Codex offers its own four modes in one list, as Codex does", (
    tester,
  ) async {
    // Codex's /permissions and its app's composer dropdown: Read only, Ask
    // for approval, Approve for me, Full access.
    await pump(tester, descriptor: codex);
    expect(find.text('Build · Ask'), findsOneWidget);
    await tester.tap(find.byType(PermissionModePicker));
    await tester.pumpAndSettle();

    expect(find.text('SANDBOX'), findsNothing);
    expect(find.text('APPROVAL POLICY'), findsNothing);
    for (final label in [
      'Plan · Read only',
      'Build · Ask for approval',
      'Build · Approve for me',
      'Full access',
    ]) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    await tester.tap(find.text('Build · Approve for me'));
    await tester.pumpAndSettle();
    expect(picked, const PermissionSelection({'mode': 'auto'}));
  });

  testWidgets('a superseded axis is listed, disabled, and says why', (
    tester,
  ) async {
    // The disabled-with-a-reason affordance, on a two-axis agent shaped like
    // Codex's old flags: the bypass flag replaces the approval policy, so
    // those rows are shown with the reason rather than hidden.
    await pump(
      tester,
      descriptor: _twoAxes,
      selection: const PermissionSelection({
        'sandbox': 'bypass-all',
        'approval': 'on-request',
      }),
    );
    await tester.tap(find.byType(PermissionModePicker));
    await tester.pumpAndSettle();

    expect(find.textContaining('nothing set here is passed'), findsWidgets);
    final approvalRow = tester
        .widget<DesktopMenuDetailItem<PermissionAxisChoice>>(
          find.widgetWithText(
            DesktopMenuDetailItem<PermissionAxisChoice>,
            'Never ask',
          ),
        );
    expect(approvalRow.enabled, isFalse);
  });

  testWidgets('an agent with no established modes says so, in one row', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Center(
            child: PermissionModePicker(
              descriptor: null,
              selection: PermissionSelection.empty,
              onChanged: _ignore,
              agentName: 'Mystery CLI',
            ),
          ),
        ),
      ),
    );
    expect(find.text('Not established'), findsOneWidget);

    await tester.tap(find.byType(PermissionModePicker));
    await tester.pumpAndSettle();
    expect(find.text('No permission modes established'), findsOneWidget);
    expect(find.textContaining('Mystery CLI'), findsOneWidget);
  });

  testWidgets('the rows are the house two-line menu row', (tester) async {
    // They were a `Row`/`Column` of their own inside a plain `PopupMenuItem`,
    // beside menus built from `DesktopMenuItem` — a different gutter and
    // Material's own label size.
    await pump(tester, descriptor: claude);
    await tester.tap(find.byType(PermissionModePicker));
    await tester.pumpAndSettle();

    expect(
      find.byType(DesktopMenuDetailItem<PermissionAxisChoice>),
      findsNWidgets(6),
    );
    // Selected is the checked one, and only it. (The chip's own face carries a
    // check too, so the search is confined to the menu.)
    expect(
      find.descendant(
        of: find.byType(DesktopMenuDetailItem<PermissionAxisChoice>),
        matching: find.byIcon(AppIcons.check),
      ),
      findsOneWidget,
    );
    expect(
      tester
          .getSize(
            find.widgetWithText(
              DesktopMenuDetailItem<PermissionAxisChoice>,
              'Bypass (full autonomy)',
            ),
          )
          .height,
      greaterThanOrEqualTo(Chrome.menuRowTall),
    );
  });
}

void _ignore(PermissionSelection _) {}

/// No shipped agent has two axes any more; this one is shaped like Codex's
/// old sandbox and approval flags so the two-axis picker stays held.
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
