/// A device's live screen and input over the host protocol
/// (docs/design/remote-devices.md, P2): the `device.screen` stream's items
/// and the touches a viewer sends back.
library;

import 'dart:convert';
import 'dart:typed_data';

/// The source name of a device's live screen. The key is the device id as
/// the server serving the stream names it — `<peer>/<id>` on a server that
/// relays it from a peer. Each item is a [DeviceScreenItem] as JSON.
const String kDeviceScreenStream = 'device.screen';

/// How a live screen is encoded.
enum DeviceScreenCodec {
  /// Annex-B H.264 access units (Android, from scrcpy). A keyframe carries
  /// its SPS/PPS, so a viewer may start at any keyframe.
  h264,

  /// Whole JPEG images (an iOS Simulator, from WebDriverAgent's MJPEG).
  jpeg;

  static DeviceScreenCodec? parse(Object? wire) {
    for (final codec in values) {
      if (codec.name == wire) return codec;
    }
    return null;
  }
}

/// One item of a [kDeviceScreenStream].
sealed class DeviceScreenItem {
  const DeviceScreenItem();

  Map<String, Object?> toJson();

  /// The item [json] is, or null for one this build cannot read — a viewer
  /// skips it rather than failing the stream.
  static DeviceScreenItem? fromJson(Object? json) {
    if (json is! Map) return null;
    final map = json.cast<String, Object?>();
    try {
      return switch (map['t']) {
        'format' => DeviceScreenFormat._from(map),
        'frame' => DeviceScreenFrame._from(map),
        _ => null,
      };
    } on Object {
      return null;
    }
  }
}

/// What the frames after it are: sent first, and again whenever the size or
/// codec changes (a rotation).
final class DeviceScreenFormat extends DeviceScreenItem {
  const DeviceScreenFormat({
    required this.codec,
    required this.width,
    required this.height,
  });

  final DeviceScreenCodec codec;

  /// The picture's size in pixels — of the encoded picture, which may be
  /// scaled down from the device's own screen.
  final int width;
  final int height;

  factory DeviceScreenFormat._from(Map<String, Object?> json) =>
      DeviceScreenFormat(
        codec: DeviceScreenCodec.parse(json['codec'])!,
        width: json['width']! as int,
        height: json['height']! as int,
      );

  @override
  Map<String, Object?> toJson() => {
    't': 'format',
    'codec': codec.name,
    'width': width,
    'height': height,
  };
}

/// One encoded picture: an access unit or a JPEG.
final class DeviceScreenFrame extends DeviceScreenItem {
  const DeviceScreenFrame({
    required this.bytes,
    required this.keyframe,
    this.ptsUs,
  });

  final Uint8List bytes;

  /// Whether a viewer may start (or resume after a drop) here. Every JPEG is.
  final bool keyframe;

  /// The presentation time in microseconds, when the producer gave one.
  final int? ptsUs;

  factory DeviceScreenFrame._from(Map<String, Object?> json) =>
      DeviceScreenFrame(
        bytes: base64Decode(json['b']! as String),
        keyframe: json['k'] == true,
        ptsUs: json['pts'] as int?,
      );

  @override
  Map<String, Object?> toJson() => {
    't': 'frame',
    'b': base64Encode(bytes),
    if (keyframe) 'k': true,
    'pts': ?ptsUs,
  };
}

/// What a viewer's finger did, in fractions (0..1) of the picture it was
/// shown, so a viewer needs no knowledge of the device's own size.
enum DeviceTouchKind { down, move, up, cancel }

final class DeviceTouch {
  const DeviceTouch({
    required this.kind,
    required this.pointer,
    required this.fx,
    required this.fy,
    this.held = Duration.zero,
  });

  final DeviceTouchKind kind;
  final int pointer;
  final double fx;
  final double fy;

  /// How long the pointer was down, on [DeviceTouchKind.up].
  final Duration held;

  Map<String, Object?> toJson() => {
    'kind': kind.name,
    'pointer': pointer,
    'fx': fx,
    'fy': fy,
    if (held > Duration.zero) 'heldMs': held.inMilliseconds,
  };

  static DeviceTouch fromJson(Map<String, Object?> json) => DeviceTouch(
    kind: DeviceTouchKind.values.byName(json['kind']! as String),
    pointer: json['pointer']! as int,
    fx: (json['fx']! as num).toDouble(),
    fy: (json['fy']! as num).toDouble(),
    held: Duration(milliseconds: json['heldMs'] as int? ?? 0),
  );
}
