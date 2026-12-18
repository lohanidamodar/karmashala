import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/features/update/application/github_update_controller.dart';
import 'package:karmashala/src/features/update/domain/github_release.dart';
import 'package:karmashala/src/features/update/domain/install_kind.dart';
import 'package:karmashala/src/features/update/domain/update_status.dart';
import 'package:karmashala/src/features/update/presentation/update_actions.dart';

import 'update_fakes.dart';

/// A controller whose manual check lands on [_answer], counting checks and
/// updates rather than reaching GitHub.
class _FakeUpdates extends GitHubUpdateController {
  _FakeUpdates(this._initial, this._answer);

  final GitHubUpdateState _initial;
  final UpdateStatus _answer;
  final manualChecks = <bool>[];
  int updates = 0;

  @override
  GitHubUpdateState build() => _initial;

  @override
  Future<void> check({bool manual = false}) async {
    manualChecks.add(manual);
    state = GitHubUpdateState(kind: state.kind, status: _answer);
  }

  @override
  Future<void> update() async => updates++;
}

final _release = GitHubRelease.fromJson(
  releaseJson(
    tag: 'v1.35.0',
    assets: [assetJson('Karmashala-1.35.0.dmg', 10)],
  ),
)!;

final _plan = UpdatePlan(
  UpdateMethod.openDiskImage,
  asset: _release.assets.single,
);

void main() {
  late _FakeUpdates fake;

  /// Pumps a button that runs the command, then taps it and lets it finish.
  Future<void> run(
    WidgetTester tester, {
    InstallKind? kind = InstallKind.macos,
    UpdateStatus before = const UpdateIdle(),
    UpdateStatus answer = const UpdateIdle(),
  }) async {
    fake = _FakeUpdates(GitHubUpdateState(kind: kind, status: before), answer);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [githubUpdateProvider.overrideWith(() => fake)],
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => checkForUpdatesNow(context),
                child: const Text('run'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('run'));
    await tester.pumpAndSettle();
  }

  testWidgets('runs the manual check and says it is up to date', (
    tester,
  ) async {
    await run(tester, answer: UpdateUpToDate(DateTime(2026, 12, 16)));
    expect(fake.manualChecks, [true]);
    expect(find.text('Karmashala is up to date.'), findsOneWidget);
  });

  testWidgets('names a newer release and updates from the message', (
    tester,
  ) async {
    await run(tester, answer: UpdateAvailable(_release, _plan));
    expect(find.text('Karmashala 1.35.0 is available.'), findsOneWidget);
    await tester.tap(find.text(updateActionLabel(_plan)));
    await tester.pump();
    expect(fake.updates, 1);
  });

  testWidgets('says why a check failed', (tester) async {
    await run(tester, answer: const UpdateFailed('Could not check: offline.'));
    expect(find.text('Could not check: offline.'), findsOneWidget);
  });

  testWidgets('does not check an install a store updates', (tester) async {
    await run(tester, kind: InstallKind.androidPlay);
    expect(fake.manualChecks, isEmpty);
    expect(
      find.text('This install is updated by its store, not by Karmashala.'),
      findsOneWidget,
    );
  });

  testWidgets('does not start a second check while one runs', (tester) async {
    await run(tester, before: const UpdateChecking());
    expect(fake.manualChecks, isEmpty);
    expect(find.text('Already checking for updates…'), findsOneWidget);
  });
}
