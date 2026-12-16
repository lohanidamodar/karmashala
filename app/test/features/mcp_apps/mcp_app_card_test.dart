import 'package:agent_cli/read.dart' show TranscriptMessage;
import 'package:agent_cli/stream.dart' show McpAppRef, ToolActivity;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/core/capabilities/capabilities.dart';
import 'package:karmashala/src/features/git/application/remote_links.dart';
import 'package:karmashala/src/features/mcp_apps/application/mcp_app_opener.dart';
import 'package:karmashala/src/features/mcp_apps/presentation/mcp_app_card.dart';
import 'package:karmashala/src/features/sessions/presentation/chat_transcript.dart';
import 'package:karmashala/src/features/sessions/presentation/tool_run.dart';
import 'package:karmashala_ui/tokens.dart' show UiDensity;

import '../../support/fake_data_server.dart';
import '../sessions/chat_cards_support.dart';

const _app = McpAppRef(callId: 't1', server: 'shop', tool: 'show_cart');

Capabilities _capabilities({
  bool sameMachine = true,
  Set<String> features = const {'mcpApps', 'sessions.transcript'},
}) => Capabilities(
  client: const ClientCapabilities(
    systemIntegration: true,
    osToasts: true,
    localNotifications: false,
    localDevices: true,
    externalApps: true,
    fileDrop: true,
    relaunch: true,
    density: UiDensity.pointer,
    hostsServer: true,
    multicastLock: false,
    mediaPlayback: true,
    deviceName: 'desk',
    camera: false,
  ),
  server: ServerOffer(sameMachine: sameMachine, features: features),
);

/// The app an MCP server offers with a tool's result: its card in the chat,
/// and how it opens.
void main() {
  group('opening', () {
    Future<(McpAppOpener?, List<String>)> opener({
      Capabilities? capabilities,
      bool browser = true,
    }) async {
      final server = FakeDataServer();
      server.mcpApps['t1'] = Uri.parse('http://127.0.0.1:5/app/abc');
      final urls = <String>[];
      final container = ProviderContainer(
        overrides: [
          await server.override(),
          capabilitiesProvider.overrideWithValue(
            capabilities ?? _capabilities(),
          ),
          openExternalUrlProvider.overrideWithValue((url) async {
            urls.add(url);
            return browser;
          }),
        ],
      );
      addTearDown(container.dispose);
      return (container.read(mcpAppOpenerProvider), urls);
    }

    test('asks the server for the page and gives it to the browser', () async {
      final (open, urls) = await opener();
      expect(await open!('s1', _app), isNull);
      expect(urls, ['http://127.0.0.1:5/app/abc']);
    });

    test('says why when the server refuses, or no browser opens', () async {
      final (open, urls) = await opener();
      const gone = McpAppRef(callId: 'x', server: 'shop', tool: 'show_cart');
      expect(await open!('s1', gone), contains('run the tool again'));
      expect(urls, isEmpty);
      final (blind, _) = await opener(browser: false);
      expect(await blind!('s1', _app), contains('browser'));
    });

    test('is not offered on a phone, beside a server elsewhere, or by one '
        'too old', () async {
      for (final capabilities in [
        _capabilities(sameMachine: false),
        _capabilities(features: const {}),
      ]) {
        expect((await opener(capabilities: capabilities)).$1, isNull);
      }
    });
  });

  group('the card', () {
    Future<void> pump(
      WidgetTester tester,
      McpAppOpener? open, {
      Size size = const Size(1440, 900),
      double textScale = 1,
      McpAppRef app = _app,
    }) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [mcpAppOpenerProvider.overrideWithValue(open)],
          child: MaterialApp(
            home: MediaQuery(
              data: MediaQueryData(
                size: size,
                textScaler: TextScaler.linear(textScale),
              ),
              child: Scaffold(
                body: SingleChildScrollView(
                  child: McpAppCard(sessionId: 's1', app: app),
                ),
              ),
            ),
          ),
        ),
      );
    }

    final button = find.byKey(const ValueKey('mcp-app-open-t1'));

    testWidgets('opens its app once at a time', (tester) async {
      final asked = <(String, String)>[];
      await pump(tester, (sessionId, app) async {
        asked.add((sessionId, app.callId));
        await Future<void>.delayed(const Duration(seconds: 1));
        return null;
      });
      expect(find.text('App from shop'), findsOneWidget);
      await tester.tap(button);
      await tester.pump();
      await tester.tap(button);
      expect(asked, [('s1', 't1')]);
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(button);
      await tester.pump(const Duration(seconds: 1));
      expect(asked, hasLength(2));
    });

    testWidgets('says why it did not open, and clears it on the next try', (
      tester,
    ) async {
      final answers = ['The MCP server is gone.', null];
      await pump(tester, (_, _) async => answers.removeAt(0));
      await tester.tap(button);
      await tester.pump();
      expect(find.text('The MCP server is gone.'), findsOneWidget);
      await tester.tap(button);
      await tester.pump();
      expect(find.text('The MCP server is gone.'), findsNothing);
    });

    testWidgets('is nothing where no app can open', (tester) async {
      await pump(tester, null);
      expect(button, findsNothing);
      expect(tester.getSize(find.byType(McpAppCard)).height, 0);
    });

    for (final size in const [
      Size(360, 740),
      Size(720, 560),
      Size(1440, 900),
    ]) {
      for (final scale in const [1.0, 1.6]) {
        testWidgets('fits $size at text scale $scale, problem and all', (
          tester,
        ) async {
          await pump(
            tester,
            (_, _) async => 'The MCP server did not hand over this app: $scale',
            size: size,
            textScale: scale,
            app: const McpAppRef(
              callId: 't1',
              server: 'a-long-named-mcp-server-for-the-whole-company',
              tool: 'x',
            ),
          );
          await tester.tap(button);
          await tester.pump();
          expect(tester.takeException(), isNull);
          expect(tester.getRect(button).right, lessThanOrEqualTo(size.width));
        });
      }
    }
  });

  test('a call with an app is never folded into a run of calls', () {
    ChatMessage call({McpAppRef? app}) => ChatMessage(
      role: 'tool',
      text: '',
      tool: ToolActivity(name: 'mcp__shop__show_cart', app: app),
    );
    expect(isToolRunMember(call()), isTrue);
    expect(isToolRunMember(call(app: _app)), isFalse);
  });

  testWidgets('in the chat it hangs under its call, whose plain result '
      'stays', (tester) async {
    final harness = await ChatCardHarness.open(
      ChatCardSession.acp,
      messages: [
        TranscriptMessage(
          role: 'user',
          text: 'My cart',
          at: DateTime.utc(2026),
        ),
        TranscriptMessage(
          role: 'tool',
          text: '',
          tool: const ToolActivity(
            name: 'mcp__shop__show_cart',
            output: 'two items',
            app: _app,
          ),
          at: DateTime.utc(2026),
        ),
        TranscriptMessage(
          role: 'agent',
          text: 'There.',
          at: DateTime.utc(2026),
        ),
      ],
      overrides: [mcpAppOpenerProvider.overrideWithValue((_, _) async => null)],
    );
    addTearDown(harness.dispose);
    await harness.pump(tester);
    expect(find.text('Open app'), findsOneWidget);
    final result = tester.getTopLeft(find.textContaining('two items'));
    final card = tester.getTopLeft(find.byType(McpAppCard));
    expect(card.dy, greaterThan(result.dy));
    expect(tester.takeException(), isNull);
  });
}
