import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart'
    show DeviceScreenCodec, DeviceScreenFormat, splitRemoteDeviceId;
import 'package:karmashala_device_pane/pane.dart'
    show configureDeviceLivePlayer, openOrRelease;
import 'package:karmashala_device_pane/providers.dart' show SimulatorFrames;
import 'package:karmashala_device_pane/widgets.dart' show DeviceTouchSurface;
import 'package:karmashala_devices/devices.dart' show DeviceGestureSink;
import 'package:karmashala_ui/icons.dart';
import 'package:karmashala_ui/panes.dart';
import 'package:karmashala_ui/tokens.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../../core/util/failure_words.dart';
import '../application/remote_devices.dart';
import '../application/remote_live_screen.dart';

/// A device on another machine. Live when the host streams its screen
/// (`device.screen`, P2): the picture as it changes, touches sent as they
/// happen. Otherwise "slow live": its screen taken again every
/// [kRemoteScreenInterval] while this is shown, a tap on it sent as
/// `device_tap`. Home, Back, Start and a screenshot to file either way.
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
    final live = ref.watch(remoteLiveScreenProvider(deviceId));
    final screen = ref.watch(remoteScreenProvider(deviceId));
    final controller = ref.read(remoteScreenProvider(deviceId).notifier);
    final busy = screen.busy;
    final format = live.format;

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
          onPressed: screen.shot == null && !live.isLive
              ? null
              : () async {
                  try {
                    final path = await controller.save(name);
                    if (context.mounted) _say(context, 'Saved to $path');
                  } on Object catch (failure) {
                    if (context.mounted) {
                      _say(
                        context,
                        'Screenshot failed: ${describeFailure(failure)}',
                      );
                    }
                  }
                },
        ),
      ],
      body: live.isLive && format != null
          ? _RemoteLiveBody(
              label: [
                'Live · via $hostName',
                if (live.touchRefused case final refused?)
                  'touches refused: $refused',
              ].join(' · '),
              format: format,
              videoUrl: live.videoUrl,
              deviceName: device?.name ?? name,
              sink: ref.read(remoteLiveScreenProvider(deviceId).notifier).sink,
              jpegFrames: ref
                  .read(remoteLiveScreenProvider(deviceId).notifier)
                  .jpegFrames,
              onPlayerFailed: ref
                  .read(remoteLiveScreenProvider(deviceId).notifier)
                  .playerFailed,
            )
          : _RemoteScreenBody(
              label: [
                'Slow live · via $hostName',
                if (live.ended case final ended?) 'live view ended: $ended',
              ].join(' · '),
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

/// The line over the picture saying which view it is and through whom:
/// always in sight, so slow live is never taken for a live stream.
class _RemoteStatusLine extends StatelessWidget {
  const _RemoteStatusLine({required this.text, this.failed = false});

  final String text;
  final bool failed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(Insets.md, Insets.sm, Insets.md, 0),
      child: Text(
        text,
        key: const Key('remote-view-label'),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodySmall?.copyWith(
          color: failed
              ? theme.colorScheme.error
              : theme.colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }
}

class _RemoteLiveBody extends StatelessWidget {
  const _RemoteLiveBody({
    required this.label,
    required this.format,
    required this.videoUrl,
    required this.deviceName,
    required this.sink,
    required this.jpegFrames,
    required this.onPlayerFailed,
  });

  final String label;
  final DeviceScreenFormat format;
  final Uri? videoUrl;
  final String deviceName;
  final DeviceGestureSink sink;
  final Stream<Uint8List> Function() jpegFrames;
  final void Function(String words) onPlayerFailed;

  @override
  Widget build(BuildContext context) {
    final url = videoUrl;
    final Widget picture = switch (format.codec) {
      DeviceScreenCodec.jpeg => _RemoteJpegPicture(frames: jpegFrames),
      DeviceScreenCodec.h264 when url != null => _RemoteVideoPicture(
        url: url,
        onFailed: onPlayerFailed,
      ),
      DeviceScreenCodec.h264 => const SizedBox.expand(),
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _RemoteStatusLine(text: label),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.all(Insets.md),
            child: Center(
              child: AspectRatio(
                aspectRatio: format.width / format.height,
                child: Semantics(
                  label: 'Live screen of $deviceName',
                  image: true,
                  child: DeviceTouchSurface(
                    key: const Key('remote-view-live'),
                    sink: sink,
                    child: ColoredBox(
                      color: Theme.of(
                        context,
                      ).colorScheme.surfaceContainerHighest,
                      child: picture,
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

/// JPEG frames decoded newest-first and painted as they come.
class _RemoteJpegPicture extends StatefulWidget {
  const _RemoteJpegPicture({required this.frames});

  final Stream<Uint8List> Function() frames;

  @override
  State<_RemoteJpegPicture> createState() => _RemoteJpegPictureState();
}

class _RemoteJpegPictureState extends State<_RemoteJpegPicture> {
  late final SimulatorFrames _frames = SimulatorFrames(widget.frames());

  @override
  void dispose() {
    unawaited(_frames.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<ui.Image?>(
    valueListenable: _frames.image,
    builder: (context, image, _) => image == null
        ? const SizedBox.expand()
        : RawImage(
            key: const Key('remote-view-live-image'),
            image: image,
            fit: BoxFit.fill,
            // The frames are already pixels; and a new image each frame, so no
            // mipmaps.
            scale: 1,
            filterQuality: FilterQuality.low,
          ),
  );
}

/// The H.264 picture: a video player on the loopback URL the live screen
/// serves, set up as the local live view's is.
class _RemoteVideoPicture extends StatefulWidget {
  const _RemoteVideoPicture({required this.url, required this.onFailed});

  final Uri url;
  final void Function(String words) onFailed;

  @override
  State<_RemoteVideoPicture> createState() => _RemoteVideoPictureState();
}

class _RemoteVideoPictureState extends State<_RemoteVideoPicture> {
  Player? _player;
  VideoController? _video;
  var _disposed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_open());
  }

  Future<void> _open() async {
    try {
      final player = Player(
        configuration: const PlayerConfiguration(
          // A live view wants the newest frame, not a smooth buffer.
          bufferSize: 256 * 1024,
          logLevel: MPVLogLevel.error,
          protocolWhitelist: ['file', 'tcp', 'http'],
        ),
      );
      final video = await openOrRelease(
        open: () async {
          await configureDeviceLivePlayer(
            (player.platform as NativePlayer).setProperty,
          );
          final video = VideoController(player);
          await player.open(Media(widget.url.toString()));
          return video;
        },
        release: player.dispose,
      );
      if (_disposed) {
        await player.dispose();
        return;
      }
      setState(() {
        _player = player;
        _video = video;
      });
    } on Object catch (failure) {
      if (!_disposed) widget.onFailed(describeFailure(failure));
    }
  }

  @override
  void dispose() {
    _disposed = true;
    final player = _player;
    if (player != null) unawaited(player.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final video = _video;
    if (video == null) return const SizedBox.expand();
    return Video(
      controller: video,
      fit: BoxFit.fill,
      controls: NoVideoControls,
      filterQuality: FilterQuality.medium,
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

  /// "Slow live · via" the host.
  final String label;
  final RemoteScreenState state;
  final RemoteDevice? device;
  final void Function(int x, int y) onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final shot = state.shot;
    final error = state.error;
    final status = _RemoteStatusLine(
      text: error == null || shot == null
          ? label
          : '$label · last picture failed: $error',
      failed: error != null && shot != null,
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
