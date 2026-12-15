import 'dart:convert';
import 'dart:io';

import 'package:agent_cli/descriptors.dart' show AgentIds;
import 'package:agent_cli/read.dart' show ImportedSession;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/app/karmashala_app.dart';
import 'package:karmashala/src/app/shell/side_panel.dart';
import 'package:karmashala/src/app/shell/side_panel_state.dart';
import 'package:karmashala/src/features/explorer/application/session_context.dart';
import 'package:karmashala/src/features/media/application/session_media_providers.dart';
import 'package:karmashala/src/features/media/presentation/session_media_panel.dart';

import '../../support/fixtures.dart';
import '../../support/image_reads.dart';
import '../../support/temp_directory.dart';
import '../terminal/fake_instance.dart';
import '../../support/fake_data_server.dart';
import 'package:agent_cli/process.dart';
import '../../support/test_machine.dart';
import 'session_media_fixture.dart';

/// The Media surface, as the context panel's More menu actually offers it.
///
/// The list itself is tested next door; what this pins is that the surface is
/// reachable at all — the complaint that started this work was that a pasted
/// picture was *nowhere*, and a panel behind an entry nobody can find would be
/// the same complaint again.
void main() {
  late TestMachine db;
  late FakeDataServer server;

  setUp(() {
    db = TestMachine();
    server = FakeDataServer()
      ..environmentRows.upsert(localHostEnvironment(testTime));
  });

  Future<ProviderContainer> pumpApp(WidgetTester tester) async {
    final container = fakeTerminalContainer(
      machine: db,
      data: await server.override(),
    );
    addTearDown(container.dispose);
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const KarmashalaApp(),
      ),
    );
    await tester.pumpAndSettle();
    return container;
  }

  test('Media is offered in the context panel\'s More menu', () {
    expect(SidePanelSurface.offered(), contains(SidePanelSurface.media));
    expect(ContextTab.of(SidePanelSurface.media), ContextTab.more);
    // Not scoped to a checkout: it describes the *session* on screen, so the
    // repository context line above the scoped surfaces would be answering a
    // question nobody asked here.
    expect(SidePanelSurface.media.scopedToRepository, isFalse);
    expect(SidePanel.iconFor(SidePanelSurface.media).fontPackage, 'picons');
  });

  testWidgets('the More menu opens the media panel', (tester) async {
    final container = await pumpApp(tester);

    container.read(sidePanelProvider.notifier).show(SidePanelSurface.changes);
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('More ▾'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(SidePanelSurface.media.label).last);
    await tester.pumpAndSettle();

    // More keeps saying what it is; the open panel is named by its header.
    expect(find.bySemanticsLabel('More ▾'), findsOneWidget);
    expect(find.bySemanticsLabel('Media ▾'), findsNothing);
    expect(container.read(sidePanelProvider), SidePanelSurface.media);
    expect(find.byType(SessionMediaPanel), findsOneWidget);
    // With nothing on screen there is nothing to list, and the panel says which
    // question it is unable to answer rather than showing an empty box.
    expect(find.textContaining('Open a session'), findsOneWidget);
  });

  for (final size in [const Size(360, 800), const Size(1440, 900)]) {
    testWidgets('Codex Chat rollout images render in Media at $size', (
      tester,
    ) async {
      final folder = Directory.systemTemp.createTempSync('codex-media-panel');
      addTearDown(() => removeTempDirectory(folder));
      final transcript = writeTranscript(folder, 'rollout.jsonl', [
        jsonEncode({
          'type': 'response_item',
          'payload': {
            'type': 'function_call',
            'name': 'browser_screenshot',
            'call_id': 'capture',
            'arguments': '{}',
          },
        }),
        jsonEncode({
          'type': 'response_item',
          'payload': {
            'type': 'function_call_output',
            'call_id': 'capture',
            'output': [
              {
                'type': 'input_image',
                'image_url': 'data:image/png;base64,$tinyPngBase64',
              },
            ],
          },
        }),
      ]);
      server
        ..projectRows.insert(project())
        ..repositoryRows.insert(repository())
        ..importedRows.insertIfAbsent(
          ImportedSession(
            id: 'chat',
            repositoryId: 'r1',
            cli: AgentIds.codexAcp,
            externalId: 'thread',
            environmentId: localHostEnvironmentId,
            filePath: transcript.path,
            storeHome: folder.path,
            isSubagent: false,
            preview: 'A screenshot in a Codex chat',
            createdAt: testTime,
          ),
        );

      final container = ProviderContainer(
        overrides: [
          await server.override(),
          panelSessionIdProvider.overrideWithValue('chat'),
          sessionMediaCacheRootProvider.overrideWithValue(
            AsyncData(Directory('${folder.path}/cache')),
          ),
        ],
      );
      addTearDown(container.dispose);
      final pictures = sessionMediaProvider('chat');
      await tester.runAsync(() async {
        final subscription = container.listen(pictures, (_, _) {});
        addTearDown(subscription.close);
        await container.read(pictures.future);
      });

      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: const TextScaler.linear(1.6)),
              child: child!,
            ),
            home: const Scaffold(body: SessionMediaPanel()),
          ),
        ),
      );
      await settleImageReads(tester);

      expect(find.text('browser_screenshot'), findsOneWidget);
      expect(find.byType(Image), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
