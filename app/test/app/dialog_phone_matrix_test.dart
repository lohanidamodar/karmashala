import 'package:agent_cli/process.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/core/apps/installed_applications_providers.dart';
import 'package:karmashala/src/core/process/command_runner_providers.dart';
import 'package:karmashala/src/core/util/clock_provider.dart';
import 'package:karmashala/src/core/util/id_generator_provider.dart';
import 'package:karmashala/src/features/editor/presentation/discard_unsaved_dialog.dart';
import 'package:karmashala/src/features/editor/presentation/disk_change_notice.dart';
import 'package:karmashala/src/features/environments/presentation/environment_health_dialog.dart';
import 'package:karmashala/src/features/explorer/application/bulk_session_delete.dart';
import 'package:karmashala/src/features/explorer/presentation/bulk_delete_dialog.dart';
import 'package:karmashala/src/features/explorer/presentation/explorer_sections_view.dart';
import 'package:karmashala/src/features/git/presentation/diff_view.dart';
import 'package:karmashala/src/features/git/presentation/pull_request_dialog.dart';
import 'package:karmashala/src/features/git/presentation/worktree_create_dialog.dart';
import 'package:karmashala/src/features/git/presentation/worktree_setup_dialog.dart';
import 'package:karmashala/src/features/remote/presentation/device_permissions_dialog.dart';
import 'package:karmashala/src/features/remote/presentation/machines_section.dart';
import 'package:karmashala/src/features/remote/presentation/rename_device_dialog.dart';
import 'package:karmashala/src/features/sessions/presentation/decision_record_panel.dart';
import 'package:karmashala/src/features/settings/presentation/choose_application_dialog.dart';
import 'package:karmashala/src/features/snippets/presentation/snippet_dialogs.dart';
import 'package:karmashala/src/features/ssh/presentation/host_key_changed_alert.dart';
import 'package:karmashala/src/features/ssh/presentation/host_key_dialog.dart';
import 'package:karmashala/src/features/ssh/presentation/ssh_host_dialog.dart';
import 'package:karmashala/src/features/ssh/presentation/ssh_secret_dialog.dart';
import 'package:karmashala/src/features/terminal/presentation/close_tabs_dialog.dart';
import 'package:karmashala/src/features/terminal/presentation/session_status.dart';
import 'package:karmashala/src/features/workspaces/presentation/new_context_dialog.dart';
import 'package:karmashala_core/apps.dart';
import 'package:karmashala_environments/ssh.dart';
import 'package:karmashala_git/git.dart';
import 'package:karmashala_remote/karmashala_remote.dart';
import 'package:karmashala_ui/theme.dart';
import 'package:karmashala_ui/tokens.dart';

import '../support/fake_command_runner.dart';
import '../support/fake_data_server.dart';
import '../support/fakes.dart';
import '../support/fixtures.dart';
import '../support/window_matrix.dart';

