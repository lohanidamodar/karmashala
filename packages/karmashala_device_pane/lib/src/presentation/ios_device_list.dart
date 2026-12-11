import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:karmashala_devices/karmashala_devices.dart';

import '../application/ios_device_providers.dart';
import 'device_list_row.dart';
import 'device_section_header.dart';

/// The physical iPhones and iPads on this Mac (devicectl): each with its state
/// and no actions — devicectl cannot show or touch a phone's screen, and the
/// apps and `flutter run` on it go through the agent tools and the run bar.
/// Off macOS, or with none, the section is not there.
class IosDeviceList extends ConsumerWidget {
  const IosDeviceList({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!ref.watch(hostCanRunSimulatorsProvider)) {
      return const SizedBox.shrink();
    }
    final devices =
        ref.watch(physicalIosDevicesProvider).asData?.value ??
        const <IosPhysicalDevice>[];
    if (devices.isEmpty) return const SizedBox.shrink();
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: DeviceListMetrics.sectionGap),
        const DeviceSectionHeader(title: 'iPhones and iPads'),
        for (final device in devices)
          DeviceRow(
            key: Key('ios-device-${device.udid}'),
            title: device.name,
            meta: _meta(device),
            subtitle: iosDeviceStateLine(device),
          ),
      ],
    );
  }
}

/// The short fact beside the name — the iOS version, as a simulator row shows
/// its runtime. The row sets it on one unwrapped line, so the model goes in
/// the state line under the name instead.
String? _meta(IosPhysicalDevice device) =>
    device.osVersion == null ? null : 'iOS ${device.osVersion}';

/// A physical iPhone's model and state in a line a person can act on.
String iosDeviceStateLine(IosPhysicalDevice device) =>
    [?device.model, _stateWords(device)].join(' · ');

String _stateWords(IosPhysicalDevice device) => switch (device.state) {
  IosDeviceState.connected || IosDeviceState.available =>
    'connected${switch (device.connection) {
      IosDeviceConnection.usb => ' by USB',
      IosDeviceConnection.network => ' over the network',
      null => '',
    }} · apps and flutter run, no screen',
  IosDeviceState.unpaired => 'not paired — trust this Mac on the phone',
  IosDeviceState.developerModeOff => 'Developer Mode is off on the phone',
  IosDeviceState.unavailable => 'not reachable — connect or unlock it',
};
