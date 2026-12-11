import 'dart:async';

import 'package:agent_cli/process.dart' show EnvironmentPath;
import 'package:karmashala_automations/store.dart' show CheckoutRows;
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_flutter_apps/flutter_apps.dart';

import '../../flutter/run_configurations.dart' show ConfiguredRun;
import '../peers/peer_checkout_sync.dart';
import '../peers/peer_link.dart';
import 'peer_tunnels.dart';
import 'run_streams.dart' show PeerLinkOf;

/// How long a peer's `flutter_apps` may take inside a merged listing before
/// it is a note instead.
const Duration kPeerAppsTimeout = Duration(seconds: 5);

/// How long one peer's `flutter_apps` answer is reused.
const Duration kPeerAppsFresh = Duration(seconds: 3);

/// The answer keys that hold a run's or an app's id on the machine that
/// hosts it, prefixed `<peer>/` on the way back.
const Set<String> _idKeys = {'paneId', 'appId', 'deviceId'};

/// The answer keys that hold prose an agent reads — never an address, which
/// holds an app id's text but is not one.
const Set<String> _proseKeys = {
  'summary',
  'text',
  'note',
  'livenessNote',
  'logNote',
};

/// One peer's part of a merged app listing: its `flutter_apps` rows, or why
/// there are none.
typedef PeerApps = ({
  String peerId,
  String peerName,
  List<Map<String, Object?>> rows,
  String? note,
});

/// Flutter runs on another machine, from this one
/// (docs/design/remote-devices.md P3): a checkout is synced into the peer's
/// mirror and run there with `hostRuns.flutterRun`; the run's apps are then
/// driven with `hostRuns.call`. Every id that comes back is prefixed
/// `<peer>/` — split on the first `/`, since an app id holds one of its own.
/// Refusals are [DataRefused] in words.
class PeerFlutterRuns {
  PeerFlutterRuns({
    required PeerLinkOf link,
    required Iterable<PeerLink> Function() links,
    this.sync,
    this.appsTimeout = kPeerAppsTimeout,
    this.appsFresh = kPeerAppsFresh,
    DateTime Function()? now,
  }) : _link = link,
       _links = links,
       _now = now ?? DateTime.now;

  final PeerLinkOf _link;
  final Iterable<PeerLink> Function() _links;
  final Duration appsTimeout;
  final Duration appsFresh;
  final DateTime Function() _now;

  /// Brings a peer's mirror up to a checkout before a run there; null until
  /// `serve` has one, which refuses every remote run in words.
  PeerCheckoutSync? sync;

  /// Answers a remote app's `vmServiceUri` as a listener on this machine
  /// that tunnels to it; null leaves the other machine's own address.
  PeerTunnels? tunnels;

  final _apps = <String, ({DateTime at, List<Map<String, Object?>> rows})>{};

  /// [id] split at its first `/` when the part before names a paired peer:
  /// an app id, which holds a `/` of its own, is remote only then.
  ({String peerId, String localId})? remoteApp(String? id) {
    final split = id == null ? null : splitRemoteDeviceId(id.trim());
    if (split == null || _link(split.peerId) == null) return null;
    return split;
  }

  /// [id] split at its first `/`: a device or pane id has none of its own,
  /// so any prefix is a peer's — paired or not, which [run] and [call] word.
  ({String peerId, String localId})? remoteId(String? id) =>
      id == null ? null : splitRemoteDeviceId(id.trim());

  /// Runs [resolved] — a run configuration resolved on this machine, its
  /// flags already in `arguments` — on [peerId]'s own [localDeviceId]: syncs
  /// [checkoutId]'s checkout into the peer's mirror, then starts it there.
  /// Answers the flutter_run tool's result with its ids prefixed.
  Future<Map<String, Object?>> runResolved({
    required CheckoutRows rows,
    required String checkoutId,
    required ConfiguredRun resolved,
    required String peerId,
    required String localDeviceId,
  }) async {
    final repository =
        rows.repository(checkoutId) ??
        (throw DataRefused.notFound(
          'No checkout with id $checkoutId. list_checkouts has them.',
        ));
    return run(
      peerId: peerId,
      localDeviceId: localDeviceId,
      checkoutId: checkoutId,
      checkoutPath: repository.path.path,
      directory: relativeProjectDirectory(repository.path, resolved.project),
      arguments: resolved.arguments,
    );
  }

