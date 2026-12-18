/// How a physical iPhone or iPad reaches the Mac: a cable, or the local
/// network. The two behave differently enough to say — a network device drops
/// out when the phone sleeps, and installs over it are slower.
enum IosDeviceConnection {
  usb,
  network;

  /// devicectl's `connectionProperties.transportType`, or null for one this
  /// build does not know (and for a device that is not reachable at all).
  static IosDeviceConnection? fromTransport(Object? value) => switch (value) {
    'wired' => usb,
    'localNetwork' || 'network' || 'wifi' => network,
    _ => null,
  };
}

/// Where a physical iOS device stands, as far as devicectl can say. **Locked is
/// not here**: devicectl does not report it in a listing, only by refusing a
/// launch, which `describeDevicectlFailure` turns into words.
enum IosDeviceState {
  /// Paired, Developer Mode on, and its tunnel to the Mac is up.
  connected,

  /// Paired and reachable, but no tunnel yet — devicectl opens one on the next
  /// command, so this is usable.
  available,

  /// Seen, but not paired with this Mac: the trust prompt has not been
  /// accepted.
  unpaired,

  /// Paired, but Developer Mode is off, so nothing can be installed or run.
  developerModeOff,

  /// Paired before, and not reachable now: unplugged, asleep on another
  /// network, or turned off.
  unavailable;

  bool get isReady => this == connected || this == available;
}

/// One physical iPhone or iPad that `xcrun devicectl list devices` reported.
class IosPhysicalDevice {
  const IosPhysicalDevice({
    required this.udid,
    required this.name,
    required this.state,
    this.identifier,
    this.model,
    this.osVersion,
    this.connection,
  });

  /// The hardware udid — what `flutter run -d` and `devicectl --device` both
  /// accept, and so the one id this device is addressed by everywhere.
  final String udid;

  /// CoreDevice's own identifier (a UUID), kept so a caller that pasted it
  /// out of `devicectl` still finds the device.
  final String? identifier;

  final String name;

  /// The marketing name ("iPhone 15 Pro"), or the product type when that is
  /// all devicectl said.
  final String? model;

  final String? osVersion;

  final IosDeviceConnection? connection;

  final IosDeviceState state;

  bool get isReady => state.isReady;

  String get displayName => model == null ? name : '$name ($model)';

  /// Why it cannot be used now, in the caller's terms, or null when it can.
  String? get notReadyReason => switch (state) {
    IosDeviceState.connected || IosDeviceState.available => null,
    IosDeviceState.unpaired =>
      '$name is not paired with this Mac. Unlock it, connect it by cable, and '
          'accept "Trust This Computer" on the device (or pair it once in '
          'Xcode → Devices and Simulators).',
    IosDeviceState.developerModeOff =>
      '$name has Developer Mode off, so nothing can be installed or run on '
          'it. Turn it on in Settings → Privacy & Security → Developer Mode '
          'on the device; it restarts and asks to confirm.',
    IosDeviceState.unavailable =>
      '$name is paired but not reachable now — unplugged, asleep, or on '
          'another network. Connect it by cable, or unlock it on the same '
          'network as this Mac.',
  };
}
