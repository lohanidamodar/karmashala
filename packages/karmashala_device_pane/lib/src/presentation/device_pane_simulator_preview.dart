// An iOS Simulator's live preview, as a tab of its own. A part, beside the
// Android preview it mirrors, so the two share their toolbar.
part of 'device_pane.dart';

/// One simulator's preview: its picture and the live view's Start / Stop /
/// Restart, in a tab like an Android device's (owner, 2026-12-17).
///
/// There is one simulator live view at a time ([simulatorLiveViewProvider]:
/// WebDriverAgent's ports are fixed), so a second simulator's tab started
/// takes the picture, and this one says its live view is off.
///
/// Out of sight the live view keeps running: bringing WebDriverAgent back
/// costs ~20 s. Closing the tab ([devicePreviewTabOpenProvider]) stops it.
class _SimulatorPreview extends ConsumerStatefulWidget {
  const _SimulatorPreview({required this.udid});

  final String udid;

  @override
  ConsumerState<_SimulatorPreview> createState() => _SimulatorPreviewState();
}

class _SimulatorPreviewState extends ConsumerState<_SimulatorPreview> {
  /// Taken while mounted: `ref` is gone by the time [dispose] would ask.
  ProviderContainer? _container;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _container = ProviderScope.containerOf(context, listen: false);
  }

  @override
  void dispose() {
    final container = _container;
    final udid = widget.udid;
    // A frame on: the tab is gone from the workbench's list by then, or it
    // was only put out of sight.
    if (container != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        try {
          final open = container.read(devicePreviewTabOpenProvider);
          if (open(simulatorPreviewId(udid))) return;
          if (_liveUdid(container.read(simulatorLiveViewProvider)) != udid) {
            return;
          }
          unawaited(container.read(simulatorLiveViewProvider.notifier).stop());
        } on StateError {
          // The container went with the tab (a machine switch, a quit): the
          // live view's own disposal has already taken it down.
        }
      });
    }
    super.dispose();
  }

  static String? _liveUdid(SimulatorLiveViewState state) => switch (state) {
    SimulatorLiveViewRunning(:final view) => view.udid,
    SimulatorLiveViewStarting(:final udid) => udid,
    SimulatorLiveViewFailed(:final udid) => udid,
    SimulatorLiveViewIdle() => null,
  };

  @override
  Widget build(BuildContext context) {
    final udid = widget.udid;
    final listing = ref.watch(iosSimulatorsProvider);
    final simulator = (listing.asData?.value ?? const <IosSimulator>[])
        .where((s) => s.udid == udid)
        .firstOrNull;
    final name = simulator?.name ?? udid;
    final ready = simulator?.state.isReady ?? false;
    final canMirror = ref.watch(simulatorBackendProvider) != null;
    final state = ref.watch(simulatorLiveViewProvider);
    final controller = ref.read(simulatorLiveViewProvider.notifier);
    final mine = _liveUdid(state) == udid;
    final busy = mine && state is SimulatorLiveViewStarting;
    final on = mine && !busy;
    final start = ready && canMirror
        ? () => unawaited(controller.start(udid))
        : null;

    final Widget picture;
    if (mine) {
      picture = const SimulatorLivePane();
    } else if (!ready) {
      picture = PanePlaceholder(
        icon: AppIcons.deviceMobile,
        message: listing.hasValue
            ? '$name is not running. Start it from Devices.'
            : 'Looking for $name…',
      );
    } else if (!canMirror) {
      picture = PanePlaceholder(
        icon: AppIcons.deviceMobile,
        message:
            ref.watch(simulatorSupportProvider).missingReason ??
            'The live view is not available on this machine.',
      );
    } else {
      picture = PanePlaceholder(
        icon: AppIcons.eyeSlash,
        message: 'The live view of $name is off.',
        action: FilledButton.icon(
          onPressed: start,
          icon: const Icon(AppIcons.eye),
          label: const Text('Start live view'),
        ),
      );
    }

    return Column(
      children: [
        _PreviewToolbar(
          name: name,
          serial: udid,
          on: on,
          busy: busy,
          simulator: true,
          onStart: start,
          onStop: () => unawaited(controller.stop()),
          onRestart: on && start != null ? start : null,
          onFiles: null,
        ),
        const DeviceRecordingBanner(),
        const Divider(height: 1),
        Expanded(child: picture),
      ],
    );
  }
}
