import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart'
    show splitRemoteDeviceId;
import 'package:karmashala_ui/icons.dart';
import 'package:karmashala_ui/panes.dart';
import 'package:karmashala_ui/tokens.dart';

import '../application/remote_devices.dart';

/// A device on another machine, seen "slow live": its screen taken again
/// every [kRemoteScreenInterval] while this is shown, a tap on it sent as
/// `device_tap`, and Home, Back, Start and a screenshot to file. No stream
/// and no recording (remote devices P2).
class RemoteDeviceView extends ConsumerWidget {
  const RemoteDeviceView({required this.deviceId, super.key});

  /// `<peerId>/<localId>`.
  final String deviceId;

  void _say(BuildContext context, String text) => ScaffoldMessenger.maybeOf(
    context,
  )?.showSnackBar(SnackBar(content: Text(text)));

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final listing = ref.watch(remoteDeviceListingProvider).value;
    final device = listing?.device(deviceId);
    final host = listing?.hostOf(deviceId);
    final hostName =
        host?.peer.name ??
        splitRemoteDeviceId(deviceId)?.peerId ??
        'another machine';
    final name =
        device?.name ?? splitRemoteDeviceId(deviceId)?.localId ?? deviceId;
    final screen = ref.watch(remoteScreenProvider(deviceId));
    final controller = ref.read(remoteScreenProvider(deviceId).notifier);
    final busy = screen.busy;

    Future<void> run(Future<String?> Function() action) async {
      final failure = await action();
      if (failure != null && context.mounted) _say(context, failure);
    }

    return WorkbenchTabScaffold(
      icon: AppIcons.deviceMobile,
      title: name,
      actions: [
        if (device != null && device.canBoot)
          IconButton(
            key: const Key('remote-view-boot'),
            tooltip: 'Start $name',
            icon: const Icon(AppIcons.playCircle),
            onPressed: busy ? null : () => run(() => controller.boot(device)),
          ),
        IconButton(
          key: const Key('remote-view-back'),
          tooltip: 'Back',
          icon: const Icon(AppIcons.arrowLeft),
          onPressed: device == null || busy || !device.ready
              ? null
              : () => run(
                  () => controller.pressKey(device, RemoteDeviceKey.back),
                ),
        ),
        IconButton(
          key: const Key('remote-view-home'),
          tooltip: 'Home',
          icon: const Icon(AppIcons.house),
          onPressed: device == null || busy || !device.ready
              ? null
              : () => run(
                  () => controller.pressKey(device, RemoteDeviceKey.home),
                ),
        ),
        IconButton(
          key: const Key('remote-view-screenshot'),
          tooltip: 'Save a screenshot to the Desktop',
          icon: const Icon(AppIcons.camera),
          onPressed: screen.shot == null
              ? null
              : () async {
                  try {
                    final path = await controller.save(name);
                    if (context.mounted) _say(context, 'Saved to $path');
                  } on Object catch (error) {
                    if (context.mounted) {
                      _say(context, 'Screenshot failed: $error');
                    }
                  }
                },
        ),
      ],
      body: _RemoteScreenBody(
        label: 'Slow live · via $hostName',
        state: screen,
        device: device,
        onTap: (x, y) {
          if (device == null || busy) return;
          run(() => controller.tap(device, x, y));
        },
      ),
    );
  }
}

class _RemoteScreenBody extends StatelessWidget {
  const _RemoteScreenBody({
    required this.label,
    required this.state,
    required this.device,
    required this.onTap,
  });

  /// "Slow live · via" the host: always in sight, so the picture is never
  /// taken for a live stream.
  final String label;
  final RemoteScreenState state;
  final RemoteDevice? device;
  final void Function(int x, int y) onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final shot = state.shot;
    final error = state.error;
    final status = Padding(
      padding: const EdgeInsets.fromLTRB(Insets.md, Insets.sm, Insets.md, 0),
      child: Text(
        error == null || shot == null
            ? label
            : '$label · last picture failed: $error',
        key: const Key('remote-view-label'),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodySmall?.copyWith(
          color: error == null || shot == null
              ? theme.colorScheme.onSurfaceVariant
              : theme.colorScheme.error,
        ),
      ),
    );
    if (shot == null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          status,
          Expanded(
            child: PanePlaceholder(
              icon: error == null ? AppIcons.deviceMobile : AppIcons.warning,
              iconColor: error == null ? null : theme.colorScheme.error,
              message: error ?? 'Taking the first picture…',
            ),
          ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        status,
        Expanded(
          child: Padding(
            padding: const EdgeInsets.all(Insets.md),
            child: Center(
              child: AspectRatio(
                aspectRatio: shot.width / shot.height,
                child: LayoutBuilder(
                  builder: (context, constraints) => GestureDetector(
                    key: const Key('remote-view-screen'),
                    behavior: HitTestBehavior.opaque,
                    onTapUp: (details) {
                      final point = mapTapToDevice(
                        dx: details.localPosition.dx,
                        dy: details.localPosition.dy,
                        shownWidth: constraints.maxWidth,
                        shownHeight: constraints.maxHeight,
                        shot: shot,
                        device: device,
                      );
                      onTap(point.x, point.y);
                    },
                    child: Image.memory(
                      shot.bytes,
                      gaplessPlayback: true,
                      fit: BoxFit.fill,
                      semanticLabel: 'Screen of ${device?.name ?? 'device'}',
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
