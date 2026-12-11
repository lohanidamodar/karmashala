import 'package:agent_cli/src/agents/adapter/transcript_media_block.dart';
import 'package:agent_cli/src/agents/codex/codex_media_reader.dart';
import 'package:test/test.dart';

/// **The pictures a Codex tool returns** (owner, 2026-12-10: "media panel not
/// loading media for codex conversations"). Codex records a screenshot a
/// script or tool took as an `input_image` inside the call's *output* list —
/// 177 of them in one of the owner's rollouts — and the reader looked only at
/// messages and at the paths calls named. Shapes are the recorded ones; the
/// bytes are made up.
void main() {
  const reader = CodexMediaReader();

  Map<String, Object?> call(String id, String name, String arguments) => {
    'timestamp': '2026-12-10T09:32:01.000Z',
    'type': 'response_item',
    'payload': {
      'type': 'function_call',
      'name': name,
      'arguments': arguments,
      'call_id': id,
    },
  };

  Map<String, Object?> output(String id, List<Object?> parts) => {
    'timestamp': '2026-12-10T09:32:02.788Z',
    'type': 'response_item',
    'payload': {'type': 'function_call_output', 'call_id': id, 'output': parts},
  };

  test('a screenshot in a call\'s output is a captured picture, by its '
      'tool', () {
    final calls = TranscriptMediaCalls();
    expect(reader.blocksIn(call('c1', 'js', '{"code":"shot()"}'), calls), []);
    final blocks = reader.blocksIn(
      output('c1', [
        {'type': 'input_text', 'text': 'Script completed\nOutput:\n'},
        {
          'type': 'input_image',
          'image_url': 'data:image/png;base64,iVBORw0KGgo=',
          'detail': 'high',
        },
      ]),
      calls,
    );
    expect(blocks, hasLength(1));
    expect(blocks.single.origin, TranscriptMediaOrigin.captured);
    expect(blocks.single.mediaType, 'image/png');
    expect(blocks.single.data, 'iVBORw0KGgo=');
    expect(blocks.single.tool, 'js');
    expect(calls.names, isEmpty, reason: 'the answer closes the call');
  });

  test('a call that named the picture\'s file lists it once, by its path', () {
    final calls = TranscriptMediaCalls();
    final named = reader.blocksIn(
      call('c2', 'view_image', '{"path":"C:\\\\shots\\\\a.png"}'),
      calls,
    );
    expect(named.single.path, r'C:\shots\a.png');
    final answered = reader.blocksIn(
      output('c2', [
        {
          'type': 'input_image',
          'image_url': 'data:image/png;base64,iVBORw0KGgo=',
        },
      ]),
      calls,
    );
    expect(answered, isEmpty);
  });

  test('an output that is plain text names no picture', () {
    final calls = TranscriptMediaCalls();
    expect(
      reader.blocksIn({
        'type': 'response_item',
        'payload': {
          'type': 'function_call_output',
          'call_id': 'c3',
          'output': 'exit 0',
        },
      }, calls),
      isEmpty,
    );
  });
}