  /// Syncs the checkout at [checkoutPath] to [peerId] under
  /// `peerProjectKey(checkoutId)`, then `flutter run` there in [directory]
  /// (relative, `/`-separated; null for the root) on [localDeviceId].
  Future<Map<String, Object?>> run({
    required String peerId,
    required String localDeviceId,
    required String checkoutId,
    required String checkoutPath,
    String? directory,
    List<String> arguments = const [],
  }) async {
    const tool = 'flutter_run';
    final link = _require(peerId, tool);
    final syncer =
        sync ??
        (throw const DataRefused.unavailable(
          'this server cannot copy a checkout to another machine yet, so it '
          'cannot run there',
        ));
    final project = peerProjectKey(checkoutId);
    try {
      await syncer.sync(
        peerId: peerId,
        checkoutPath: checkoutPath,
        project: project,
      );
    } on PeerUnavailable catch (error) {
      throw _unreachable(link, tool, error);
    } on DataRefused catch (error) {
      throw DataRefused(
        error.code,
        'Could not copy the checkout to ${link.peer.name} ($peerId): '
        '${error.message}',
      );
    }
    final answer = await _tunnelled(
      await _ask(
        link,
        tool,
        HostRunsFlutterRun(
          project: project,
          deviceId: localDeviceId,
          arguments: arguments,
          directory: directory,
        ),
      ),
      peerId,
    );
    _apps.remove(peerId);
    return {
      ..._map(prefixRunIds(answer, peerId)),
      'host': peerId,
      'hostName': link.peer.name,
    };
  }

  /// [tool] on [peerId] with that machine's own ids in [arguments]; the
  /// answer comes back with its ids prefixed.
  Future<Object?> call(
    String peerId,
    String tool,
    Map<String, Object?> arguments,
  ) async {
    final link = _require(peerId, tool);
    final asked = await _ask(
      link,
      tool,
      HostRunsCall(tool: tool, arguments: arguments),
    );
    if (tool == 'flutter_apps') await _keepListed(peerId, asked);
    final answer = await _tunnelled(asked, peerId);
    if (tool != 'flutter_logs' && tool != 'flutter_apps') _apps.remove(peerId);
    return prefixRunIds(answer, peerId);
  }

  /// [answer] — still in [peerId]'s own ids — with each app's VM service
  /// answered as this machine's tunnel to it ([PeerTunnels.rewrite]).
  Future<Object?> _tunnelled(Object? answer, String peerId) async =>
      await tunnels?.rewrite(answer, peerId) ?? answer;

  /// Closes the tunnels of [peerId]'s apps its `flutter_apps` [answer] no
  /// longer lists.
  Future<void> _keepListed(String peerId, Object? answer) async {
    final listed = answer is Map ? answer['apps'] : null;
    if (listed is! List) return;
    await tunnels?.keepOnly(peerId, {
      for (final row in _rows(listed)) ?(row['id'] as String?),
    });
  }

  /// Every connected peer's `flutter_apps` rows, ids prefixed and each row
  /// carrying `host` and `hostName`; a peer that is down or slow is a note.
  Future<List<PeerApps>> apps() =>
      Future.wait([for (final link in _links()) _appsOf(link)]);

  Future<PeerApps> _appsOf(PeerLink link) async {
    PeerApps noted(String note) =>
        (peerId: link.id, peerName: link.peer.name, rows: const [], note: note);
    if (!link.isConnected) {
      return noted('${link.peer.name} (${link.id}) is not connected.');
    }
    final cached = _apps[link.id];
    if (cached != null && _now().difference(cached.at) < appsFresh) {
      return (
        peerId: link.id,
        peerName: link.peer.name,
        rows: cached.rows,
        note: null,
      );
    }
    try {
      final asked = await link
          .request(const HostRunsCall(tool: 'flutter_apps', arguments: {}))
          .timeout(appsTimeout);
      await _keepListed(link.id, asked);
      final answer = await _tunnelled(asked, link.id);
      final rows = [
        for (final row in _rows(_map(answer)['apps']))
          {
            ...row,
            if (row['id'] case final String id)
              'id': remoteDeviceId(link.id, id),
            'host': link.id,
            'hostName': link.peer.name,
          },
      ];
      _apps[link.id] = (at: _now(), rows: rows);
      return (
        peerId: link.id,
        peerName: link.peer.name,
        rows: rows,
        note: null,
      );
    } on TimeoutException {
      return noted(
        '${link.peer.name} (${link.id}) did not list its Flutter apps within '
        '${appsTimeout.inSeconds}s.',
      );
    } on Object catch (error) {
      return noted(
        '${link.peer.name} (${link.id}) could not list its Flutter apps: '
        '${error is DataRefused ? error.message : error}',
      );
    }
  }

  /// Every connected peer's apps as [AttachedApp]s under prefixed ids, for
  /// the app's `flutter.apps`.
  Future<List<AttachedApp>> attachedApps() async => [
    for (final peer in await apps())
      for (final row in peer.rows) ?attachedAppFromToolRow(row),
  ];

  PeerLink _require(String peerId, String tool) =>
      _link(peerId) ??
      (throw DataRefused.notFound(
        '$tool: no machine "$peerId" is paired for devices here. '
        'list_devices names every device and the machine it is on.',
      ));

  Future<Object?> _ask(
    PeerLink link,
    String tool,
    DataRequest<Object?> request,
  ) async {
    try {
      return await link.request(request);
    } on PeerUnavailable catch (error) {
      throw _unreachable(link, tool, error);
    } on DataRefused catch (error) {
      throw DataRefused(
        error.code,
        '$tool on ${link.peer.name} (${link.id}): ${error.message}',
      );
    }
  }

