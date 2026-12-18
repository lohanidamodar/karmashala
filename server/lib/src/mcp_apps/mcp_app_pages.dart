import 'dart:convert';

/// The page Karmashala serves around an app, on its own origin: it frames the
/// sandbox, carries each message between it and the server, and asks the
/// person before a link opens. [nonce] admits its one script and style.
String mcpAppHostPage({
  required String nonce,
  required String title,
  required String server,
  required String session,
  required Iterable<String> domains,
  required bool border,
  required Uri sandbox,
}) {
  final reach = domains.isEmpty
      ? 'It declared no need of the network'
      : 'It may reach ${domains.join(', ')}';
  return '''
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>${_text(title)} · Karmashala</title>
<style nonce="$nonce">
:root { color-scheme: light dark; font: 14px/1.5 system-ui, sans-serif; }
body { margin: 0; background: Canvas; color: CanvasText; overflow-wrap: anywhere; }
header, main, #state { max-width: 1100px; margin: 0 auto; padding: 8px 16px; }
header strong { font-size: 1.1em; }
header p { margin: 2px 0 0; opacity: .75; font-size: .9em; }
iframe { display: block; width: 100%; height: 80px; border: 0; background: transparent; }
iframe.border { border: 1px solid GrayText; border-radius: 8px; box-sizing: border-box; }
#link { border: 1px solid GrayText; border-radius: 8px; box-sizing: border-box;
  max-width: 1100px; width: calc(100% - 32px); margin: 8px auto 0; padding: 8px 16px; }
button { font: inherit; min-height: 44px; padding: 4px 16px; margin: 4px 8px 4px 0; }
[hidden] { display: none; }
</style>
</head>
<body>
<header>
<strong>${_text(title)}</strong>
<p>An app from the MCP server “${_text(server)}”, sandboxed. ${_text(reach)}.</p>
<p>It may ask to run tools or send a message in ${_text(session)}. You approve those in Karmashala.</p>
</header>
<div id="link" role="dialog" aria-label="Open a link" hidden>
<p>The app wants to open <b id="url"></b></p>
<button id="yes">Open link</button><button id="no">Don’t open</button>
</div>
<p id="state" role="status">Opening the app…</p>
<main><iframe id="app" title="${_text(title)}"${border ? ' class="border"' : ''} referrerpolicy="no-referrer" sandbox="allow-scripts allow-same-origin allow-forms"></iframe></main>
<script nonce="$nonce">
${_hostScript.replaceFirst('__SANDBOX__', _script('$sandbox')).replaceFirst('__ORIGIN__', _script(sandbox.origin))}
</script>
</body>
</html>
''';
}

const _hostScript = r'''
'use strict';
(() => {
  const SANDBOX = __SANDBOX__, ORIGIN = __ORIGIN__;
  const frame = document.getElementById('app');
  const state = document.getElementById('state');
  const bar = document.getElementById('link');
  const dark = matchMedia('(prefers-color-scheme: dark)');
  let html = null, ready = false, ended = false, link = null;

  const surface = () => ({
    theme: dark.matches ? 'dark' : 'light',
    width: frame.clientWidth,
    locale: navigator.language,
    timeZone: Intl.DateTimeFormat().resolvedOptions().timeZone,
    touch: matchMedia('(pointer: coarse)').matches,
  });
  const ws = new WebSocket(
    location.origin.replace('http', 'ws') + location.pathname + '/bridge');
  const tell = (message) => {
    if (ws.readyState === WebSocket.OPEN) ws.send(JSON.stringify(message));
  };
  const post = (message) => frame.contentWindow.postMessage(message, ORIGIN);
  const load = () => {
    if (!ready || html === null) return;
    post({
      jsonrpc: '2.0',
      method: 'ui/notifications/sandbox-resource-ready',
      params: { html },
    });
    html = null;
    state.hidden = true;
  };
  const end = (words) => {
    if (ended) return;
    ended = true;
    frame.remove();
    bar.hidden = true;
    state.textContent = words;
    state.hidden = false;
  };
  const answerLink = (opened) => {
    if (!link) return;
    if (opened) window.open(link.url, '_blank', 'noopener,noreferrer');
    tell({ t: 'link', id: link.id, opened });
    link = null;
    bar.hidden = true;
  };

  addEventListener('message', (event) => {
    if (event.source !== frame.contentWindow || event.origin !== ORIGIN) return;
    const message = event.data;
    if (message && message.method === 'ui/notifications/sandbox-proxy-ready') {
      ready = true;
      load();
      return;
    }
    tell({ t: 'app', message });
  });
  ws.onopen = () => {
    tell({ t: 'hello', surface: surface() });
    frame.src = SANDBOX;
  };
  ws.onmessage = (event) => {
    const said = JSON.parse(event.data);
    if (ended) return;
    switch (said.t) {
      case 'page': html = said.html; load(); break;
      case 'app': post(said.message); break;
      case 'size': frame.style.height = said.height + 'px'; break;
      case 'link':
        if (link) { tell({ t: 'link', id: said.id, opened: false }); break; }
        link = said;
        document.getElementById('url').textContent = said.url;
        bar.hidden = false;
        document.getElementById('no').focus();
        break;
      case 'end': end(said.reason); break;
    }
  };
  ws.onclose = () => end(
    'Karmashala closed this app. Open it again from the conversation.');
  document.getElementById('yes').onclick = () => answerLink(true);
  document.getElementById('no').onclick = () => answerLink(false);

  let width = 0, moving = 0;
  const moved = () => {
    clearTimeout(moving);
    moving = setTimeout(() => tell({ t: 'surface', surface: surface() }), 150);
  };
  dark.addEventListener('change', moved);
  new ResizeObserver(() => {
    if (frame.clientWidth === width) return;
    width = frame.clientWidth;
    moved();
  }).observe(frame);
})();
''';

