/// What an MCP App's page may reach: the domains its resource declared in
/// `_meta.ui.csp`, and nothing else. A server's words go into a header, so a
/// domain that is no plain `https` or `wss` origin is dropped ([refused]).
class McpAppCsp {
  const McpAppCsp._({
    this.connect = const [],
    this.resource = const [],
    this.frame = const [],
    this.baseUri = const [],
    this.refused = const [],
  });

  factory McpAppCsp.fromMeta(Object? csp) {
    if (csp is! Map) return const McpAppCsp._();
    final refused = <String>[];
    List<String> domains(String key) {
      final listed = csp[key];
      if (listed is! List) return const [];
      final granted = <String>[];
      for (final domain in listed) {
        if (domain is String && _origin.stringMatch(domain) == domain) {
          granted.add(domain);
        } else {
          refused.add('$domain');
        }
      }
      return granted;
    }

    return McpAppCsp._(
      connect: domains('connectDomains'),
      resource: domains('resourceDomains'),
      frame: domains('frameDomains'),
      baseUri: domains('baseUriDomains'),
      refused: refused,
    );
  }

  static final _origin = RegExp(
    r'(?:https|wss)://(?:\*\.)?[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?(?::\d{1,5})?',
    caseSensitive: false,
  );

  final List<String> connect;
  final List<String> resource;
  final List<String> frame;
  final List<String> baseUri;

  /// What was declared and not granted.
  final List<String> refused;

  /// Every domain granted, once.
  Set<String> get domains => {...connect, ...resource, ...frame, ...baseUri};

  /// The sandbox page's policy, which the app's own document inherits.
  /// Stricter than the specification's template where it may be: no `'self'`,
  /// as the sandbox's own origin has nothing an app should load.
  String header({required String ancestor}) {
    String only(List<String> domains) =>
        domains.isEmpty ? "'none'" : domains.join(' ');
    final assets = [for (final domain in resource) ' $domain'].join();
    return [
      "default-src 'none'",
      "script-src 'unsafe-inline'$assets",
      "style-src 'unsafe-inline'$assets",
      'connect-src ${only(connect)}',
      'img-src data:$assets',
      'font-src ${only(resource)}',
      'media-src data:$assets',
      'frame-src ${only(frame)}',
      "object-src 'none'",
      'base-uri ${only(baseUri)}',
      "form-action 'none'",
      // CSP 3's word on WebRTC, which Chromium ignores (measured 2026-12-16).
      "webrtc 'block'",
      'frame-ancestors $ancestor',
    ].join('; ');
  }

  /// As `hostCapabilities.sandbox.csp` tells the page.
  Map<String, Object?> toJson() => {
    if (connect.isNotEmpty) 'connectDomains': connect,
    if (resource.isNotEmpty) 'resourceDomains': resource,
    if (frame.isNotEmpty) 'frameDomains': frame,
    if (baseUri.isNotEmpty) 'baseUriDomains': baseUri,
  };
}
