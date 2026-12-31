import 'dart:convert';

import 'package:karmashala_host/src/domain/input_line.dart';
import 'package:karmashala_host/src/sessions/session_input.dart'
    show heldTypedInput;
import 'package:test/test.dart';

void main() {
  group('InputLine', () {
    test('follows printable text and Backspace, and Enter sends it', () {
      final line = InputLine()..typed(utf8.encode('fix the cartx'));
      line.typed([0x7f]);
      expect(line.unsent, 'fix the cart');
      line.typed([0x0d]);
      expect(line.unsent, isEmpty);
    });

    test('skips cursor keys and keeps a bracketed paste', () {
      final line = InputLine()
        ..typed(utf8.encode('a\x1b[Db'))
        ..typed(utf8.encode('\x1b[200~pasted\x1b[201~'));
      expect(line.unsent, 'abpasted');
    });

    test('follows text beyond ASCII, a character split between writes too', () {
      final bytes = utf8.encode('don’t नमस्ते');
      final line = InputLine()
        ..typed(bytes.sublist(0, 4))
        ..typed(bytes.sublist(4));
      expect(line.unsent, 'don’t नमस्ते');
    });

    test('a word deleted is gone, by Ctrl+W or Alt+Backspace', () {
      final line = InputLine()..typed(utf8.encode('fix the cart '));
      line.typed([0x17]);
      expect(line.unsent, 'fix the ');
      line.typed([0x1b, 0x7f]);
      expect(line.unsent, 'fix ');
    });

    test('Ctrl+C and Ctrl+U clear it; a Return the server types sends it', () {
      final line = InputLine()..typed(utf8.encode('one'));
      line.typed([0x03]);
      expect(line.unsent, isEmpty);
      line
        ..typed(utf8.encode('two'))
        ..typedByServer(utf8.encode('message\r'));
      expect(line.unsent, isEmpty);
    });
  });

  group('heldTypedInput', () {
    const markers = ['❯'];
    List<String> screen(String field) => [
      '● Done.',
      '─' * 40,
      field.isEmpty ? '❯' : '❯ $field',
      '─' * 40,
    ];

    test('holds while the composer still shows what was typed', () {
      expect(
        heldTypedInput(
          'please also check the totals',
          rows: screen('please also check the totals'),
          markers: markers,
        ),
        'please also check the totals',
      );
    });

    // Claude Code 2.1.358's screen, read 2026-12-31.
    List<String> claude(String field) => [
      '✻ Brewed for 2m 35s · done 10:05 AM',
      '',
      '─' * 120,
      field.isEmpty ? '❯' : '❯ $field',
      '─' * 120,
      '  ⏵⏵ auto mode on (shift+tab to cycle)',
    ];

    test('the footer below an empty composer is not what was typed', () {
      for (final left in ['a', 'on', 'auto mode', 'cycle']) {
        expect(
          heldTypedInput(left, rows: claude(''), markers: markers),
          isNull,
          reason: left,
        );
      }
      expect(
        heldTypedInput('on', rows: claude('go on'), markers: markers),
        'on',
      );
    });

    test('a hint in the composer is not a letter once typed', () {
      const hint = ['› Ask Codex to do anything', '', '  gpt · 80% left'];
      expect(heldTypedInput('a', rows: hint, markers: ['›']), isNull);
      expect(heldTypedInput('t', rows: hint, markers: ['›']), isNull);
    });

    test('lets go once the composer is empty, or cannot be read', () {
      expect(
        heldTypedInput('typed', rows: screen(''), markers: markers),
        isNull,
      );
      expect(
        heldTypedInput('typed', rows: screen('typed'), markers: null),
        isNull,
      );
      expect(
        heldTypedInput('   ', rows: screen('typed'), markers: markers),
        isNull,
      );
    });
  });
}
