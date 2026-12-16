import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:karmashala_ui/dialogs.dart';
import 'package:karmashala_ui/tokens.dart';
import 'package:karmashala_ui/transcript.dart';

import '../../../app/widgets/adaptive_modal.dart';
import '../../git/application/remote_links.dart' show openExternalUrlProvider;
import '../application/github_update_controller.dart';
import '../domain/github_release.dart';
import '../domain/install_kind.dart';
import '../domain/update_status.dart';

/// The release body, as markdown, in a sheet on a phone and a dialog on a
/// desktop.
Future<void> showReleaseNotes(
  BuildContext context,
  WidgetRef ref,
  GitHubRelease release,
) => showAdaptiveModal<void>(
  context: context,
  title: "What's new in Karmashala ${release.versionText}",
  width: DialogWidth.regular,
  builder: (context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: Insets.lg),
    child: MarkdownMessage(
      release.notes.trim().isEmpty
          ? 'This release has no notes.'
          : release.notes,
      selectable: false,
      onLinkTap: (href) => ref.read(openExternalUrlProvider)(href),
    ),
  ),
);

/// The words on the button that finishes a [UpdateReady].
String readyActionLabel(UpdateReady ready) =>
    ready.plan.method == UpdateMethod.runInstaller
    ? 'Install and restart'
    : 'Restart';

/// What [UpdateReady] says it is waiting for.
String readyText(UpdateReady ready) =>
    ready.plan.method == UpdateMethod.runInstaller
    ? 'Karmashala ${ready.release.versionText} is ready to install'
    : 'Karmashala ${ready.release.versionText} is in place — restart to use it';

/// Installs a downloaded update. The installer closes the app, so it asks
/// first; an AppImage already swapped in only needs the restart.
Future<void> finishUpdate(
  BuildContext context,
  WidgetRef ref,
  UpdateReady ready,
) async {
  if (ready.plan.method == UpdateMethod.runInstaller) {
    final confirmed = await showConfirmDialog(
      context,
      title: 'Update Karmashala?',
      message:
          'Karmashala will close to update and opens again when the '
          'installer finishes. Sessions the session host is running carry on.',
      confirmLabel: 'Update and restart',
    );
    if (!confirmed) return;
  }
  unawaited(ref.read(githubUpdateProvider.notifier).install());
}

/// The label Update wears for [plan]: it says where it goes when it only
/// opens something.
String updateActionLabel(UpdatePlan plan) => switch (plan.method) {
  UpdateMethod.openReleasePage => 'Open release page',
  UpdateMethod.openApk => 'Download',
  _ => 'Update',
};

/// Checks for a release now, from the command palette, and says what it found:
/// the same check as Settings › About's button, without going there.
///
/// The container is taken before the wait: a palette's `ref` is gone once the
/// palette has closed, which is before the release feed answers. A newer
/// release is announced here too, with Update on the message, because the
/// strip stays away for a skipped version or after Later.
Future<void> checkForUpdatesNow(BuildContext context) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final messenger = ScaffoldMessenger.maybeOf(context);
  final controller = container.read(githubUpdateProvider.notifier);
  void say(String text, {SnackBarAction? action}) => messenger
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text), action: action));

  final kind = container.read(githubUpdateProvider).kind;
  if (kind == null) {
    say('Still working out how Karmashala was installed — try again shortly.');
    return;
  }
  if (!kind.usesGitHub) {
    say('This install is updated by its store, not by Karmashala.');
    return;
  }
  if (container.read(githubUpdateProvider).status is UpdateChecking) {
    say('Already checking for updates…');
    return;
  }
  say('Checking for updates…');
  await controller.check(manual: true);
  final status = container.read(githubUpdateProvider).status;
  say(
    switch (status) {
      UpdateUpToDate() => 'Karmashala is up to date.',
      UpdateFailed(:final message) => message,
      UpdateAvailable(:final release) =>
        'Karmashala ${release.versionText} is available.',
      UpdateDownloading(:final release) =>
        'Karmashala ${release.versionText} is downloading.',
      final UpdateReady ready => '${readyText(ready)}.',
      UpdateHandedOff(:final message) => message,
      // An automatic check was under way, and its answer is still coming.
      UpdateIdle() || UpdateChecking() => 'Already checking for updates…',
    },
    action: status is UpdateAvailable
        ? SnackBarAction(
            label: updateActionLabel(status.plan),
            onPressed: () => unawaited(controller.update()),
          )
        : null,
  );
}
