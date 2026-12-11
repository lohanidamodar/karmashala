import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart'
    show DevicePeerState;
import 'package:karmashala_device_pane/ports.dart' show DeviceOtherHosts;
import 'package:karmashala_device_pane/widgets.dart';
import 'package:karmashala_ui/icons.dart';

import '../../../app/shell/workbench_tabs.dart';
import '../application/remote_devices.dart';

/// The other machines' groups in the Devices list: each machine's name and
/// how its link stands, then its running devices and the ones to start. A
/// machine that is not connected is its state line alone.
class RemoteDeviceHosts extends ConsumerStatefulWidget {
  const RemoteDeviceHosts({super.key});

  @override
  ConsumerState<RemoteDeviceHosts> createState() => _RemoteDeviceHostsState();
}

class _RemoteDeviceHostsState extends ConsumerState<RemoteDeviceHosts> {
  final _booting = <String>{};
  final _failures = <String, String>{};

  Future<void> _boot(RemoteDevice device) async {
    setState(() {
      _booting.add(device.id);
      _failures.remove(device.id);
    });
    try {
      await ref.read(remoteDevicesServiceProvider).boot(device);
    } on Object catch (error) {
      if (mounted) setState(() => _failures[device.id] = '$error');
    } finally {
      if (mounted) setState(() => _booting.remove(device.id));
      await ref.read(remoteDeviceListingProvider.notifier).refresh(force: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final listing = ref.watch(remoteDeviceListingProvider);
    final hosts = listing.value?.hosts ?? const <RemoteHostGroup>[];
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final host in hosts) ..._host(host),
        if (listing.hasError)
          DeviceListNote(
            'Could not read the other machines\' devices: ${listing.error}',
          ),
      ],
    );
  }

  List<Widget> _host(RemoteHostGroup host) {
    final peer = host.peer;
    final running = [
      for (final device in host.devices)
        if (device.ready) device,
    ];
    final idle = [
      for (final device in host.devices)
        if (device.canBoot) device,
    ];
    final other = [
      for (final device in host.devices)
        if (!device.ready && !device.canBoot) device,
    ];
    return [
      DeviceHostHeader(
        key: Key('device-host-${peer.id}'),
        title: peer.name,
        subtitle: devicePeerStateLine(peer),
      ),
      if (peer.state == DevicePeerState.connected) ...[
        if (host.devices.isEmpty)
          const DeviceListNote('No devices, emulators or simulators there.'),
        if (running.isNotEmpty || other.isNotEmpty) ...[
          const SizedBox(height: DeviceListMetrics.sectionGap),
          const DeviceSectionHeader(title: 'Connected'),
          for (final device in running)
            DeviceRow(
              key: Key('remote-device-${device.id}'),
              title: device.name,
              meta: device.detail,
              subtitle: device.hasScreen
                  ? 'running · slow live'
                  : remoteIosDeviceStateLine(device),
              actions: [
                // A physical iPhone has no screen to show from here.
                if (device.hasScreen)
                  DeviceRowAction(
                    key: Key('remote-view-${device.id}'),
                    icon: AppIcons.eye,
                    tooltip: 'Live view',
                    onPressed: () => openRemoteDevicePreviewTab(ref, device.id),
                  ),
              ],
            ),
          for (final device in other)
            DeviceRow(
              key: Key('remote-device-${device.id}'),
              title: device.name,
              meta: device.kind == RemoteDeviceKind.iosDevice
                  ? device.detail
                  : null,
              subtitle: device.kind == RemoteDeviceKind.iosDevice
                  ? remoteIosDeviceStateLine(device)
                  : device.state,
            ),
        ],
        if (idle.isNotEmpty) ...[
          const SizedBox(height: DeviceListMetrics.sectionGap),
          const DeviceSectionHeader(title: 'To start'),
          for (final device in idle)
            DeviceRow(
              key: Key('remote-device-${device.id}'),
              title: device.name,
              meta: device.detail,
              subtitle: _booting.contains(device.id)
                  ? 'starting…'
                  : _failures[device.id],
              actions: [
                DeviceRowAction(
                  key: Key('remote-boot-${device.id}'),
                  icon: AppIcons.playCircle,
                  tooltip: 'Start ${device.name}',
                  primary: true,
                  busy: _booting.contains(device.id),
                  onPressed: () => _boot(device),
                ),
              ],
            ),
        ],
      ],
    ];
  }
}

/// A physical iPhone's state in a line a person can act on: what it can do
/// when connected, what to fix on the phone when not.
String remoteIosDeviceStateLine(RemoteDevice device) => [
  ?device.about,
  switch (device.state) {
    'connected' || 'available' => 'apps and flutter run, no screen',
    'unpaired' => 'not paired — trust this Mac on the phone',
    'developerModeOff' => 'Developer Mode is off on the phone',
    'unavailable' => 'not reachable — connect or unlock it',
    final other => other,
  },
].join(' · ');

/// The Devices pane's port for the other machines, as the app fills it.
DeviceOtherHosts? remoteDeviceHostsPort(Ref ref) {
  final listing = ref.watch(remoteDeviceListingProvider);
  return DeviceOtherHosts(
    present: !(listing.value?.isEmpty ?? true),
    section: (_) => const RemoteDeviceHosts(),
    refresh: () => ref.read(remoteDeviceListingProvider.notifier).refresh(),
  );
}
