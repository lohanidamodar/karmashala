import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/core/util/clock_provider.dart';
import 'package:karmashala/src/core/util/id_generator_provider.dart';
import 'package:karmashala/src/features/artifacts/domain/artifact_fallback.dart';
import 'package:karmashala/src/features/artifacts/presentation/artifact_fallback_view.dart';
import 'package:karmashala/src/features/fanout/presentation/comparison_view.dart';
import 'package:karmashala/src/features/pipelines/presentation/pipeline_run_detail.dart';
import 'package:karmashala_artifacts/karmashala_artifacts.dart';
import 'package:karmashala_ui/panes.dart';
import 'package:karmashala_ui/theme.dart';
import 'package:karmashala_ui/tokens.dart';

import '../support/fake_data_server.dart';
import '../support/fakes.dart';
import '../support/fixtures.dart';
import '../support/window_matrix.dart';

/// What a pane says when its subject is gone or cannot be drawn fits a phone
/// and a desktop, at large text too.
void main() {
  const cells = [
    WindowCell('360x480', Size(360, 480)),
    WindowCell('360x480 @ 1.6x', Size(360, 480), textScale: 1.6),
    WindowCell('1440x900', Size(1440, 900)),
    WindowCell('1440x900 @ 1.6x', Size(1440, 900), textScale: 1.6),
  ];

  void fits(String name, Widget pane, Finder shown) {
    testWidgets('$name fits a phone and a desktop', (tester) async {
      final container = ProviderContainer(
        overrides: [
          await FakeDataServer().override(),
          clockProvider.overrideWithValue(FixedClock(testTime)),
          idGeneratorProvider.overrideWithValue(SequentialIdGenerator()),
        ],
      );
      addTearDown(container.dispose);
      await expectSurvivesWindowMatrix(
        tester,
        matrix: cells,
        build: () {
          final phone = tester.view.physicalSize.width < UiDensity.compactWidth;
          return UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: AppTheme.light().copyWith(
                platform: phone
                    ? TargetPlatform.android
                    : TargetPlatform.windows,
              ),
              builder: (context, child) => UiDensity.wrap(context, child!),
              home: Scaffold(body: pane),
            ),
          );
        },
        warmUp: (tester) async => expect(shown, findsOneWidget),
      );
    });
  }

  final artifact = Artifact(
    id: 'a1',
    sessionId: 's1',
    title: 'A chart with a long title',
    kind: ArtifactKind.html,
    mode: ArtifactMode.inline,
    origin: ArtifactOrigin.tool,
    hasSource: true,
    fileName: 'a1.html',
    revision: 1,
    size: 10,
    mimeType: 'text/html',
    createdAt: testTime,
    updatedAt: testTime,
  );

  fits(
    'an artifact that cannot be drawn',
    ArtifactFallbackView(
      artifact: artifact,
      revision: 1,
      fallback: const ArtifactFallback(
        ArtifactFallbackReason.tooLarge,
        'This page is too large to draw here. Open it in a browser, or save a '
        'copy and open that instead.',
        offersBrowser: true,
        offersSave: true,
      ),
    ),
    find.byType(ArtifactActionButtons),
  );

  fits(
    'a pipeline run no longer listed',
    const PipelineRunDetail(runId: 'gone'),
    find.widgetWithText(PanePlaceholder, 'This run is no longer listed.'),
  );

  fits(
    'a comparison that is gone',
    ComparisonView(comparisonId: 'gone', onBack: () {}),
    find.widgetWithText(TextButton, 'Back to the list'),
  );
}
