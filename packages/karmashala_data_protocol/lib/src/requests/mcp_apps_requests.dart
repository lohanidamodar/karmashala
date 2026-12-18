part of '../data_request.dart';

/// Opens the MCP App that finished call [callId] of [sessionId] offers, and
/// answers the address of its page. The page is served on the server's own
/// loopback, so only a client on that machine may ask, and it opens there in
/// the person's browser.
final class McpAppOpen extends DataRequest<Uri> {
  const McpAppOpen({required this.sessionId, required this.callId});

  static const String name = 'mcpApps.open';

  /// In `welcome.features` when the server serves MCP Apps.
  static const String feature = 'mcpApps';

  final String sessionId;

  /// The call, as its transcript row's `app` names it.
  final String callId;

  @override
  String get kind => name;

  @override
  Map<String, Object?> argumentsToJson() => {
    'sessionId': sessionId,
    'callId': callId,
  };

  @override
  Object? resultToJson(Uri result) => '$result';

  @override
  Uri resultFromJson(Object? json) =>
      (json is String ? Uri.tryParse(json) : null) ??
      (throw const DataRefused(
        DataRefusalCode.failed,
        'the server answered no address for the app',
      ));
}

McpAppOpen? _mcpAppsRequestFromJson(String kind, _Arguments args) =>
    switch (kind) {
      McpAppOpen.name => McpAppOpen(
        sessionId: args.string('sessionId'),
        callId: args.string('callId'),
      ),
      _ => null,
    };
