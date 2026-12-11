/// Remote devices end to end (docs/design/remote-devices.md P1–P4): two real
/// servers in this process, "win" using the devices of "mac" over the sealed
/// LAN link on 127.0.0.1, paired with a real code. Only the bottom of mac is
/// fake — adb, xcrun, the live-screen producer and the Flutter loop — so the
/// bugs that appear only where the real pieces meet show up here.
///
/// Hermetic: nothing leaves the loopback, and nothing real but git runs.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_host/src/data/data_service.dart'
    show kDeviceRunsRefusal;
import 'package:karmashala_host/src/devices/peers/peer_checkout_sync.dart';
import 'package:karmashala_host/src/devices/server_device_claims.dart'
    show kPeerDeviceHolderPrefix;
import 'package:karmashala_remote/remote.dart' show Capability;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../runs/support/echo_server.dart';
import 'support/two_hosts.dart';

void main() {
  final hasGit = Process.runSync('git', ['--version']).exitCode == 0;

  late EchoServer vmService;
  late MacHost mac;
  late WinHost win;

  setUp(() async {
    vmService = await EchoServer.start();
    mac = await MacHost.start(vmServicePort: vmService.port);
    win = await WinHost.start();
    addTearDown(() async {
      await win.close();
      await mac.close();
    });
  });

  /// Pairs win with mac by a code `pair --grants <grants>` printed there,
  /// through `devicePeers.add` on win's own socket.
  Future<DevicePeer> pair([
    List<Capability> grants = const [
      Capability.deviceHost,
      Capability.deviceRuns,
    ],
  ]) async {
    final code = await mac.pairingCode(grants);
    final peer = await win.pair(code, mac.lanAddress);
    expect(peer.state, DevicePeerState.connected, reason: '${peer.detail}');
    return peer;
  }

  /// The id mac knows win's pairing by.
  Future<String> winDevice() async => (await win.peerStore.deviceId()).value;

  Map<String, Object?> rowWith(Object? rows, String key, String value) =>
      (rows! as List)
          .cast<Map<Object?, Object?>>()
          .firstWhere(
            (row) => row[key] == value,
            orElse: () => fail('no row with $key "$value" in $rows'),
          )
          .cast<String, Object?>();

  Matcher refusedWith(String words) => throwsA(
    predicate((Object? e) => '$e'.contains(words), 'an error saying "$words"'),
  );

  group('1. pairing', () {
    test('a code pairs win with mac: the peer is connected over the LAN and '
        'devicePeers.list names the machine', () async {
      final peer = await pair();
      expect(peer.id, 'mac');
      expect(peer.route, 'lan');

      // Mac kept the pairing with what it granted.
      final row = mac.companion.devices().single;
      expect(row.id, await winDevice());
      expect(row.capabilities.has(Capability.deviceHost), isTrue);
      expect(row.capabilities.has(Capability.deviceRuns), isTrue);

      final local = await win.localSocket();
      await until(
        () => win.devicePeers.peers.single.host != null,
        what: 'the peer\'s host info',
      );
      final listed = (await local.send(const DevicePeersList())).value;
      final host = listed.single.host!;
      expect(listed.single.state, DevicePeerState.connected);
      expect(host.name, 'studio-mac');
      expect(host.os, 'macos');
      expect(host.xcode, 'Xcode 16.2');
    });

    test('a device_host-only pairing is refused hostRuns.* in the documented '
        'words, while its devices still list', () async {
      await pair(const [Capability.deviceHost]);
      final link = win.devicePeers.link('mac')!;
      await expectLater(
        link.request(const HostRunsCall(tool: 'flutter_apps', arguments: {})),
        throwsA(
          isA<DataRefused>().having(
            (e) => e.message,
            'message',
            kDeviceRunsRefusal,
          ),
        ),
      );

      // flutter_run on one of its devices says the same, through the sync.
      final repo = GitRepo();
      win.addCheckout('rw', repo.path);
      await expectLater(
        win.tool('flutter_run', {
          'action': 'run',
          'checkoutId': 'rw',
          'deviceId': 'mac/$kMacSimulator',
        }),
        refusedWith(kDeviceRunsRefusal),
      );
      expect(mac.flutter.launches, isEmpty);

      final listing = await win.tool('list_devices', const {}) as Map;
      rowWith(listing['devices'], 'serial', 'mac/$kMacEmulator');
    }, skip: hasGit ? false : 'needs git');
  });

  group('2. list_devices merges mac\'s devices', () {
    void expectMerged(Map<Object?, Object?> listing) {
      final emulator = rowWith(
        listing['devices'],
        'serial',
        'mac/$kMacEmulator',
      );
      expect(emulator['host'], 'mac');
      expect(emulator['hostName'], 'mac');
      final simulator = rowWith(
        listing['simulators'],
        'udid',
        'mac/$kMacSimulator',
      );
      expect(simulator['host'], 'mac');
      final phone = rowWith(listing['iosDevices'], 'udid', 'mac/$kMacPhone');
      expect(phone['hostName'], 'mac');
      expect(phone['ready'], isTrue);
      final peers = (listing['peers']! as List).cast<Map<Object?, Object?>>();
      expect(peers.single['id'], 'mac');
      expect(peers.single['state'], 'connected');
    }

    test('through the MCP tool', () async {
      await pair();
      final listing = await win.tool('list_devices', const {});
      expectMerged(jsonDecode(jsonEncode(listing)) as Map);
    });

    test('through hostDevices.call from win\'s own socket', () async {
      await pair();
      final local = await win.localSocket();
      final answer = (await local.send(
        const HostDeviceCall(tool: 'list_devices', arguments: {}),
      )).value;
      expectMerged(answer! as Map);
    });
  });

  test('3. device_screenshot and device_tap on mac/<id> reach mac\'s '
      'driver with its own id, held there as peer:<device>', () async {
    await pair();
    final shot = await win.tool('device_screenshot', {
      'serial': 'mac/$kMacEmulator',
    });
    final blocks = ((shot! as Map)['_mcpContent']! as List)
        .cast<Map<Object?, Object?>>();
    final image = blocks.firstWhere((b) => b['type'] == 'image');
    expect(base64Decode(image['data']! as String), [0x89, 0x50, 0x4E, 0x47]);
    expect(
      mac.machine.commandLines.where((l) => l.contains('screencap')),
      isNotEmpty,
    );
    expect(
      mac.machine.commandLines.any((l) => l.contains('mac/')),
      isFalse,
      reason: 'mac is asked with its own ids only',
    );

    await win.tool('device_tap', {
      'serial': 'mac/$kMacEmulator',
      'x': 540,
      'y': 780,
    });
    expect(
      mac.machine.commandLines.where(
        (l) =>
            l.contains('-s $kMacEmulator') && l.contains('input tap 540 780'),
      ),
      isNotEmpty,
      reason: mac.machine.commandLines.join('\n'),
    );
    final held = mac.claims.registry.held.single;
    expect(held.deviceId, kMacEmulator);
    expect(
      held.holderSessionId,
      '$kPeerDeviceHolderPrefix${await winDevice()}',
    );
  });

  test('4. a live screen of mac/<id> opened on win carries mac\'s format and '
      'frames; a touch reaches mac\'s live session', () async {
    await pair();
    final local = await win.localSocket();
    final items = <Object?>[];
    final subscription = local
        .openStream(kDeviceScreenStream, 'mac/$kMacEmulator')
        .listen((batch) => items.addAll(batch.items));
    addTearDown(subscription.cancel);
    await until(
      () => mac.liveScreens.containsKey(kMacEmulator),
      what: 'mac starting the live screen',
    );
    final frame = DeviceScreenFrame(
      bytes: Uint8List.fromList([0, 0, 0, 1, 0x65, 7]),
      keyframe: true,
      ptsUs: 99,
    );
    mac.liveScreens[kMacEmulator]!.add(frame);
    await until(() => items.length >= 2, what: 'the format and a frame');
    expect(items, [
      {'t': 'format', 'codec': 'h264', 'width': 1080, 'height': 2400},
      frame.toJson(),
    ]);

    await local.send(
      const HostDeviceTouch(
        deviceId: 'mac/$kMacEmulator',
        touches: [
          DeviceTouch(kind: DeviceTouchKind.down, pointer: 0, fx: .25, fy: .5),
          DeviceTouch(kind: DeviceTouchKind.up, pointer: 0, fx: .25, fy: .5),
        ],
      ),
    );
    expect(mac.liveScreens[kMacEmulator]!.sink.events, [
      'down 0 0.25 0.5',
      'up 0 0.25 0.5',
    ]);
  });

  test('5. flutter_run on mac/<udid> copies the checkout — uncommitted and '
      'untracked work too — runs it there, and its tools, streams and VM '
      'service reach win', () async {
    await pair();
    final repo = GitRepo();
    win.addCheckout('rw', repo.path);
    repo
      ..write('lib/main.dart', 'void main() => print("edited");\n')
      ..write('lib/extra.dart', '// untracked\n');

    final first =
        await win.tool('flutter_run', {
              'action': 'run',
              'checkoutId': 'rw',
              'deviceId': 'mac/$kMacSimulator',
            })
            as Map;
    expect((first['run']! as Map)['paneId'], 'mac/hosted-1');
    expect(first['host'], 'mac');

    final device = await winDevice();
    final mirror = hostMirrorPath(
      mac.dataDir.path,
      device,
      peerProjectKey('rw'),
    );
    // As checked out there: this machine's git may write CRLF.
    String mirrored(String relative) => File(
      p.joinAll([mirror, ...relative.split('/')]),
    ).readAsStringSync().replaceAll('\r\n', '\n');
    expect(mirrored('lib/main.dart'), 'void main() => print("edited");\n');
    expect(mirrored('lib/extra.dart'), '// untracked\n');
    final launch = mac.flutter.launches.single;
    expect(launch.project, mirror);
    expect(launch.deviceId, kMacSimulator);
    expect(launch.sessionId, '$kPeerDeviceHolderPrefix$device');
    expect(win.log.where((l) => l.contains('full bundle')), hasLength(1));
    // The user's checkout is as it was: the edit still uncommitted.
    expect(repo.git(['status', '--porcelain']), contains('lib/main.dart'));

    // Another edit: the second run sends only what is new.
    repo.write('lib/main.dart', 'void main() => print("again");\n');
    await win.tool('flutter_run', {
      'action': 'run',
      'checkoutId': 'rw',
      'deviceId': 'mac/$kMacSimulator',
    });
    expect(mirrored('lib/main.dart'), 'void main() => print("again");\n');
    expect(
      win.log.where((l) => l.contains('incremental bundle')),
      hasLength(1),
      reason: win.log.join('\n'),
    );

    // The apps, prefixed, each VM service answered by a listener on win.
    final appId = mac.flutter.appIdOf('hosted-1');
    final apps = await win.tool('flutter_apps', const {}) as Map;
    final app = rowWith(apps['apps'], 'id', 'mac/$appId');
    final local = Uri.parse(app['vmServiceUri']! as String);
    expect(local.host, '127.0.0.1');
    expect(local.port, isNot(vmService.port));
    expect(app['remoteVmServiceUri'], 'ws://$appId/ws');

    final reloaded = await win.tool('flutter_reload', {'appId': 'mac/$appId'});
    expect(reloaded, isNotNull);
    final (tool, arguments, holder) = mac.flutter.calls.last;
    expect(tool, 'flutter_reload');
    expect(arguments['appId'], appId);
    expect(holder, '$kPeerDeviceHolderPrefix$device');

    // The tunnel: bytes written to win's listener come back from mac's echo.
    final socket = await Socket.connect(local.host, local.port);
    addTearDown(socket.destroy);
    final echoed = <int>[];
    socket.listen(echoed.addAll);
    socket.add(utf8.encode('ping'));
    await until(() => echoed.length >= 4, what: 'the echo through the tunnel');
    expect(utf8.decode(echoed), 'ping');

    // The run's output and the app's console, relayed.
    final link = await win.localSocket();
    final output = <Object?>[];
    final outputs = link
        .openStream(kRunOutputStream, 'mac/hosted-1')
        .listen((batch) => output.addAll(batch.items));
    addTearDown(outputs.cancel);
    await until(() => output.isNotEmpty, what: 'the run\'s output');
    mac.flutter.output['hosted-1']!.add(
      Uint8List.fromList(utf8.encode('Syncing files\n')),
    );
    await until(() => output.length >= 2, what: 'the run\'s live output');
    expect(
      [
        for (final item in output)
          utf8.decode(base64Decode((item! as Map)['b']! as String)),
      ],
      ['Launching lib/main.dart\n', 'Syncing files\n'],
    );

    final logs = <Object?>[];
    final console = link
        .openStream(kFlutterLogsStream, 'mac/$appId')
        .listen((batch) => logs.addAll(batch.items));
    addTearDown(console.cancel);
    await until(() => logs.isNotEmpty, what: 'the app\'s console');
    expect(logs.first, {'line': 'flutter: hello from $appId'});
  }, skip: hasGit ? false : 'needs git');

  // A revoked pairing never reads `refused` on win: mac's listener closes a
  // revoked device's hello without a word (by design, no oracle), which win
  // cannot tell from a dropped network. It reads `offline` at once, in words
  // that say the link dropped, and stays so.
  test('6. mac revoking the pairing: win\'s peer goes offline at once, its '
      'devices leave list_devices, and calls are refused in words', () async {
    await pair();
    await win.tool('device_tap', {
      'serial': 'mac/$kMacEmulator',
      'x': 1,
      'y': 1,
    });
    final before = mac.machine.commands.length;

    await mac.companion.revokeDevice(await winDevice());
    await until(
      () => win.devicePeers.peers.single.state == DevicePeerState.offline,
      what: 'win\'s peer going offline',
      within: const Duration(seconds: 10),
    );
    final peer = win.devicePeers.peers.single;
    expect(peer.detail, contains('dropped'));

    final listing =
        jsonDecode(jsonEncode(await win.tool('list_devices', const {}))) as Map;
    for (final key in ['devices', 'simulators', 'avds', 'iosDevices']) {
      final rows = (listing[key] as List?) ?? const [];
      expect(
        rows.where((row) => (row as Map).containsKey('host')),
        isEmpty,
        reason: key,
      );
    }
    expect(((listing['peers']! as List).single as Map)['state'], 'offline');
    expect(listing['peerNotes'], [contains('dropped')]);

    await expectLater(
      win
          .tool('device_tap', {'serial': 'mac/$kMacEmulator', 'x': 1, 'y': 1})
          .timeout(const Duration(seconds: 5)),
      refusedWith('cannot be reached now'),
    );
    final local = await win.localSocket();
    await expectLater(
      local
          .send(
            const HostDeviceCall(
              tool: 'device_screenshot',
              arguments: {'serial': 'mac/$kMacEmulator'},
            ),
          )
          .timeout(const Duration(seconds: 5)),
      refusedWith('cannot be reached now'),
    );
    expect(
      mac.machine.commands.length,
      before,
      reason: 'nothing reaches mac\'s devices after the revoke',
    );

    // Its server no longer knows the pairing: a fresh dial is not answered.
    expect(mac.companion.devices().single.revoked, isTrue);
  });
}
