import 'package:karmashala_agent_status/karmashala_agent_status.dart';
import 'package:test/test.dart';

/// Claude Code's screen while it works, as 2.1.274 draws it: what it has taken
/// sits above the rule — answered, or queued with a `❯` of its own — and the
/// composer is the row between the rules.
class FakeComposer {
  FakeComposer({this.folds = 0, this.foldsPastes = false});

  /// Whether a long message shows as `[Pasted text #1 +N lines]` rather than
  /// its words, as Claude Code draws one.
  final bool foldsPastes;

  String _shown(String text) => foldsPastes && text.length > 800
      ? '[Pasted text #1 +${'\n'.allMatches(text).length} lines]'
      : text;

  /// How many Returns are read as the end of a paste and folded into a
  /// newline, leaving the message in the field. The real composer does this to
  /// a Return that reaches it in the same read as the text it follows.
  int folds;

  String field = '';
  final List<String> queued = [];
  final List<String> written = [];

  List<String> get rows => [
    '● I will start on that now.',
    for (final message in queued) ...[
      for (final (i, line) in _shown(message).split('\n').indexed)
        i == 0 ? '❯ $line' : '  $line',
    ],
    '─' * 40,
    ...(field.isEmpty
        ? const ['❯']
        : [
            for (final (i, line) in _shown(field).split('\n').indexed)
              i == 0 ? '❯ $line' : '  $line',
          ]),
    '─' * 40,
    '  ⏸ plan mode on (shift+tab to cycle) · esc to interrupt',
  ];

  bool type(String sessionId, String text) {
    written.add(text);
    field += text;
    return true;
  }

  bool press(String sessionId, String keys) {
    written.add(keys);
    if (keys != '\r') return true;
    if (field.isEmpty) return true;
    if (folds > 0) {
      folds--;
      field += '\n';
      return true;
    }
    queued.add(field.trimRight());
    field = '';
    return true;
  }
}

SessionMessageTypist typistFor(
  FakeComposer composer, {
  List<String>? markers = const ['❯', '›'],
  String? placeholder,
}) => SessionMessageTypist(
  readScreen: (_) => composer.rows,
  markersFor: (_) => markers,
  pastePlaceholderFor: (_) => placeholder,
  type: composer.type,
  press: composer.press,
  poll: const Duration(milliseconds: 1),
  typedPatience: const Duration(milliseconds: 100),
  sendPatience: const Duration(milliseconds: 100),
);

