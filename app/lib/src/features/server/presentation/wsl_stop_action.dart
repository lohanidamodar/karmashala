import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:karmashala_ui/dialogs.dart';

import '../../environments/application/wsl_distributions.dart';
import '../application/wsl_control.dart';

/// How many titles the confirm names before it counts the rest.
const _named = 6;

/// Asks before stopping [wsl], naming the sessions and
/// terminals it ends, then stops it. Says so when it does not run.
///
/// [context] must outlive the call, as `runServerCommand`'s does.
Future<void> confirmWslStop(BuildContext context, StoppableWsl wsl) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final messenger = ScaffoldMessenger.maybeOf(context);
  final distribution = wsl.distribution;
  void say(String text) =>
      messenger?.showSnackBar(SnackBar(content: Text(text)));

  final control = container.read(wslControlProvider);
  final names = await container
      .read(wslDistributionsProvider)
      .running(fresh: true);
  if (names != null && !names.contains(distribution.toLowerCase())) {
    container.invalidate(wslRunsProvider(distribution));
    say('$distribution is already stopped.');
    return;
  }
  WslHeld? held;
  try {
    held = await control.heldBy(wsl);
  } on Object {
    // The server would not say: the confirm does.
  }
  if (!context.mounted) return;
  final confirmed = await showConfirmDialog(
    context,
    title: 'Stop WSL ($distribution)?',
    message: describeWslStop(held),
    confirmLabel: 'Stop',
    destructive: true,
  );
  if (!confirmed) return;
  try {
    await control.stop(wsl, held ?? const WslHeld());
    say('Stopped $distribution.');
  } on StateError catch (error) {
    say('Could not stop $distribution: ${error.message}');
  } finally {
    container.invalidate(wslRunsProvider(distribution));
  }
}

/// What stopping ends, in words: [held], or null when the server would not
/// say.
String describeWslStop(WslHeld? held) {
  const others =
      'Anything else running in it stops too. Windows sessions keep running.';
  if (held == null) {
    return 'The server would not say what runs there. Every session and '
        'terminal in it ends. $others';
  }
  if (held.count == 0) return 'No session or terminal runs there. $others';
  final titles = [...held.sessions.values, ...held.terminals.values];
  final counts = [
    if (held.sessions.isNotEmpty) _count(held.sessions.length, 'session'),
    if (held.terminals.isNotEmpty) _count(held.terminals.length, 'terminal'),
  ].join(' and ');
  return [
    'This ends $counts:',
    for (final title in titles.take(_named))
      '• ${title.trim().isEmpty ? 'Untitled' : title.trim()}',
    if (titles.length > _named) '• and ${titles.length - _named} more',
    '',
    others,
  ].join('\n');
}

String _count(int count, String what) =>
    count == 1 ? '1 $what' : '$count ${what}s';
