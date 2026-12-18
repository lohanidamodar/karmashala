import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:karmashala_remote/client.dart' show CompanionPairing;

import 'package:karmashala_ui/icons.dart';
import 'package:karmashala_ui/tokens.dart';

import '../../core/capabilities/capabilities.dart';
import '../../features/agents/presentation/toolbar_usage_strip.dart'
    show PhoneUsageButton;
import '../../features/bot/presentation/bot_button.dart';
import '../../features/explorer/application/agent_state_providers.dart';
import '../../features/explorer/application/session_list_snapshot.dart';
import '../../features/overview/application/overview_drawer.dart';
import '../../features/overview/application/overview_prefs.dart';
import '../../features/remote/application/machines_providers.dart';
import '../../features/remote/presentation/machine_route.dart'
    show machineRouteLine;
import '../../features/remote/presentation/machine_switch.dart';
import '../../features/remote/presentation/route_switch_sheet.dart'
    show LinkRouteWatch, linkRouteIcon, linkRouteLabel, showRouteSwitch;
import '../widgets/adaptive_modal.dart';
import 'phone_shell.dart';
import 'quick_open/quick_open.dart';

/// The phone's top bar: which server this is and the route it is reached by
/// (and a switch to either), each account's usage, the bot, search, and how
/// many sessions need you.
class PhoneTopBar extends StatelessWidget implements PreferredSizeWidget {
  const PhoneTopBar({super.key});

  @override
  Size get preferredSize => const Size.fromHeight(kToolbarHeight);

  @override
  Widget build(BuildContext context) => AppBar(
    titleSpacing: Insets.xs,
    title: const PhoneHostSwitcher(),
    actions: [
      // Each account's usage, as the desktop's toolbar shows it.
      const PhoneUsageButton(),
      const BotButton(touch: true),
      const _SearchButton(),
      const _NeedsYouCount(),
      const SizedBox(width: Insets.xs),
    ],
  );
}

/// Search: on the Dashboard's board, a phone's, the dashboard's own search
/// sheet, which goes on to quick open; everywhere else, quick open.
class _SearchButton extends ConsumerWidget {
  const _SearchButton();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final board =
        ref.watch(phoneTabProvider) == PhoneTab.dashboard &&
        ref.watch(overviewPrefsProvider.select((p) => p.view)) ==
            OverviewView.board &&
        MediaQuery.sizeOf(context).width < WidthClass.mediumMin;
    final open = board && ref.watch(overviewSearchSheetProvider);
    return IconButton(
      key: const ValueKey('phone-top-search'),
      tooltip: board ? 'Find on dashboard' : 'Search',
      isSelected: open,
      icon: const Icon(AppIcons.magnifyingGlass),
      onPressed: () {
        if (!board) {
          unawaited(QuickOpen.show(context));
          return;
        }
        final sheets = ref.read(overviewSearchSheetProvider.notifier);
        ref.read(overviewDrawerProvider.notifier).close();
        open ? sheets.close() : sheets.open();
      },
    );
  }
}

/// What a pick in the host switcher asks for.
sealed class _HostPick {
  const _HostPick();
}

final class _UseMachine extends _HostPick {
  const _UseMachine(this.machine);

  /// Null for this computer's own server.
  final CompanionPairing? machine;
}

final class _AddMachine extends _HostPick {
  const _AddMachine();
}

final class _ChangeRoute extends _HostPick {
  const _ChangeRoute();
}

/// `▾ <server name>`: the machines to use, and adding one. A switch runs in
/// process ([ServerSwitcher]), as Settings › Machines does. Where the machine
/// in use has a route to choose, the route's icon — a globe on a relay, Wi-Fi
/// on this network — stands in for the ▾, and the sheet offers *Route*: one
/// control, so the bar keeps room for the name.
class PhoneHostSwitcher extends ConsumerWidget {
  const PhoneHostSwitcher({super.key});

