import 'dart:typed_data';

import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:test/test.dart';

void main() {
  test('screen items round-trip, and an unknown one is skipped', () {
    const format = DeviceScreenFormat(
      codec: DeviceScreenCodec.h264,
      width: 576,
      height: 1024,
    );
    final back =
        DeviceScreenItem.fromJson(format.toJson())! as DeviceScreenFormat;
    expect(back.codec, DeviceScreenCodec.h264);
    expect(back.width, 576);

    final frame = DeviceScreenFrame(
      bytes: Uint8List.fromList([0, 0, 0, 1, 0x65]),
      keyframe: true,
      ptsUs: 42,
    );
    final again =
        DeviceScreenItem.fromJson(frame.toJson())! as DeviceScreenFrame;
    expect(again.bytes, [0, 0, 0, 1, 0x65]);
    expect(again.keyframe, isTrue);
    expect(again.ptsUs, 42);

    expect(DeviceScreenItem.fromJson({'t': 'audio'}), isNull);
    expect(DeviceScreenItem.fromJson({'t': 'format', 'codec': 'vp9'}), isNull);
    expect(DeviceScreenItem.fromJson('nonsense'), isNull);
  });

  test('hostDevices.touch carries its touches in order', () {
    final request =
        DataRequest.fromJson('hostDevices.touch', {
              'deviceId': 'mac/emulator-5554',
              'touches': [
                {'kind': 'down', 'pointer': 0, 'fx': 0.5, 'fy': 0.25},
                {
                  'kind': 'up',
                  'pointer': 0,
                  'fx': 0.5,
                  'fy': 0.25,
                  'heldMs': 80,
                },
              ],
            })
            as HostDeviceTouch;
    expect(request.deviceId, 'mac/emulator-5554');
    expect(request.touches.map((t) => t.kind), [
      DeviceTouchKind.down,
      DeviceTouchKind.up,
    ]);
    expect(request.touches.last.held, const Duration(milliseconds: 80));
    expect((request.argumentsToJson()['touches']! as List).first, {
      'kind': 'down',
      'pointer': 0,
      'fx': 0.5,
      'fy': 0.25,
    });
  });
}
