import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:karmashala_media/media.dart';
import 'package:test/test.dart';

RgbaFrame _frame() => RgbaFrame(
  width: 2,
  height: 2,
  rgba: Uint8List(16),
  hold: const Duration(milliseconds: 80),
);

/// Gives up while the worker is still being spawned, then returns: the isolate
/// exits only when the sink holds no port, hence no worker, any more.
Future<void> _abortWhileStarting(String path) async {
  final sink = IsolateFrameSink(format: RecordingFormat.gif, outputPath: path);
  final adding = sink.addFrame(_frame());
  adding.ignore();
  await sink.abort();
}

void main() {
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('sink'));
  tearDown(() => dir.delete(recursive: true));

  test('an abort while the worker is starting leaves no worker', () async {
    final exited = ReceivePort();
    final isolate = await Isolate.spawn(
      _abortWhileStarting,
      '${dir.path}/a.gif',
      onExit: exited.sendPort,
    );
    addTearDown(() => isolate.kill(priority: Isolate.immediate));
    await exited.first.timeout(const Duration(seconds: 10));
  });

  test('frames added together share one worker', () async {
    final sink = IsolateFrameSink(
      format: RecordingFormat.gif,
      outputPath: '${dir.path}/b.gif',
    );
    await Future.wait([sink.addFrame(_frame()), sink.addFrame(_frame())]);
    final result = await sink.close().timeout(const Duration(seconds: 10));
    expect(result.frames, 2);
  });
}
