import 'dart:async';
import 'dart:convert';

import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:riverpod/riverpod.dart';

import '../../../core/util/failure_words.dart';
import '../../devices/application/remote_devices.dart';
import '../data/flutter_data.dart';

/// Runs on another machine's device (docs/design/remote-devices.md, P3): the
/// app's own server syncs the checkout there and runs it, and answers with
/// ids prefixed `<peerId>/` — the app only shows them and asks.

/// The peer [appId] runs on, or null for an app on the server's own machine.
/// An app id is a VM service's authority and path (`127.0.0.1:53119/AbCd=`),
/// so a local one's first part always holds a port; a remote one is that id
/// behind `<peerId>/`, and a peer id holds no `:`.
String? remoteAppPeerId(String appId) {
  final split = splitRemoteDeviceId(appId);
  if (split == null || split.peerId.contains(':')) return null;
  return split.peerId;
}

/// What to call the machine [peerId]: its name once the listing has it.
String remoteHostName(String peerId, RemoteDeviceListing? listing) {
  for (final host in listing?.hosts ?? const <RemoteHostGroup>[]) {
    if (host.peer.id == peerId) return host.peer.name;
  }
  return peerId;
}

/// `via <machine>` for an app on another machine, or null for one here.
String? remoteAppVia(String appId, RemoteDeviceListing? listing) {
  final peerId = remoteAppPeerId(appId);
  return peerId == null ? null : 'via ${remoteHostName(peerId, listing)}';
}

/// Whether any of [apps] runs on another machine — only then is the
/// machines' listing worth reading for their names.
bool anyRemoteApp(Iterable<String> appIds) =>
    appIds.any((id) => remoteAppPeerId(id) != null);

/// The remote pane a run start's answer names — `<peerId>/<paneId>` — or
/// null when it names none, or a pane on the server's own machine. The
/// answer is the server's sentence ("… in session mac/hosted-3."), or a JSON
/// object with a `paneId`.
String? remoteRunPaneIdIn(String answer) {
  String? found;
  try {
    final decoded = jsonDecode(answer);
    if (decoded is Map && decoded['paneId'] is String) {
      found = decoded['paneId'] as String;
    }
  } on FormatException {
    // A sentence, not JSON.
  }
  found ??= RegExp(r'\bsession (\S+?)\.?(?:\s|$)').firstMatch(answer)?.group(1);
  if (found == null) return null;
  return splitRemoteDeviceId(found) == null ? null : found;
}

/// One thing a remote run's output stream says.
sealed class RunOutputEvent {
  const RunOutputEvent();
}

/// Terminal text, escapes and all, decoded from the bytes the run printed.
final class RunOutputText extends RunOutputEvent {
  const RunOutputText(this.text);

  final String text;
}

/// The run stopped, or the machine went away: why, in the server's words.
final class RunOutputEnded extends RunOutputEvent {
  const RunOutputEnded(this.words);

  final String words;
}

/// A remote run's terminal output, followed from the app's own server
/// (`run.output`, keyed by the remote pane id).
class RemoteRunOutput {
  RemoteRunOutput(this._data);

  final FlutterData _data;

  /// [remotePaneId]'s output: its recent output first, then live, then one
  /// [RunOutputEnded] and done. Bytes split mid-character join up.
  Stream<RunOutputEvent> follow(String remotePaneId) {
    late final StreamController<RunOutputEvent> out;
    StreamSubscription<DataStreamItems>? source;
    var ended = false;
    late final ByteConversionSink decoder;

    void end(String words) {
      if (ended) return;
      ended = true;
      decoder.close();
      out
        ..add(RunOutputEnded(words))
        ..close();
      unawaited(source?.cancel());
    }

    void onBatch(DataStreamItems batch) {
      if (ended) return;
      for (final item in batch.items) {
        if (item is! Map || item['b'] is! String) continue;
        try {
          decoder.add(base64Decode(item['b']! as String));
        } on FormatException {
          // A chunk this build cannot read is skipped, not fatal.
        }
      }
      if (batch.dropped > 0) {
        out.add(
          RunOutputText(
            '\r\n… ${batch.dropped} '
            '${batch.dropped == 1 ? 'piece' : 'pieces'} of output not sent '
            '(this window fell behind)\r\n',
          ),
        );
      }
      if (batch.ended case final words?) end(words);
    }

    out = StreamController<RunOutputEvent>(
      onListen: () {
        decoder = const Utf8Decoder(allowMalformed: true)
            .startChunkedConversion(
              _TextSink((text) => out.add(RunOutputText(text))),
            );
        source = _data
            .runOutput(remotePaneId)
            .listen(
              onBatch,
              onError: (Object error) => end(describeFailure(error)),
              onDone: () => end('The output stream closed.'),
            );
      },
      onCancel: () async {
        ended = true;
        await source?.cancel();
      },
    );
    return out.stream;
  }
}