/// The sandbox, on an origin of its own: it puts the app in an opaque-origin
/// frame, under the policy this page was served with, and passes messages
/// both ways but for the `sandbox-` ones, which are its and the host's alone.
String mcpAppSandboxPage({required String host}) =>
    '''
<!doctype html>
<html>
<head>
<meta charset="utf-8">
<style>html,body{margin:0;height:100%}iframe{display:block;border:0;width:100%;height:100%}</style>
</head>
<body>
<script>
${_sandboxScript.replaceFirst('__HOST__', _script(host))}
</script>
</body>
</html>
''';

const _sandboxScript = r'''
'use strict';
(() => {
  const HOST = __HOST__, RESERVED = 'ui/notifications/sandbox-';
  // WebRTC reaches any address, and Chromium honours no policy against it: its
  // constructors go before the app's first script. Known gap: a frame the app
  // nests inside itself gets fresh ones, which nothing here can take away.
  const NO_WEBRTC = '<script>for (const name of ["RTCPeerConnection", ' +
    '"webkitRTCPeerConnection"]) Object.defineProperty(window, name, ' +
    '{ value: undefined });document.currentScript.remove();<\/script>';
  const reserved = (m) =>
    m && typeof m.method === 'string' && m.method.startsWith(RESERVED);
  let app = null;
  addEventListener('message', (event) => {
    const message = event.data;
    if (event.source === parent && event.origin === HOST) {
      if (reserved(message)) {
        if (app || message.method !== RESERVED + 'resource-ready') return;
        app = document.createElement('iframe');
        app.setAttribute('sandbox', 'allow-scripts allow-forms');
        app.setAttribute('referrerpolicy', 'no-referrer');
        app.srcdoc = NO_WEBRTC + message.params.html;
        document.body.appendChild(app);
      } else if (app) {
        app.contentWindow.postMessage(message, '*');
      }
    } else if (app && event.source === app.contentWindow && !reserved(message)) {
      parent.postMessage(message, HOST);
    }
  });
  parent.postMessage(
    { jsonrpc: '2.0', method: RESERVED + 'proxy-ready', params: {} }, HOST);
})();
''';

/// The host page's own policy: its script, its style, its socket and the one
/// frame.
String mcpAppHostPolicy({
  required String nonce,
  required String socket,
  required String sandbox,
}) => [
  "default-src 'none'",
  "script-src 'nonce-$nonce'",
  // The frame's height is set from script, which `style-src` does not gate.
  "style-src 'nonce-$nonce'",
  'connect-src $socket',
  'frame-src $sandbox',
  "base-uri 'none'",
  "form-action 'none'",
  "frame-ancestors 'none'",
].join('; ');

String _text(String value) =>
    const HtmlEscape(HtmlEscapeMode.attribute).convert(value);

/// [value] as a JavaScript string no markup can end.
String _script(String value) => jsonEncode(value).replaceAll('<', r'<');
