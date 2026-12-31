import 'package:karmashala_verification/check_results.dart';
import 'package:test/test.dart';

void main() {
  test('a line that only looks like JSON does not swallow the events after '
      'it', () {
    final results = parseCheckOutput(
      [
        '{"id":1,"name":"cut where the output was truncated"},"time":3}',
        '{"type":"suite","suite":{"id":0,"path":"test/a_test.dart"}}',
        '{"type":"testStart","test":{"id":2,"name":"adds","suiteID":0}}',
        '{"type":"error","testID":2,"error":"boom"}',
        '{"type":"testDone","testID":2,"result":"failure"}',
        '{"type":"done","success":false}',
      ].join('\n'),
      truncated: true,
    );
    expect(results?.failed, 1);
    expect(results?.failures.single.error, 'boom');
  });

  test('an event the terminal broke is still joined', () {
    final results = parseCheckOutput(
      [
        '{"type":"testStart","test":{"id":2,"name":"a ',
        '{brace}","suiteID":0}}',
        '{"type":"testDone","testID":2,"result":"success"}',
        '{"type":"done","success":true}',
      ].join('\n'),
    );
    expect(results?.passed, 1);
  });
}
