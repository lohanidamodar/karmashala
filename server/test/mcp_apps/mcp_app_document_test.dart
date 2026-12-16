import 'dart:convert';

import 'package:karmashala_host/src/mcp_apps/mcp_app_csp.dart';
import 'package:karmashala_host/src/mcp_apps/mcp_app_document.dart';
import 'package:test/test.dart';

/// What an MCP server's `resources/read` answer becomes: a page, the policy
/// it runs under, or a refusal in words.
void main() {
  const uri = 'ui://shop/cart';

  Map<String, Object?> read({
    String at = uri,
    Object? mimeType = 'text/html;profile=mcp-app',
    Object? text = '<p>cart</p>',
    Object? blob,
    Object? ui,
  }) => {
    'contents': [
      {
        'uri': at,
        'mimeType': mimeType,
        'text': ?text,
        'blob': ?blob,
        '_meta': {'ui': ?ui},
      },
    ],
  };

  Matcher refused(String words) => throwsA(
    isA<McpAppRefusal>().having((r) => r.message, 'message', contains(words)),
  );

  group('the page', () {
    test('is read from text, with its border wish', () {
      final page = McpAppDocument.fromRead(
        read(ui: {'prefersBorder': false}),
        uri: uri,
      );
      expect(page.html, '<p>cart</p>');
      expect(page.prefersBorder, isFalse);
      expect(page.csp.domains, isEmpty);
    });

    test('is read from base64', () {
      final page = McpAppDocument.fromRead(
        read(text: null, blob: base64Encode(utf8.encode('<p>é</p>'))),
        uri: uri,
      );
      expect(page.html, '<p>é</p>');
    });

    test('may space and case its type as it likes', () {
      final page = McpAppDocument.fromRead(
        read(mimeType: 'Text/HTML; profile=mcp-app'),
        uri: uri,
      );
      expect(page.html, isNotEmpty);
    });

    test('is refused when it is another type, another address, empty, '
        'unreadable or too large', () {
      McpAppDocument parse(Map<String, Object?> json) =>
          McpAppDocument.fromRead(json, uri: uri);
      expect(() => parse(read(mimeType: 'text/html')), refused('text/html'));
      expect(() => parse(read(at: 'ui://shop/other')), refused(uri));
      expect(() => parse({'contents': <Object?>[]}), refused(uri));
      expect(() => parse(const {}), refused(uri));
      expect(() => parse(read(text: null)), refused('no page'));
      expect(() => parse(read(text: null, blob: '%%')), refused('no page'));
      expect(
        () => parse(read(text: 'x' * (kMcpAppMaxHtml + 1))),
        refused('too large'),
      );
    });
  });

  group('the policy', () {
    const ancestor = 'http://127.0.0.1:5';

    Map<String, String> directives(Object? csp) => {
      for (final part in McpAppCsp.fromMeta(
        csp,
      ).header(ancestor: ancestor).split('; '))
        part.split(' ').first: part.split(' ').skip(1).join(' '),
    };

    test('reaches nothing when none is declared', () {
      expect(directives(null), {
        'default-src': "'none'",
        'script-src': "'unsafe-inline'",
        'style-src': "'unsafe-inline'",
        'connect-src': "'none'",
        'img-src': 'data:',
        'font-src': "'none'",
        'media-src': 'data:',
        'frame-src': "'none'",
        'object-src': "'none'",
        'base-uri': "'none'",
        'form-action': "'none'",
        'webrtc': "'block'",
        'frame-ancestors': ancestor,
      });
    });

    test('opens each declared domain only where it was declared', () {
      final policy = directives({
        'connectDomains': ['https://api.example.com', 'wss://live.example.com'],
        'resourceDomains': ['https://*.cdn.example.com'],
        'frameDomains': ['https://maps.example.com:8443'],
        'baseUriDomains': ['https://base.example.com'],
      });
      expect(
        policy['connect-src'],
        'https://api.example.com wss://live.example.com',
      );
      for (final name in ['script-src', 'style-src']) {
        expect(policy[name], "'unsafe-inline' https://*.cdn.example.com");
      }
      expect(policy['img-src'], 'data: https://*.cdn.example.com');
      expect(policy['font-src'], 'https://*.cdn.example.com');
      expect(policy['frame-src'], 'https://maps.example.com:8443');
      expect(policy['base-uri'], 'https://base.example.com');
    });

    test('drops what is no plain https or wss domain, and says which', () {
      final bad = [
        'https://a.com; script-src *',
        'https://a.com,https://b.com',
        'https://a.com b.com',
        "'unsafe-eval'",
        '*',
        'https:',
        'https://*',
        'http://127.0.0.1:47821',
        'http://example.com',
        'data:',
        'javascript:alert(1)',
        'https://user@a.com',
        'https://a.com\n',
        'https://a.com\nX: y',
        7,
      ];
      final csp = McpAppCsp.fromMeta({
        'connectDomains': [...bad, 'https://ok.example.com'],
      });
      expect(csp.connect, ['https://ok.example.com']);
      expect(csp.refused, hasLength(bad.length));
    });

    test('is the default for a shape it does not know', () {
      for (final odd in [
        '*',
        3,
        <Object?>[],
        {'connectDomains': 'https://a.com'},
      ]) {
        expect(McpAppCsp.fromMeta(odd).domains, isEmpty);
      }
    });

    test('tells the page only what it was granted', () {
      final csp = McpAppCsp.fromMeta({
        'connectDomains': ['https://a.com', 'http://b.com'],
      });
      expect(csp.toJson(), {
        'connectDomains': ['https://a.com'],
      });
    });
  });
}