void main() {
  test('two messages sent at once are typed one after the other, never '
      'into one line', () async {
    final composer = FakeComposer();
    final typist = typistFor(composer);

    final results = await Future.wait([
      typist.deliver('s1', 'first message from the peek'),
      typist.deliver('s1', 'second message from a card'),
    ]);

    expect(results, everyElement(MessageDelivery.readBack));
    expect(composer.queued, [
      'first message from the peek',
      'second message from a card',
    ]);
  });

  group('SessionMessageTypist', () {
    test('types the message and presses Return once', () async {
      final composer = FakeComposer();
      final sent = await typistFor(composer).send('s1', 'run the tests');

      expect(sent, isTrue);
      expect(composer.queued, ['run the tests']);
      expect(composer.written.where((w) => w == '\r'), hasLength(1));
    });

    test('a message the footer also shows is still seen to go', () async {
      for (final text in ['on', 'plan mode']) {
        final composer = FakeComposer();
        final sent = await typistFor(composer).deliver('s1', text);
        expect(sent, MessageDelivery.readBack);
        expect(composer.queued, [text]);
        expect(composer.written.where((w) => w == '\r'), hasLength(1));
      }
    });

    test('types a lead-in as its own write before the message', () async {
      // One burst is taken for a paste, and a message that is only pasted
      // text is not read as the person's instructions.
      final composer = FakeComposer();
      final delivery = await typistFor(
        composer,
      ).deliver('s1', 'line one\nline two', leadIn: 'Do this: ');

      expect(delivery, MessageDelivery.readBack);
      expect(composer.written.take(2), ['Do this: ', 'line one\nline two']);
      expect(composer.queued, ['Do this: line one\nline two']);
    });

    test(
      'presses Return again when the composer folded it into a newline',
      () async {
        final composer = FakeComposer(folds: 1);
        final sent = await typistFor(composer).send('s1', 'run the tests');

        expect(sent, isTrue);
        expect(composer.queued, ['run the tests']);
        expect(composer.written.where((w) => w == '\r'), hasLength(2));
        expect(composer.field, isEmpty);
      },
    );

    test('says so when the composer keeps the message', () async {
      final composer = FakeComposer(folds: 99);

      await expectLater(
        typistFor(composer).send('s1', 'run the tests'),
        throwsA(isA<SessionPromptRefusal>()),
      );
      expect(composer.queued, isEmpty);
      // Three Returns, then the refusal — not a Return per poll for ever.
      expect(composer.written.where((w) => w == '\r'), hasLength(3));
    });

    test('a message the agent already took is not sent twice', () async {
      // The queued row holds the same words: what is read back is the
      // composer's own rows, so they do not count as the message staying.
      final composer = FakeComposer()..queued.add('run the tests');
      final sent = await typistFor(composer).send('s1', 'run the tests');

      expect(sent, isTrue);
      expect(composer.queued, ['run the tests', 'run the tests']);
      expect(composer.written.where((w) => w == '\r'), hasLength(1));
    });

    test(
      'an agent whose screen was never measured is left at one Return',
      () async {
        final composer = FakeComposer(folds: 99);
        final sent = await typistFor(
          composer,
          markers: null,
        ).send('s1', 'run the tests');

        expect(sent, isTrue);
        expect(composer.written.where((w) => w == '\r'), hasLength(1));
      },
    );

    // Review 2026-11-12: with no markers the Return went in the write right
    // after the text, where a composer folds it into the paste.
    test('with no markers, Return waits for the text to be drawn and the '
        'screen to settle, and is still unverified', () async {
      final composer = FakeComposer();
      final typed = <String>[];
      var drawnAt = DateTime(0);
      DateTime? pressedAt;
      final typist = SessionMessageTypist(
        readScreen: (_) => composer.rows,
        markersFor: (_) => null,
        type: (_, text) {
          typed.add(text);
          Future<void>.delayed(const Duration(milliseconds: 200), () {
            composer.field += text;
            drawnAt = DateTime.now();
          });
          return true;
        },
        press: (id, keys) {
          pressedAt ??= DateTime.now();
          return composer.press(id, keys);
        },
        poll: const Duration(milliseconds: 5),
        typedPatience: const Duration(seconds: 2),
        settle: const Duration(milliseconds: 100),
      );

      final delivery = await typist.deliver('s1', 'run the tests');

      expect(delivery, MessageDelivery.unverified);
      expect(typed, ['run the tests']);
      expect(
        pressedAt!.difference(drawnAt),
        greaterThanOrEqualTo(const Duration(milliseconds: 100)),
        reason: 'Return only once the drawn text has been still a moment',
      );
      expect(composer.queued, ['run the tests']);
    });

    group('a long message the composer folds into a placeholder', () {
      final long = [
        for (var i = 0; i < 40; i++) 'line $i of the brief',
      ].join('\n');

      test('is read back by its placeholder', () async {
        final composer = FakeComposer(foldsPastes: true);
        final delivery = await typistFor(
          composer,
          placeholder: '[Pasted text #',
        ).deliver('s1', long);

        expect(delivery, MessageDelivery.readBack);
        expect(composer.queued, [long]);
        expect(composer.written.where((w) => w == '\r'), hasLength(1));
      });

      test('a Return folded into it is pressed again', () async {
        final composer = FakeComposer(foldsPastes: true, folds: 1);
        final delivery = await typistFor(
          composer,
          placeholder: '[Pasted text #',
        ).deliver('s1', long);

        expect(delivery, MessageDelivery.readBack);
        expect(composer.field, isEmpty);
        expect(composer.written.where((w) => w == '\r'), hasLength(2));
      });

      test('is unverified when the agent names no placeholder', () async {
        final composer = FakeComposer(foldsPastes: true);
        final delivery = await typistFor(composer).deliver('s1', long);

        expect(delivery, MessageDelivery.unverified);
        expect(composer.written.where((w) => w == '\r'), hasLength(1));
      });
    });

    test('without a live pane nothing is typed', () async {
      final typist = SessionMessageTypist(
        readScreen: (_) => null,
        markersFor: (_) => const ['❯'],
        type: (_, _) => false,
        press: (_, _) => fail('pressed without a pane'),
      );

      expect(await typist.send('s1', 'run the tests'), isFalse);
    });

    test('an empty message is not a send', () async {
      final composer = FakeComposer();

      expect(await typistFor(composer).send('s1', '   '), isFalse);
      expect(composer.written, isEmpty);
    });
  });

  // Bug 11: a long session_send reached its recipient with its start cut
  // off, header included. Through a busy relay the message reaches the agent
  // in several reads; a Return as soon as the first read showed sent the
  // start alone, and the rest went as a second message.
  test('a message that arrives in several reads is sent whole, after the '
      'screen settles', () async {
    final composer = FakeComposer();
    final pieces = <String>[];
    // The first read lands at once; the rest follow, 30 ms apart.
    bool type(String sessionId, String text) {
      composer.written.add(text);
      for (var at = 0; at < text.length; at += 120) {
        pieces.add(text.substring(at, (at + 120).clamp(0, text.length)));
      }
      composer.field += pieces.removeAt(0);
      Future<void> feed() async {
        while (pieces.isNotEmpty) {
          await Future<void>.delayed(const Duration(milliseconds: 30));
          composer.field += pieces.removeAt(0);
        }
      }

      feed();
      return true;
    }

    final typist = SessionMessageTypist(
      readScreen: (_) => composer.rows,
      markersFor: (_) => const ['❯'],
      type: type,
      press: composer.press,
      poll: const Duration(milliseconds: 5),
      typedPatience: const Duration(seconds: 2),
      sendPatience: const Duration(milliseconds: 200),
      settle: const Duration(milliseconds: 100),
    );
    final message = [
      '[message from the Karmashala session "lead" (p1)]',
      '',
      for (var i = 1; i <= 8; i++) 'Line $i of a long brief.',
    ].join('\n');

    expect(await typist.send('s1', message), isTrue);
    expect(composer.queued, [message]);
  });
}
