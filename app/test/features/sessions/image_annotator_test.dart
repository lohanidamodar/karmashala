import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:agent_cli/process.dart' show EnvironmentPath;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/features/sessions/presentation/image_annotator.dart';
import 'package:karmashala/src/features/sessions/presentation/message_composer.dart';
import 'package:karmashala_ui/picking.dart';
import 'package:karmashala_ui/theme.dart';
import 'package:karmashala_ui/tokens.dart';

import '../../support/window_matrix.dart';

/// Marking up an attached picture: the editor itself, what saving makes of
/// it, and the composer taking the marked picture and the notes.
void main() {
  late Uint8List picture;

  Future<ui.Image> decode(Uint8List bytes) async {
    final codec = await ui.instantiateImageCodec(bytes);
    return (await codec.getNextFrame()).image;
  }

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawRect(
      const Rect.fromLTWH(0, 0, 400, 200),
      Paint()..color = const Color(0xFFFFFFFF),
    );
    final image = await recorder.endRecording().toImage(400, 200);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    picture = data!.buffer.asUint8List();
  });

  final stage = find.byKey(const ValueKey('annotate-stage'));
  Finder key(String name) => find.byKey(ValueKey('annotate-$name'));

  bool noteOpen(WidgetTester tester) =>
      tester.widget<TextField>(key('note')).enabled!;

  /// Real time for the engine to decode or draw, then a frame.
  Future<void> work(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Widget host(Widget child, {bool touch = false}) {
    final density = touch ? UiDensity.touch : UiDensity.pointer;
    return MaterialApp(
      theme: density.themeFor(AppTheme.dark()),
      builder: (_, child) => UiDensityScope(density: density, child: child!),
      home: Scaffold(body: child),
    );
  }

  group('the editor', () {
    late Future<AnnotatedImage?> result;

    Future<void> open(WidgetTester tester, {bool touch = false}) async {
      await tester.pumpWidget(
        host(
          Builder(
            builder: (context) => TextButton(
              onPressed: () => result = showImageAnnotator(
                context,
                bytes: picture,
                name: 'img_1.png',
              ),
              child: const Text('open'),
            ),
          ),
          touch: touch,
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await work(tester);
    }

    testWidgets('pins take a note each, boxes and the pen draw, and saving '
        'flattens them at the picture\'s own size', (tester) async {
      await open(tester);
      final area = tester.getRect(stage);
      await tester.tapAt(area.center);
      await tester.pumpAndSettle();
      expect(tester.getRect(stage), area, reason: 'the picture stays put');
      await tester.enterText(key('note'), 'Too wide');
      await tester.tap(key('tool-box'));
      await tester.pumpAndSettle();
      await tester.dragFrom(
        area.topLeft + Offset(area.width * 0.1, area.height * 0.1),
        Offset(area.width * 0.2, area.height * 0.2),
      );
      await tester.tap(key('tool-pen'));
      await tester.pumpAndSettle();
      await tester.dragFrom(
        area.topLeft + Offset(area.width * 0.7, area.height * 0.8),
        Offset(area.width * 0.2, 0),
      );
      await tester.pumpAndSettle();
      await tester.tap(key('save'));
      await work(tester);
      await tester.pumpAndSettle();
      expect(stage, findsNothing);

      final saved = (await result)!;
      expect(saved.notes, '1. Too wide');
      expect(saved.pins, 1);
      await tester.runAsync(() async {
        final image = await decode(saved.png);
        expect((image.width, image.height), (400, 200));
        final pixels = (await image.toByteData())!;
        bool drawnAt(int x, int y) =>
            pixels.getUint32((y * 400 + x) * 4) != 0xFFFFFFFF;
        expect(drawnAt(200, 108), isTrue, reason: 'the pin');
        expect(drawnAt(40, 40), isTrue, reason: 'the box\'s left edge');
        expect(drawnAt(80, 45), isFalse, reason: 'the box is not filled');
        expect(drawnAt(340, 160), isTrue, reason: 'the pen\'s line');
        expect(drawnAt(390, 10), isFalse, reason: 'nothing there');
      });
    });

    testWidgets('undo and redo, by button and by key', (tester) async {
      await open(tester);
      IconButton button(String name) => tester.widget<IconButton>(key(name));
      expect(button('undo').onPressed, isNull);
      expect(tester.widget<FilledButton>(key('save')).onPressed, isNull);
      await tester.tapAt(tester.getCenter(stage));
      await tester.pumpAndSettle();
      expect(noteOpen(tester), isTrue);
      await tester.tap(key('undo'));
      await tester.pumpAndSettle();
      expect(noteOpen(tester), isFalse);
      expect(button('undo').onPressed, isNull);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.control);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyY);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.control);
      await tester.pumpAndSettle();
      expect(button('undo').onPressed, isNotNull);
    });

    testWidgets('pressing a pin opens its note again; removing it takes the '
        'note along', (tester) async {
      await open(tester, touch: true);
      final centre = tester.getCenter(stage);
      await tester.tapAt(centre);
      await tester.pumpAndSettle();
      await tester.enterText(key('note'), 'Too wide');
      await tester.tapAt(centre + const Offset(80, 0));
      await tester.pumpAndSettle();
      expect(find.text('Too wide'), findsNothing);
      await tester.tapAt(centre + const Offset(Insets.md, 0));
      await tester.pumpAndSettle();
      expect(find.text('Too wide'), findsOneWidget);
      await tester.tap(key('remove-pin'));
      await tester.pumpAndSettle();
      expect(noteOpen(tester), isFalse);
      await tester.tap(key('save'));
      await work(tester);
      await tester.pumpAndSettle();
      expect((await result)!.notes, '1. (no note)');
    });

    testWidgets('closing with marks asks before they are lost', (tester) async {
      await open(tester);
      await tester.tapAt(tester.getCenter(stage));
      await tester.pumpAndSettle();
      await tester.tap(key('close'));
      await tester.pumpAndSettle();
      expect(stage, findsOneWidget);
      await tester.tap(find.text('Discard'));
      await tester.pumpAndSettle();
      expect(stage, findsNothing);
      expect(await result, isNull);
    });

    testWidgets('a second finger zooms, and draws nothing', (tester) async {
      await open(tester, touch: true);
      await tester.tap(key('tool-pen'));
      await tester.pumpAndSettle();
      final centre = tester.getCenter(stage);
      final one = await tester.startGesture(centre - const Offset(20, 0));
      final two = await tester.startGesture(centre + const Offset(20, 0));
      for (var i = 0; i < 5; i++) {
        await one.moveBy(const Offset(-15, 0));
        await two.moveBy(const Offset(15, 0));
        await tester.pump();
      }
      await one.up();
      await two.up();
      await tester.pumpAndSettle();
      expect(tester.widget<IconButton>(key('undo')).onPressed, isNull);
    });

    testWidgets('fits a phone at text 1.6 and a desktop', (tester) async {
      for (final touch in [true, false]) {
        await expectSurvivesWindowMatrix(
          tester,
          because: 'the tools and a pin\'s note share the window',
          matrix: phoneToDesktopMatrix,
          checkFocus: false,
          warmUp: (tester) async {
            await work(tester);
            await tester.tapAt(tester.getCenter(stage));
            await tester.pumpAndSettle();
            expect(noteOpen(tester), isTrue);
          },
          build: () => host(
            KeyedSubtree(
              key: UniqueKey(),
              child: ImageAnnotator(bytes: picture, name: 'img_1.png'),
            ),
            touch: touch,
          ),
        );
      }
    });
  });

  testWidgets('the composer swaps the picture for the marked one, and lists '
      'the notes after its words', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    const channel = MethodChannel('pasteboard');
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'image') return null;
      if (!Platform.isWindows) return picture;
      final dir = Directory.systemTemp.createTempSync('annotate');
      final file = File('${dir.path}/clip.png')..writeAsBytesSync(picture);
      return file.path;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final sent = <String>[];
    await tester.pumpWidget(
      host(
        Column(
          children: [
            const Expanded(child: SizedBox()),
            MessageComposer(
              hintText: 'Message',
              onSend: (text) async => sent.add(text),
            ),
          ],
        ),
      ),
    );
    await tester.enterText(find.byType(TextField), 'Look at this');
    await tester.tap(
      find.byTooltip('Attach a file (paste an image with Ctrl+V)'),
    );
    await work(tester);
    final name = find.textContaining(RegExp(r'^img_\d+\.png$'));
    final folder = '${Directory.systemTemp.path}/karmashala/attachments';
    final original = File('$folder/${tester.widget<Text>(name).data}');
    expect(original.existsSync(), isTrue);

    await tester.tap(find.byTooltip('Annotate'));
    await work(tester);
    await tester.tapAt(tester.getCenter(stage));
    await tester.pumpAndSettle();
    await tester.enterText(key('note'), 'Too wide');
    await tester.tap(key('save'));
    await work(tester);
    await tester.pumpAndSettle();

    expect(name, findsNothing);
    expect(original.existsSync(), isFalse);
    final marked = tester
        .widget<Text>(find.textContaining(RegExp(r'^annotated_\d+_1\.png$')))
        .data!;
    addTearDown(() {
      final file = File('$folder/$marked');
      if (file.existsSync()) file.deleteSync();
    });
    await tester.tap(find.byTooltip(RegExp('^Send')));
    await work(tester);
    expect(
      sent.single,
      startsWith('Look at this\n\nPins on $marked:\n1. Too wide'),
    );
    expect(sent.single, contains('Attached image(s):\n'));
    expect(sent.single, endsWith(marked));
  });

  /// Pins the open picture's middle, notes it, and saves.
  Future<void> pin(WidgetTester tester, String note, {Offset? at}) async {
    await tester.tapAt(tester.getCenter(stage) + (at ?? Offset.zero));
    await tester.pumpAndSettle();
    await tester.enterText(key('note'), note);
    await tester.tap(key('save'));
    await work(tester);
    await tester.pumpAndSettle();
  }

  testWidgets('a phone marks up a picture still waiting to be sent, and only '
      'the marked one is uploaded', (tester) async {
    final dir = Directory.systemTemp.createTempSync('annotate');
    addTearDown(() => dir.deleteSync(recursive: true));
    final shot = File('${dir.path}/shot.png')..writeAsBytesSync(picture);
    final drops = StreamController<List<String>>();
    addTearDown(drops.close);
    final uploaded = <String>[];
    final sent = <String>[];
    final server = PickServer(
      name: 'Studio',
      onThisMachine: false,
      upload: (name, size, content, {directory}) async {
        await content.drain<void>();
        uploaded.add(name);
        return EnvironmentPath(environmentId: 'e', path: '/up/$name');
      },
    );
    await tester.pumpWidget(
      host(
        MessageComposer(
          hintText: 'Message',
          server: () => server,
          droppedFiles: drops.stream,
          onSend: (text) async => sent.add(text),
        ),
        touch: true,
      ),
    );
    await tester.enterText(find.byType(TextField), 'See docs/shot.png');
    drops.add([shot.path]);
    await work(tester);
    await tester.tap(find.byTooltip('Annotate'));
    await work(tester);
    await pin(tester, 'Too wide');

    expect(find.text('shot.png'), findsNothing);
    expect(shot.existsSync(), isTrue, reason: 'it is the person\'s own file');
    expect(uploaded, isEmpty);
    await tester.tap(find.byTooltip(RegExp('^Send')));
    await work(tester);
    expect(uploaded.single, matches(RegExp(r'^annotated_\d+_1\.png$')));
    expect(
      sent.single,
      startsWith(
        'See docs/shot.png\n\nPins on ${uploaded.single}:\n1. Too wide',
      ),
    );
    expect(sent.single, endsWith('/up/${uploaded.single}'));
  });

  group('a picture on the server', () {
    Future<void> attach(
      WidgetTester tester,
      Future<Uint8List> Function(String path) read,
    ) async {
      var waiting = ['/home/me/screen.png'];
      await tester.pumpWidget(
        host(
          MessageComposer(
            hintText: 'Message',
            takeServerFiles: () {
              final taken = waiting;
              waiting = [];
              return taken;
            },
            readImage: read,
            onSend: (_) async {},
          ),
        ),
      );
      await work(tester);
      await tester.tap(find.byTooltip('Annotate'));
      await work(tester);
    }

    String words(WidgetTester tester) =>
        tester.widget<TextField>(find.byType(TextField)).controller!.text;

    testWidgets('is read through the host, and marked up twice keeps one '
        'count', (tester) async {
      final asked = <String>[];
      await attach(tester, (path) async {
        asked.add(path);
        return picture;
      });
      expect(asked, ['/home/me/screen.png']);
      await pin(tester, 'First');
      await tester.tap(find.byTooltip('Annotate'));
      await work(tester);
      await pin(tester, 'Second', at: const Offset(80, 0));

      final marked = tester
          .widget<Text>(find.textContaining(RegExp(r'^annotated_\d+_2\.png$')))
          .data!;
      addTearDown(() {
        final folder = '${Directory.systemTemp.path}/karmashala/attachments';
        final file = File('$folder/$marked');
        if (file.existsSync()) file.deleteSync();
      });
      expect(
        words(tester),
        'Pins on $marked:\n1. First\n\nPins on $marked:\n2. Second',
      );
    });

    testWidgets('that cannot be read says so and stays attached', (
      tester,
    ) async {
      await attach(
        tester,
        (_) async => throw StateError('is no longer on disk'),
      );
      expect(find.text('screen.png is no longer on disk'), findsOneWidget);
      expect(find.text('screen.png'), findsOneWidget);
      expect(stage, findsNothing);
    });
  });
}