  static String nameOf(CompanionPairing? machine) => machinePickName(machine);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final name = nameOf(ref.watch(machineInUseProvider));
    final theme = Theme.of(context);
    return LinkRouteWatch(
      builder: (context, live, {required choosable}) => Align(
        alignment: AlignmentDirectional.centerStart,
        child: Semantics(
          button: true,
          label: choosable
              ? 'Server: $name, route: ${linkRouteLabel(live)}. '
                    'Switch machine or route'
              : 'Server: $name. Switch or add a machine',
          excludeSemantics: true,
          child: InkWell(
            key: const ValueKey('phone-host-switcher'),
            borderRadius: BorderRadius.circular(Radii.sm),
            onTap: () => _open(context, ref),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: Touch.target),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: Insets.sm),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      choosable ? linkRouteIcon(live) : AppIcons.caretDown,
                      size: Chrome.iconSmall,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: Insets.xs),
                    Flexible(
                      child: Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleMedium,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _open(BuildContext context, WidgetRef ref) async {
    final pick = await showAdaptiveModal<_HostPick>(
      context: context,
      title: 'Machines',
      builder: (_) => const _HostList(),
    );
    if (!context.mounted) return;
    switch (pick) {
      case _UseMachine(:final machine):
        await useMachine(context, ref, machine);
      case _AddMachine():
        await addMachine(context, ref);
      case _ChangeRoute():
        await showRouteSwitch(context, ref);
      case null:
        break;
    }
  }
}

/// The switcher's list: the route the machine in use is reached by, where
/// there is one to choose; this computer where it hosts a server; every paired
/// machine; then Add a machine. Pops with a [_HostPick].
class _HostList extends ConsumerWidget {
  const _HostList();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final active = ref.watch(activeMachineProvider);
    final paired = ref.watch(pairedMachinesProvider);
    final hostsServer = ref.watch(clientCapabilitiesProvider).hostsServer;
    final canAdd = ref.watch(machinesProvider) != null;
    void pop(_HostPick pick) => Navigator.of(context).pop(pick);
    Widget row(CompanionPairing? machine, String detail) {
      final inUse = machine?.hostId == active?.hostId;
      return ListTile(
        title: Text(PhoneHostSwitcher.nameOf(machine)),
        subtitle: Text(detail),
        selected: inUse,
        trailing: inUse
            ? const Text('In use')
            : TextButton(
                onPressed: () => pop(_UseMachine(machine)),
                child: const Text('Use'),
              ),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LinkRouteWatch(
          builder: (context, live, {required choosable}) => !choosable
              ? const SizedBox.shrink()
              : ListTile(
                  key: const ValueKey('phone-machine-route'),
                  leading: Icon(linkRouteIcon(live)),
                  title: const Text('Route'),
                  subtitle: Text(linkRouteLabel(live)),
                  trailing: const Icon(AppIcons.caretRight),
                  onTap: () => pop(const _ChangeRoute()),
                ),
        ),
        if (hostsServer) row(null, 'Its own Karmashala server.'),
        for (final machine in paired.value ?? const <CompanionPairing>[])
          row(
            machine,
            [
              // Renamed here: the machine's own name stays in sight.
              if (machine.label != null && machine.hostName.isNotEmpty)
                machine.hostName,
              machineRouteLine(
                machine,
                inUse: machine.hostId == active?.hostId,
              ),
            ].join(' · '),
          ),
        if (paired.isLoading && !paired.hasValue)
          const ListTile(title: Text('Loading machines…')),
        if (paired.hasError)
          ListTile(
            title: const Text('The machine list could not be read'),
            subtitle: Text('${paired.error}'),
          ),
        if (canAdd)
          ListTile(
            key: const Key('phone-add-machine'),
            leading: const Icon(AppIcons.plus),
            title: const Text('Add a machine'),
            onTap: () => pop(const _AddMachine()),
          ),
      ],
    );
  }
}

/// How many sessions need you, on the attention colour; a tap goes to
/// Sessions, where they are listed first. Nothing when none do.
class _NeedsYouCount extends ConsumerWidget {
  const _NeedsYouCount();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Before the server answers, the last list's count, drawn stale.
    final stale = ref.watch(staleNeedsYouCountProvider);
    final int count = stale ?? ref.watch(needsYouCountProvider);
    if (count == 0) return const SizedBox.shrink();
    final attention = stale != null
        ? Theme.of(context).colorScheme.outline
        : SemanticColors.of(context).attention;
    final ink = SurfaceTones.of(context).background;
    final words = stale != null
        ? '$count needed you when last seen'
        : '$count need you';
    return Tooltip(
      message: words,
      child: Semantics(
        button: true,
        label: '$words. Show them',
        excludeSemantics: true,
        child: InkWell(
          borderRadius: BorderRadius.circular(Radii.pill),
          onTap: () {
            ref.read(phoneWorkbenchProvider.notifier).close();
            ref.read(phoneTabProvider.notifier).select(PhoneTab.dashboard);
          },
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minWidth: Touch.target,
              minHeight: Touch.target,
            ),
            child: Center(
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: Insets.sm,
                  vertical: Insets.xxs,
                ),
                decoration: BoxDecoration(
                  color: attention,
                  borderRadius: BorderRadius.circular(Radii.pill),
                ),
                child: Text(
                  '$count',
                  style: Theme.of(context).textTheme.labelMedium?.copyWith(
                    color: ink,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
