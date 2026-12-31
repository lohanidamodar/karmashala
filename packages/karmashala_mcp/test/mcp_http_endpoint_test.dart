import 'dart:convert';
import 'dart:io';

import 'package:karmashala_mcp/protocol.dart';
import 'package:test/test.dart';

/// What a body the endpoint cannot take is answered with, over real HTTP.
void main() {
  late HttpServer http;
  late HttpClient client;

  setUp(() async {
    final endpoint = McpHttpEndpoint(
      server: McpServer(
        name: 'test',
        version: '1',
        catalogue: () => const [],
        invoke: (_, _, _) async => null,
      ),
      callers: McpCallerRegistry(),
    )..token = 'secret';
    http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    http.listen(endpoint.handle);
    client = HttpClient();
  });
  tearDown(() async {
    client.close(force: true);
    await http.close(force: true);
  });

  Future<(int, Map<String, Object?>)> post(
    List<int> body, {
    bool chunked = false,
  }) async {
    final request = await client.postUrl(
      Uri.parse('http://127.0.0.1:${http.port}/mcp/secret'),
    );
    if (!chunked) request.contentLength = body.length;
    request.add(body);
    final response = await request.close();
    final text = await utf8.decodeStream(response);
    final reply = jsonDecode(text) as Map<String, Object?>;
    return (response.statusCode, reply['error']! as Map<String, Object?>);
  }

  final tooLarge = List<int>.filled(1024 * 1024 + 1, 0x20);

  test('one over the limit is 413, its length told or not', () async {
    for (final chunked in [false, true]) {
      final (status, error) = await post(tooLarge, chunked: chunked);
      expect(status, HttpStatus.requestEntityTooLarge);
      expect(error['message'], contains('1 MiB'));
    }
  });

  test('one that is not UTF-8 is 400', () async {
    final (status, error) = await post([0x22, 0xff, 0xfe, 0x22]);
    expect(status, HttpStatus.badRequest);
    expect(error['code'], McpErrorCode.invalidRequest);
  });
}
