import 'dart:async';
import 'dart:typed_data';

import 'package:agent_cli/process.dart' show EnvironmentPath;
import 'package:agent_cli/stream.dart' show ToolActivity;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:karmashala/src/features/sessions/application/file_preview_loader.dart';
import 'package:karmashala/src/features/sessions/application/named_picture_places.dart';
import 'package:karmashala/src/features/sessions/domain/file_preview_kind.dart';
import 'package:karmashala/src/features/sessions/presentation/chat_transcript.dart';
import 'package:karmashala/src/features/sessions/presentation/transcript_inline_images.dart';
import 'package:karmashala_ui/theme.dart';

/// **A picture is found where the conversation says it is.** Sub-sessions
/// report "himalaya.jpg" beside the folder it is in, and the answer passes the
/// name on alone. Only the session's own folder was asked: none of 285 names
/// in the owner's session was there (2026-12-30).
void main() {
  const child = 'eac7e6d4-05a7-4dba-8d79-c579316d7707';
  const report =
      '[Karmashala] "Planet Studio" (session $child · Codex CLI), a session '
      'you started, reports: done.\n\nThree sheets are in '
      r'C:\Users\me\planet-studio: plan.md, himalaya.jpg and alien.jpg.';

  List<NamedPlace> places(String name, List<String> texts, {int? at}) =>
      namedPicturePlaces(
        name,
        at: at ?? texts.length - 1,
        textsAt: (i) => [texts[i]],
      );

  group('where the texts say', () {
    test("the folder a report names, then the reporter's own", () {
      expect(places('himalaya.jpg', [report, 'See himalaya.jpg.']), [
        (path: 'C:/Users/me/planet-studio/himalaya.jpg', sessionId: child),
        (path: 'himalaya.jpg', sessionId: child),
      ]);
    });

    test('a full path to it comes before a folder', () {
      expect(
        places('a.png', ['In /srv/out I made a.png', 'It is /tmp/x/a.png']),
        [
          (path: '/tmp/x/a.png', sessionId: null),
          (path: '/srv/out/a.png', sessionId: null),
        ],
      );
    });

    test('a row sees what was said up to it, the nearest first', () {
      final texts = [
        'Files in /one/look: comparison.jpg',
        'Files in /two/look: comparison.jpg',
        'Files in /three/look: comparison.jpg',
      ];
      expect(places('comparison.jpg', texts, at: 1), [
        (path: '/two/look/comparison.jpg', sessionId: null),
        (path: '/one/look/comparison.jpg', sessionId: null),
      ]);
    });

    test('a text that does not name it says nothing, nor does a full path', () {
      expect(places('b.png', ['In /srv/out: a.png', 'b.png']), isEmpty);
      expect(places('/srv/b.png', ['In /srv/out: b.png']), isEmpty);
    });

    test("a Unix shell's drive is Windows' drive", () {
      expect(
        places('/c/out/b.png', ['/c/out/b.png']).single.path,
        '/c/out/b.png',
      );
      expect(windowsDrivePath('/c/out/b.png'), 'C:/out/b.png');
      expect(windowsDrivePath('/srv/b.png'), '/srv/b.png');
    });

    test('never more than a few questions to the server', () {
      expect(
        places('a.png', [for (var i = 0; i < 40; i++) 'In /d$i/out: a.png']),
        hasLength(kNamedPlacesMax),
      );
    });
  });

  group('drawn', () {
    late _Disk disk;
    late List<EnvironmentPath> opened;
    setUp(() {
      disk = _Disk();
      opened = [];
    });

    Widget view(List<ChatMessage> messages) => ProviderScope(
      overrides: [filePreviewLoaderProvider.overrideWithValue(disk)],
      child: MaterialApp(
        theme: AppTheme.dark(),
        home: Scaffold(
          body: TranscriptInlineImages(
            place: (path) =>
                EnvironmentPath(environmentId: 'own', path: '/repo/$path'),
            placeNamed: (named) => EnvironmentPath(
              environmentId: named.sessionId == null ? 'own' : 'child',
              path: named.path,
            ),
            onOpen: (_) => fail('opened where it is not'),
            onOpenPlaced: opened.add,
            child: ChatTranscriptView(messages: messages),
          ),
        ),
      ),
    );

    Future<void> pump(WidgetTester tester, List<ChatMessage> messages) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1000, 900);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(view(messages));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
    }

    ChatMessage tool(String subject, [String? output]) => ChatMessage(
      role: 'tool',
      text: '',
      tool: ToolActivity(name: 'Bash', subject: subject, output: output),
    );

    testWidgets('a name passed on from a report, opened where it is', (
      tester,
    ) async {
      const at = EnvironmentPath(
        environmentId: 'child',
        path: 'C:/Users/me/planet-studio/himalaya.jpg',
      );
      disk.files.add(at);
      await pump(tester, const [
        ChatMessage(role: 'user', text: report),
        ChatMessage(role: 'agent', text: 'Look at himalaya.jpg first.'),
      ]);
      expect(find.byType(Image), findsOneWidget);
      expect(find.textContaining('no longer on disk'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('inline-image-open')));
      expect(opened, [at]);
    });

    testWidgets("one in the session's own folder is asked for once", (
      tester,
    ) async {
      disk.files.add(
        const EnvironmentPath(environmentId: 'own', path: '/repo/himalaya.jpg'),
      );
      await pump(tester, const [
        ChatMessage(role: 'user', text: report),
        ChatMessage(role: 'agent', text: 'Look at himalaya.jpg first.'),
      ]);
      expect(find.byType(Image), findsOneWidget);
      expect(disk.asked, hasLength(1));
    });

    testWidgets('one the agent names that is nowhere still says so', (
      tester,
    ) async {
      await pump(tester, const [
        ChatMessage(role: 'user', text: report),
        ChatMessage(role: 'agent', text: 'Look at himalaya.jpg first.'),
      ]);
      expect(
        find.textContaining('no longer on disk', findRichText: true),
        findsOneWidget,
      );
    });

    testWidgets('one a tool call only lists, and is nowhere, draws nothing', (
      tester,
    ) async {
      await pump(tester, [tool('unzip -l kit.zip', 'media/road.webp')]);
      expect(
        find.textContaining('no longer on disk', findRichText: true),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('inline-image-media/road.webp')),
        findsNothing,
      );
    });

    testWidgets("the agent's own is drawn when the call before it had none", (
      tester,
    ) async {
      disk.files.add(
        const EnvironmentPath(environmentId: 'own', path: '/srv/out/shot.png'),
      );
      await pump(tester, [
        const ChatMessage(role: 'user', text: 'go'),
        tool('make shot.png'),
        const ChatMessage(role: 'agent', text: 'In /srv/out I left shot.png.'),
      ]);
      expect(find.byType(Image), findsOneWidget);
    });

    testWidgets('one a running call makes is drawn once it has answered', (
      tester,
    ) async {
      await pump(tester, [tool('capture -o shot.png')]);
      expect(find.byType(Image), findsNothing);
      disk.files.add(
        const EnvironmentPath(environmentId: 'own', path: '/repo/shot.png'),
      );
      await pump(tester, [tool('capture -o shot.png', 'saved')]);
      expect(find.byType(Image), findsOneWidget);
    });

    testWidgets('a chat closed under a read leaves nothing behind', (
      tester,
    ) async {
      disk.gate = Completer();
      await pump(tester, [tool('ls', 'shot.png')]);
      await tester.pumpWidget(const SizedBox());
      disk.gate!.complete();
      await tester.pump();
      expect(tester.takeException(), isNull);
    });
  });
}

class _Disk implements FilePreviewLoader {
  final files = <EnvironmentPath>{};
  final asked = <EnvironmentPath>[];
  Completer<void>? gate;
  final Uint8List _png = img.encodePng(img.Image(width: 40, height: 40));

  @override
  Future<FilePreviewData> load(EnvironmentPath path) async {
    asked.add(path);
    await gate?.future;
    return files.contains(path)
        ? FilePreviewData(
            kind: FilePreviewKind.image,
            size: _png.length,
            bytes: _png,
          )
        : const FilePreviewData(kind: FilePreviewKind.image, missing: true);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
