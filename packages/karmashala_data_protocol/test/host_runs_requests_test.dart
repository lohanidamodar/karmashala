import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:test/test.dart';

void main() {
  test('every tunnel request reads back what it wrote, as a hostRuns one', () {
    final requests = <DataRequest<Object?>>[
      const HostRunsTunnelOpen('127.0.0.1:53119/AbCd='),
      const HostRunsTunnelWrite(tunnelId: 't1', offset: 12, base64: 'AAAA'),
      const HostRunsTunnelClose('t1'),
    ];
    for (final request in requests) {
      expect(request, isA<HostRunsRequest<Object?>>(), reason: request.kind);
      final back = DataRequest.fromJson(
        request.kind,
        request.argumentsToJson(),
      );
      expect(back.runtimeType, request.runtimeType, reason: request.kind);
      expect(back.argumentsToJson(), request.argumentsToJson());
    }
    final opened = const HostRunsTunnelOpen(
      'a',
    ).resultFromJson(const HostTunnelOpened('t9').toJson());
    expect(opened.tunnelId, 't9');
    expect(kTunnelBytesStream, 'tunnel.bytes');
  });

  test('every hostRuns request reads back what it wrote', () {
    final requests = <DataRequest<Object?>>[
      const HostRunsSyncBegin(project: 'p1', snapshot: 'abc', size: 10),
      const HostRunsSyncChunk(uploadId: 'u', offset: 0, base64: 'AAAA'),
      const HostRunsSyncCommit('u'),
      const HostRunsFlutterRun(
        project: 'p1',
        deviceId: 'ABC-UDID',
        arguments: ['--flavor', 'dev'],
      ),
      const HostRunsFlutterRun(
        project: 'p1',
        deviceId: 'emulator-5554',
        directory: 'app',
      ),
      const HostRunsCall(
        tool: 'flutter_reload',
        arguments: {'appId': '127.0.0.1:5/x='},
      ),
    ];
    for (final request in requests) {
      final back = DataRequest.fromJson(
        request.kind,
        request.argumentsToJson(),
      );
      expect(back.runtimeType, request.runtimeType, reason: request.kind);
      expect(back.argumentsToJson(), request.argumentsToJson());
    }
  });

  test('a sync start and a mirror round-trip', () {
    const start = HostSyncStart(uploadId: 'u', mirrorHead: 'abc');
    final back = const HostRunsSyncBegin(
      project: 'p',
      snapshot: 's',
      size: 1,
    ).resultFromJson(start.toJson());
    expect(back.uploadId, 'u');
    expect(back.mirrorHead, 'abc');
    expect(back.alreadyAt, isFalse);
    expect(
      const HostRunsSyncBegin(
        project: 'p',
        snapshot: 's',
        size: 1,
      ).resultFromJson({'alreadyAt': true}).alreadyAt,
      isTrue,
    );
    const mirror = HostMirror(
      path: '/Users/me/.karmashala/mirrors/p',
      head: 's',
    );
    final again = const HostRunsSyncCommit('u').resultFromJson(mirror.toJson());
    expect(again.path, mirror.path);
    expect(again.head, 's');
  });
}
