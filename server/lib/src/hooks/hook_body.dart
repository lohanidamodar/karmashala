import 'dart:convert';

import 'package:karmashala_host_protocol/protocol.dart' show AgentHookEvent;

AgentHookEvent? _event;
String? _json;

/// [hook]'s body as JSON. The checkpoints, the status and the inbox each read
/// it, in one turn, and a body can be a megabyte: encoded once, and only the
/// last hook's is held.
String hookBodyJson(AgentHookEvent hook) {
  if (identical(_event, hook)) return _json!;
  final json = jsonEncode(hook.body);
  _event = hook;
  return _json = json;
}