/// **Every ordinary dialog fits a phone**: 360 px wide, 1.6x text, and the
/// height a keyboard leaves — under a thumb's density there, a pointer's on
/// the desktop cells.
void main() {
  const cells = [
    WindowCell('360x800', Size(360, 800)),
    WindowCell('360x800 @ 1.6x', Size(360, 800), textScale: 1.6),
    WindowCell('360x480 (keyboard up)', Size(360, 480)),
    WindowCell('360x480 @ 1.6x', Size(360, 480), textScale: 1.6),
    WindowCell('1440x900', Size(1440, 900)),
    WindowCell('1440x900 @ 1.6x', Size(1440, 900), textScale: 1.6),
  ];

  Future<ProviderContainer> scope() async {
    final server = FakeDataServer();
    server.environmentRows
      ..upsert(windowsEnv())
      ..upsert(wslEnv(id: 'wsl:Ubuntu', distro: 'Ubuntu'));
    return ProviderContainer(
      overrides: [
        await server.override(),
        commandRunnerFactoryProvider.overrideWithValue(
          FakeCommandRunnerFactory(fallback: FakeCommandRunner()),
        ),
        hostCommandRunnerProvider.overrideWithValue(FakeCommandRunner()),
        clockProvider.overrideWithValue(FixedClock(testTime)),
        idGeneratorProvider.overrideWithValue(SequentialIdGenerator()),
        installedApplicationsProvider.overrideWith(
          (ref) async => const [
            InstalledApplication(
              name: 'An Editor With A Rather Long Product Name',
              launchPath: r'C:\Program Files\Editor\bin\editor.exe',
              source: 'Start Menu',
            ),
          ],
        ),
      ],
    );
  }

  void fits(
    String name,
    Future<void> Function(BuildContext context, WidgetRef ref) open,
  ) {
    testWidgets('$name fits a phone and a desktop', (tester) async {
      final container = await scope();
      addTearDown(container.dispose);
      await expectSurvivesWindowMatrix(
        tester,
        matrix: cells,
        checkFocus: false,
        build: () {
          final phone = tester.view.physicalSize.width < UiDensity.compactWidth;
          return UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: AppTheme.light().copyWith(
                platform: phone
                    ? TargetPlatform.android
                    : TargetPlatform.windows,
              ),
              builder: (context, child) => UiDensity.wrap(context, child!),
              home: Scaffold(
                body: Consumer(
                  builder: (context, ref, _) => TextButton(
                    onPressed: () => open(context, ref),
                    child: const Text('open'),
                  ),
                ),
              ),
            ),
          );
        },
        warmUp: (tester) async {
          await tester.tap(find.text('open'));
          await tester.pumpAndSettle();
          expect(
            find.byType(AlertDialog),
            findsOneWidget,
            reason: '$name did not open',
          );
        },
      );
    });
  }

  void shows(String name, Widget dialog) => fits(
    name,
    (context, _) => showDialog<void>(context: context, builder: (_) => dialog),
  );

  fits(
    'the unsaved files question',
    (context, _) => confirmUnsavedClose(
      context,
      files: ['a_long_file_name_view.dart', 'another_long_file_name.dart'],
    ),
  );
  fits(
    'the disk comparison',
    (context, _) => showDiskCompareDialog(
      context,
      name: 'a_long_file_name_view.dart',
      onDisk: 'one\ntwo\nthree',
      mine: 'one\n2\nthree',
    ),
  );
  fits(
    'the bulk delete question',
    (context, _) => confirmBulkSessionDelete(
      context,
      BulkDeleteTargets(
        natives: [
          session(id: 's1'),
          session(id: 's2'),
        ],
      ),
    ),
  );
  fits(
    'the bulk close question',
    (context, _) => confirmBulkTabClose(context, tabs: 5, live: 3),
  );
  shows('the section editor', const SectionEditorDialog(section: null));
  fits(
    'the review thread',
    (context, _) => showReviewThreadDialog(
      context,
      repositoryId: 'r1',
      path: 'lib/src/features/explorer/presentation/explorer_view.dart',
      lineNumber: 120,
      excerpt: 'final a = 1;',
      existing: const [],
    ),
  );
  shows(
    'the pull request form',
    const PullRequestDialog(branch: 'feature/a-long-branch-name-for-a-phone'),
  );
  fits(
    'the new worktree form',
    (context, ref) => showWorktreeCreateDialog(
      context,
      ref,
      const EnvironmentPath(environmentId: 'windows', path: r'C:\src\app'),
    ),
  );
  shows(
    'the worktree setup form',
    const WorktreeSetupDialog(
      checkoutName: 'a-long-checkout-name',
      existing: WorktreeSetup(),
    ),
  );
  shows('the add machine form', const AddMachineDialog());
  shows(
    'the device rename',
    const RenameDeviceDialog(currentName: 'Somebody’s phone'),
  );
  shows(
    'the device permissions',
    DevicePermissionsDialog(
      deviceName: 'Somebody’s phone',
      granted: CapabilitySet.all,
    ),
  );
  fits(
    'the decision form',
    (context, ref) => recordDecisionDialog(context, ref, 's1'),
  );
  fits(
    'the application picker',
    (context, _) => chooseInstalledApplication(context, what: 'an editor'),
  );
  shows('the snippet editor', const SnippetEditorDialog());
  shows('the new context form', const NewContextDialog());
  shows('the system health', const EnvironmentHealthDialog());
  shows('the SSH host form', const SshHostDialog());
  shows(
    'the SSH secret prompt',
    const SshSecretDialog(
      hostName: 'build-box',
      address: 'someone@build.example.internal:22',
      passphrase: true,
    ),
  );
  shows(
    'the forget host key question',
    const ForgetHostKeyDialog(host: 'build.example.internal', port: 22),
  );
  shows(
    'the host key question',
    const HostKeyTrustDialog(
      presentation: HostKeyPresentation(
        host: 'build.example.internal',
        port: 22,
        keyType: 'ssh-ed25519',
        fingerprint: 'SHA256:9qXK2mB7vLpQ4rT8sN1cW3eY6uZ0aI5oJ2hG7fD4kM8',
        verdict: HostKeyVerdict.unknown,
      ),
    ),
  );
  shows(
    'the failure details',
    PaneFailureDetailsDialog(detail: 'A line of detail.\n' * 40),
  );
  shows(
    'the restored sessions',
    RestoredSessionsDialog(
      sessions: const [],
      onResume: (_) {},
      onResumeAll: () {},
    ),
  );
}