  static DataRefused _unreachable(
    PeerLink link,
    String tool,
    PeerUnavailable error,
  ) => DataRefused.unavailable(
    '$tool: ${link.peer.name} (${link.id}) cannot be reached now — '
    '${error.message}',
  );
}

/// [project]'s folder inside [checkout], relative and `/`-separated, or
/// null when it is the checkout itself.
String? relativeProjectDirectory(
  EnvironmentPath checkout,
  EnvironmentPath project,
) {
  String norm(String path) {
    var out = path.replaceAll('\\', '/');
    while (out.endsWith('/')) {
      out = out.substring(0, out.length - 1);
    }
    return out;
  }

  final root = norm(checkout.path);
  final inner = norm(project.path);
  if (inner.toLowerCase() == root.toLowerCase()) return null;
  if (!inner.toLowerCase().startsWith('${root.toLowerCase()}/')) {
    throw DataRefused.invalid(
      '${project.path} is not inside the checkout ${checkout.path}, so it '
      'cannot be run from its copy on another machine.',
    );
  }
  return inner.substring(root.length + 1);
}

/// [json] — an answer from [peerId]'s flutter_* tools — with every run, app
/// and device id prefixed `<peer>/`: `paneId`, `appId` and `deviceId` at any
/// depth, the `ids` of `attachedApps`, and each `apps` row's `id`. Prose
/// that names one of those ids names it prefixed too, so an agent can quote
/// it back.
Object? prefixRunIds(Object? json, String peerId) {
  final ids = <String>{};
  void collect(Object? node, {String? key}) {
    switch (node) {
      case Map():
        for (final MapEntry(key: entryKey, :value) in node.entries) {
          if (_idKeys.contains(entryKey) && value is String) ids.add(value);
          collect(value, key: '$entryKey');
        }
      case List():
        for (final item in node) {
          if (key == 'ids' && item is String) ids.add(item);
          if (key == 'apps' && item is Map && item['id'] is String) {
            ids.add(item['id'] as String);
          }
          collect(item, key: key);
        }
    }
  }

  collect(json);
  // Longest first, so an id that holds another is replaced whole.
  final ordered = [...ids]..sort((a, b) => b.length.compareTo(a.length));
  String prose(String text) {
    if (ordered.isEmpty) return text;
    final pattern = RegExp(ordered.map(RegExp.escape).join('|'));
    return text.replaceAllMapped(
      pattern,
      (match) => remoteDeviceId(peerId, match[0]!),
    );
  }

  Object? walk(Object? node, {String? key}) => switch (node) {
    final Map<Object?, Object?> map => {
      for (final MapEntry(key: entryKey, :value) in map.entries)
        '$entryKey': _idKeys.contains(entryKey) && value is String
            ? remoteDeviceId(peerId, value)
            : (key == 'apps' && entryKey == 'id' && value is String)
            ? remoteDeviceId(peerId, value)
            : walk(value, key: '$entryKey'),
    },
    final List<Object?> list => [
      for (final item in list)
        key == 'ids' && item is String
            ? remoteDeviceId(peerId, item)
            : key == 'apps' && item is Map
            ? walk(item, key: 'apps')
            : walk(item, key: key),
    ],
    final String text when _proseKeys.contains(key) => prose(text),
    _ => node,
  };

  return walk(json);
}

/// One `flutter_apps` row (the tool's own JSON, id already prefixed) as an
/// [AttachedApp]; null for a row that does not read. Reload and restart run
/// on the machine that attached, so only whether it can is carried.
AttachedApp? attachedAppFromToolRow(Map<String, Object?> row) {
  try {
    T named<T extends Enum>(List<T> values, Object? name, T fallback) {
      for (final value in values) {
        if (value.name == name) return value;
      }
      return fallback;
    }

    final reloads = row['canHotReload'] == true;
    final label = row['label'] as String?;
    final host = row['hostName'] as String?;
    return AttachedApp(
      id: row['id']! as String,
      uri: Uri.parse(row['vmServiceUri']! as String),
      discovery: named(
        AppDiscovery.values,
        row['discoveredBy'],
        AppDiscovery.uriFile,
      ),
      reachability: named(
        AppReachability.values,
        row['reachability'],
        AppReachability.unreachable,
      ),
      observedAt: DateTime.parse(row['observedAt']! as String),
      label: label == null || host == null ? label : '$label on $host',
      sourcePath: row['sourceFile'] as String?,
      isolateId: row['isolateId'] as String?,
      detail: row['detail'] as String?,
      widgetLocations: named(
        WidgetLocationSupport.values,
        row['widgetLocations'],
        WidgetLocationSupport.unknown,
      ),
      reloadMethod: reloads ? 'reloadSources' : null,
      restartMethod: reloads ? 'hotRestart' : null,
    );
  } on Object {
    return null;
  }
}

Map<String, Object?> _map(Object? json) =>
    json is Map ? json.cast<String, Object?>() : {'result': json};

Iterable<Map<String, Object?>> _rows(Object? value) sync* {
  if (value is! List) return;
  for (final row in value) {
    if (row is Map) yield row.cast<String, Object?>();
  }
}
