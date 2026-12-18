import 'dart:io';

import '../domain/device_driver.dart';
import '../domain/device_files.dart';
import '../domain/device_input.dart';
import '../domain/device_state.dart';
import '../domain/device_target.dart';
import 'devicectl_service.dart';

/// What remains on a physical iPhone, said in every refusal: an agent reading
/// only "unsupported" writes the whole device off.
const String _stillAvailable =
    'Still available on it: list_devices, device_install_app, '
    'device_launch_app, device_terminate_app and device_open_url (with an '
    'appId).';

/// The way to see and drive an app on a physical iPhone from here.
const String _whatToDoInstead =
    'To see and drive the app, use an iOS Simulator, or run it on this phone '
    'with flutter_run and drive it with the flutter_* tools (flutter_logs, '
    'flutter_pick_widget, flutter_reload).';

/// What a ready physical iPhone still cannot do, for a listing's
/// `missingReason`: the line that stops an agent trying to screenshot it.
const String kIosDeviceLimits =
    'A physical iPhone: no screenshot, tap, typing, UI dump, logs or live '
    'screen — devicectl cannot. device_install_app, device_launch_app and '
    'device_terminate_app work, and flutter_run takes its udid. $_whatToDoInstead';

/// [DeviceDriver] for a physical iPhone or iPad over `xcrun devicectl`. Honest
/// about how little that is: devicectl installs, launches, stops and lists
/// apps, and has no way to capture, touch or read the screen, nor to read a
/// log after the fact.
class PhysicalIosDeviceDriver implements DeviceDriver {
  PhysicalIosDeviceDriver({required this.devicectl, required this.target});

  final DevicectlService devicectl;

  @override
  final IosDeviceTarget target;

  @override
  String get id => 'devicectl';

  @override
  String get displayName => 'devicectl';

  String get _udid => target.id;

  @override
  Set<DeviceCapability> get capabilities => const {
    DeviceCapability.installApp,
    DeviceCapability.appLifecycle,
    // Opening a link only — every other state change refuses on its own.
    DeviceCapability.deviceState,
  };

  @override
  bool can(DeviceCapability capability) => capabilities.contains(capability);

  @override
  String? missingReason(DeviceCapability capability) {
    if (can(capability)) return null;
    final name = target.label;
    return switch (capability) {
      DeviceCapability.screenshot ||
      DeviceCapability.input ||
      DeviceCapability.keys ||
      DeviceCapability.uiTree =>
        '$name is a physical iPhone, and devicectl cannot capture, tap, type '
            'into or read the screen of one — there is no WebDriverAgent '
            'signed for it. $_stillAvailable $_whatToDoInstead',
      DeviceCapability.logs =>
        'devicectl cannot read a physical iPhone\'s log after the fact: it '
            'only streams the console of an app it is launching, for as long '
            'as that app runs. $_stillAvailable To read $name\'s app output, '
            'run it with flutter_run and read flutter_logs, or use an iOS '
            'Simulator, whose log device_logcat reads.',
      DeviceCapability.powerOff =>
        '$name is a physical device: nothing here turns somebody\'s phone '
            'off. device_stop_emulator is for emulators and simulators.',
      DeviceCapability.files => kIosFileAccessUnsupported,
      _ => '$name cannot do this over devicectl. $_stillAvailable',
    };
  }

  /// Named for the type's sake: nothing on this device takes a coordinate.
  @override
  CoordinateSpace get coordinateSpace => CoordinateSpace.points;

  Never _refuse(DeviceCapability capability) =>
      throw DeviceRefusal(missingReason(capability)!);

  @override
  Future<DeviceScreenshot> screenshot() async =>
      _refuse(DeviceCapability.screenshot);

  @override
  Future<ScreenRead> describeScreen() async => _refuse(DeviceCapability.uiTree);

  @override
  Future<void> tap(int x, int y) async => _refuse(DeviceCapability.input);

  @override
  Future<void> type(String text) async => _refuse(DeviceCapability.input);

  @override
  Future<KeyPress> pressKey(DeviceKey key) async =>
      _refuse(DeviceCapability.keys);

  @override
  Future<DeviceLogRead> readLog({
    String? filter,
    String? level,
    int lines = 200,
  }) async => _refuse(DeviceCapability.logs);

