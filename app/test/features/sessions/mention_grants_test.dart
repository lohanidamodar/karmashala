import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/core/capabilities/capabilities.dart';
import 'package:karmashala/src/features/overview/presentation/session_fact_list.dart'
    show MentionGrantRows;
import 'package:karmashala/src/features/sessions/application/mention_grant_providers.dart';
import 'package:karmashala/src/features/sessions/application/session_mention_reads.dart';
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:karmashala_ui/tokens.dart';

import '../../support/fake_data_server.dart';
import '../../support/fixtures.dart';

/// `@ask:` at the client: a picked mention is granted through the person's
/// own request before the message goes, its note ahead of the words; the
/// session's details list each grant with a way to take it back; an older
/// server's client never offers it.
void main() {
  late FakeDataServer server;
  late ProviderContainer container;

  Future<void> start({
    Set<String> features = const {SessionMentionGrant.feature},
  }) async {
    server = FakeDataServer(clock: () => testTime);
    server.sessionRows
      ..insert(session(id: 'me', title: 'Asker'))
      ..insert(session(id: 'far', title: 'Build fixes'));
    container = ProviderContainer(
      overrides: [
        await server.override(),
        serverOfferProvider.overrideWithValue(
          ServerOffer(sameMachine: true, features: features),
        ),
      ],
    );
    addTearDown(container.dispose);
  }

  test('a picked @ask: is granted first, and the agent reads the server\'s '
      'note ahead of the words', () async {
    await start();
    final mentions = container.read(sessionMentionsProvider('me'));
    final options = await mentions.options('ask:');
    final insert = options.single.insert;
    mentions.picked(insert);
    final text = 'Ask $insert whether CI is green';

    final sent = await container
        .read(mentionGrantActionsProvider)
        .prepare('me', text, asked: mentions.asked(text));

    expect(
      [for (final g in server.mentionGrants) (g.callerId, g.targetId)],
      [('me', 'far')],
    );
    expect(sent, '(Karmashala: mentioned far)\n\n$text');
  });

  test(
    'typed by hand, the same words grant nothing and go unchanged',
    () async {
      await start();
      final mentions = container.read(sessionMentionsProvider('me'));
      await mentions.options('ask:');
      const text = 'Ask @ask:"Build fixes" whether CI is green';
      final sent = await container
          .read(mentionGrantActionsProvider)
          .prepare('me', text, asked: mentions.asked(text));
      expect(sent, text);
      expect(server.mentionGrants, isEmpty);
    },
  );

  test('a refused grant sends nothing, in the server\'s words', () async {
    await start();
    server.mentionGrantRefusal = 'no session far to mention';
    await expectLater(
      container
          .read(mentionGrantActionsProvider)
          .prepare('me', 'hi', asked: const ['far']),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(contains('Nothing was sent'), contains('no session far')),
        ),
      ),
    );
  });

  test('an older server: no @ask: offered', () async {
    await start(features: const {});
    expect(container.read(capabilitiesProvider).mentionAsks, isFalse);
    final mentions = container.read(sessionMentionsProvider('me'));
    expect([
      for (final o in await mentions.options('')) o.insert,
    ], isNot(contains('@ask:')));
  });

  for (final (name, size, scale) in [
    ('360 px at text scale 1.6', const Size(360, 740), 1.6),
    ('desktop', const Size(1440, 900), 1.0),
  ]) {
    testWidgets('the details list each grant, and × takes it back: $name', (
      tester,
    ) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await start();
      await container.read(mentionGrantActionsProvider).grant('me', const [
        'far',
      ]);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: TextScaler.linear(scale)),
              child: UiDensityScope(
                density: scale > 1 ? UiDensity.touch : UiDensity.pointer,
                child: child!,
              ),
            ),
            home: const Scaffold(body: MentionGrantRows(sessionId: 'me')),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('May message Build fixes'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(
        find.byKey(const ValueKey('session-list:ask-revoke:far')),
      );
      await tester.pumpAndSettle();
      expect(server.mentionGrants, isEmpty);
      expect(find.textContaining('May message'), findsNothing);
    });
  }
}