class _TextSink implements Sink<String> {
  _TextSink(this._onText);

  final void Function(String text) _onText;

  @override
  void add(String data) {
    if (data.isNotEmpty) _onText(data);
  }

  @override
  void close() {}
}

final remoteRunOutputProvider = Provider<RemoteRunOutput>(
  (ref) => RemoteRunOutput(ref.watch(flutterDataProvider)),
);

/// One device a run can go to, as the run bar offers it.
class RunDeviceChoice {
  const RunDeviceChoice({
    required this.id,
    required this.name,
    required this.detail,
    required this.ready,
  });

  /// What `FlutterRunStart` names it by: bare here, `<peerId>/<id>` elsewhere.
  final String id;
  final String name;

  /// Its kind and state, in a line: "Android emulator · running".
  final String detail;
  final bool ready;
}

/// One machine's devices for the run bar.
class RunDeviceGroup {
  const RunDeviceGroup({
    required this.title,
    required this.devices,
    this.peerId,
    this.note,
  });

  /// "This computer", or the other machine's name.
  final String title;

  /// Null for the server's own machine.
  final String? peerId;
  final List<RunDeviceChoice> devices;

  /// Why the machine offers nothing now — offline, refused — or null.
  final String? note;
}

RunDeviceChoice _choiceOf(RemoteDevice device) {
  final kind = switch (device.kind) {
    RemoteDeviceKind.android =>
      device.detail == 'emulator' ? 'Android emulator' : 'Android',
    RemoteDeviceKind.avd => 'Android emulator',
    RemoteDeviceKind.simulator => 'iOS Simulator',
    RemoteDeviceKind.iosDevice => 'iOS device',
  };
  final runtime =
      device.kind == RemoteDeviceKind.simulator ||
          device.kind == RemoteDeviceKind.iosDevice
      ? device.detail
      : null;
  final state = device.kind == RemoteDeviceKind.iosDevice
      ? (device.ready ? 'connected' : 'not connected')
      : (device.ready ? 'running' : 'not running');
  return RunDeviceChoice(
    id: device.id,
    name: device.name,
    detail: [kind, ?device.about, ?runtime, state].join(' · '),
    ready: device.ready,
  );
}

/// The run bar's devices, by machine: the server's own first, then each
/// other machine in the server's order — a machine with none still listed,
/// with why.
List<RunDeviceGroup> runDeviceGroups(RemoteDeviceListing listing) => [
  RunDeviceGroup(
    title: 'This computer',
    devices: [for (final device in listing.thisMachine) _choiceOf(device)],
  ),
  for (final host in listing.hosts)
    RunDeviceGroup(
      title: host.peer.name,
      peerId: host.peer.id,
      devices: [for (final device in host.devices) _choiceOf(device)],
      note: host.peer.state == DevicePeerState.connected
          ? null
          : devicePeerStateLine(host.peer),
    ),
];

/// [id] among [groups], with the machine it is on, or null when no group
/// lists it — a device a configuration names that is not seen now.
({RunDeviceChoice device, RunDeviceGroup group})? findRunDevice(
  List<RunDeviceGroup> groups,
  String id,
) {
  for (final group in groups) {
    for (final device in group.devices) {
      if (device.id == id) return (device: device, group: group);
    }
  }
  return null;
}
