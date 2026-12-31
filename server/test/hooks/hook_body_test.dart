import 'dart:convert';

import 'package:karmashala_host/src/hooks/hook_body.dart';
import 'package:karmashala_host_protocol/protocol.dart' show AgentHookEvent;
import 'package:test/test.dart';

void main() {
  AgentHookEvent hook(Map<String, Object?> body) => AgentHookEvent(
    agent: 'claudeCode',
    event: 'PostToolUse',
    receivedAt: DateTime.utc(2026),
    body: body,
  );

  test('one hook is encoded once, and never answers for another', () {
    final first = hook({'tool_name': 'Read'});
    final second = hook({'tool_name': 'Edit'});
    final json = hookBodyJson(first);
    expect(jsonDecode(json), first.body);
    expect(hookBodyJson(first), same(json));
    expect(jsonDecode(hookBodyJson(second)), second.body);
    expect(jsonDecode(hookBodyJson(first)), first.body);
  });
}