  @override
  Future<InstalledApp> installApp(String path) async {
    final lower = path.toLowerCase();
    if (lower.endsWith('.apk')) {
      throw DeviceRefusal(
        '$path is an Android build and ${target.label} is an iPhone. Give a '
        'device-built .app or an .ipa, or install this onto an Android device.',
      );
    }
    final normalised = lower.replaceAll(r'\', '/');
    if (normalised.contains('/iphonesimulator/') ||
        normalised.contains('-iphonesimulator/')) {
      throw DeviceRefusal(
        '$path is a simulator build, and ${target.label} is a physical '
        'device: the simulator slice does not run on a phone. Build for a '
        'device (flutter build ios, which lands in '
        'build/ios/iphoneos/Runner.app) and pass that, or use flutter_run.',
      );
    }
    final isApp = lower.endsWith('.app') || lower.endsWith('.app/');
    final isIpa = lower.endsWith('.ipa');
    if (!isApp && !isIpa) {
      throw DeviceRefusal(
        'devicectl installs a .app bundle or an .ipa, and $path is neither.',
      );
    }
    if (isApp && !Directory(path).existsSync()) {
      throw DeviceRefusal(
        'There is no .app bundle at $path on this Mac. A .app is a directory, '
        'and a Flutter device build lands in build/ios/iphoneos/Runner.app.',
      );
    }
    if (isIpa && !File(path).existsSync()) {
      throw DeviceRefusal('There is no .ipa at $path on this Mac.');
    }
    final bundleId = await devicectl.installApp(_udid, path);
    return InstalledApp(
      path: path,
      appId: bundleId,
      note: bundleId == null
          ? 'devicectl did not report the bundle id, so device_launch_app '
                'needs it from you.'
          : 'Launch it with device_launch_app(appId: "$bundleId"). The phone '
                'must be unlocked for the launch.',
    );
  }

  @override
  Future<LaunchedApp> launchApp(
    String appId, {
    String? activity,
    bool relaunch = false,
  }) async {
    if (activity != null && activity.trim().isNotEmpty) {
      throw DeviceRefusal(
        'activity is an Android idea and ${target.label} is an iPhone: an iOS '
        'app has one entry point. Drop activity to launch the app.',
      );
    }
    final pid = await devicectl.launchApp(
      _udid,
      appId,
      terminateExisting: relaunch,
    );
    return LaunchedApp(
      appId: appId,
      pid: pid,
      note:
          '${relaunch ? 'Any running copy was terminated first, so this is a '
                    'cold start.' : 'An already-running app is brought to '
                    'the front — pass relaunch=true for a cold start.'} '
          'This is a physical iPhone: its screen cannot be read from here. '
          '$_whatToDoInstead',
    );
  }

  @override
  Future<void> terminateApp(String appId) async {
    await devicectl.terminateApp(_udid, appId);
  }

  /// The apps installed on the phone — not part of [DeviceDriver], which has
  /// no listing verb; here for the callers that hold this driver.
  Future<List<IosInstalledApp>> listApps() => devicectl.listApps(_udid);

  @override
  Future<String> powerOff() async => _refuse(DeviceCapability.powerOff);

  Never _noFiles() => throw const DeviceRefusal(kIosFileAccessUnsupported);

  @override
  Future<List<DeviceFileRoot>> fileRoots() async => _noFiles();

  @override
  Future<DeviceDirectoryListing> listDirectory(String path) async => _noFiles();

  @override
  Future<DeviceFileEntry?> stat(String path) async => _noFiles();

  @override
  Future<DeviceFileTransfer> pullFile({
    required String devicePath,
    required String hostPath,
  }) async => _noFiles();

  @override
  Future<DeviceFileTransfer> pushFile({
    required String hostPath,
    required String devicePath,
    bool overwrite = false,
  }) async => _noFiles();

  @override
  Future<DeviceFileTransfer> copyWithinDevice({
    required String from,
    required String to,
    bool move = false,
    bool overwrite = false,
  }) async => _noFiles();

  @override
  Future<void> deletePath(String path, {bool recursive = false}) async =>
      _noFiles();

  @override
  Future<void> makeDirectory(String path) async => _noFiles();

  @override
  Future<String> changeState(DeviceStateChange change) async {
    final name = target.label;
    switch (change) {
      case OpenUrlChange(:final url, :final appId):
        if (appId == null || appId.trim().isEmpty) {
          throw DeviceRefusal(
            'devicectl opens a link on a physical iPhone by launching an app '
            'with it, so it needs the app: pass appId (your app\'s bundle id, '
            'or com.apple.mobilesafari for a web page).',
          );
        }
        await devicectl.launchApp(_udid, appId.trim(), payloadUrl: url);
        return 'Launched ${appId.trim()} on $name with $url. Its screen cannot '
            'be read from here; check the app\'s own output (flutter_logs).';
      case AppearanceChange() ||
          FontScaleChange() ||
          LocaleChange() ||
          RotationChange() ||
          NetworkChange() ||
          PermissionChange() ||
          ClearAppDataChange():
        throw DeviceRefusal(
          'devicectl cannot change the settings of a physical iPhone — '
          'appearance, text size, language, rotation, network, permissions '
          'and app data are set on the phone itself ($name). An iOS '
          'Simulator takes these from device_set_state. Opening a link is the '
          'one change devicectl makes here (device_open_url with appId).',
        );
    }
  }
}
