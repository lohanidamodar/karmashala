import 'dart:convert';

import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:test/test.dart';

/// Opening an MCP App, through the envelope as JSON text.
void main() {
  Map<String, Object?> overTheWire(Map<String, Object?> json) =>
      (jsonDecode(jsonEncode(json)) as Map).cast<String, Object?>();

  const request = McpAppOpen(sessionId: 's1', callId: 't1');

  test('the request and its address round-trip', () {
    final read = DataEnvelope.readRequest(
      overTheWire(DataEnvelope.request(1, request)),
    );
    final asked = read.request! as McpAppOpen;
    expect((asked.sessionId, asked.callId), ('s1', 't1'));
    final url = Uri.parse('http://127.0.0.1:5/app/abc');
    final answer = DataEnvelope.readAnswer(
      overTheWire(DataEnvelope.answer(1, request, DataReply(url, 2, const []))),
      request,
    );
    expect(answer.value, url);
  });

  test('a request without its call is refused', () {
    final json = DataEnvelope.request(1, request);
    final text = jsonEncode(json).replaceFirst('"callId":"t1"', '"x":1');
    final read = DataEnvelope.readRequest(
      (jsonDecode(text) as Map).cast<String, Object?>(),
    );
    expect(read.refusal, isNotNull);
  });

  test('a capability names it', () => expect(McpAppOpen.feature, 'mcpApps'));
}
