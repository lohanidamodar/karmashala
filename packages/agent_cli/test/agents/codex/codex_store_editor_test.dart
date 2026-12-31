import 'dart:io';

import 'package:agent_cli/src/agents/adapter/agent_store_editor.dart';
import 'package:agent_cli/src/agents/codex/codex_store_editor.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../support/temp_directory.dart';

/// Codex's `session_index.jsonl`, which Codex appends to while we prune it.
void main() {
  late Directory store;
  late File index;
  late StoreEditCounters counters;
  setUp(() {
    store = Directory.systemTemp.createTempSync('codex_store_editor_');
    index = File(p.join(store.path, 'session_index.jsonl'));
    counters = StoreEditCounters();
  });
  tearDown(() => removeTempDirectory(store));

  String line(String id) => '{"id":"$id","thread_name":"$id"}\n';
  Future<void> prune(CodexStoreEditor editor, Set<String> ids) => editor.prune(
    store.path,
    ids,
    StoreEditContext(counters: counters, writeSqlite: (_, _) async {}),
  );

  test('an index naming none of them is not rewritten', () async {
    // The blank line would be lost by any rewrite.
    final text = '${line('a')}\n${line('b')}';
    index.writeAsStringSync(text);

    await prune(const CodexStoreEditor(), {'gone'});

    expect(index.readAsStringSync(), text);
    expect(counters.indexWrites, 0);
  });

  test('a line Codex appends meanwhile is kept', () async {
    index.writeAsStringSync(line('a') + line('b'));
    var appended = false;
    final editor = CodexStoreEditor(
      beforeCommit: (file) async {
        if (appended) return;
        appended = true;
        file.writeAsStringSync(line('c'), mode: FileMode.append);
      },
    );

    await prune(editor, {'a'});

    expect(index.readAsStringSync(), line('b') + line('c'));
    expect(counters.indexWrites, 1);
    expect(store.listSync(), hasLength(1), reason: 'nothing staged');
  });

  test('an index that never settles keeps every line', () async {
    index.writeAsStringSync(line('a'));
    final editor = CodexStoreEditor(
      beforeCommit: (file) async =>
          file.writeAsStringSync(line('c'), mode: FileMode.append),
    );

    await prune(editor, {'a'});

    expect(index.readAsStringSync(), line('a') + line('c') * 3);
    expect(counters.indexWrites, 0);
    expect(store.listSync(), hasLength(1), reason: 'nothing staged');
  });

  test('a linked index stays a link', () async {
    final target = File(p.join(store.path, 'elsewhere.jsonl'))
      ..writeAsStringSync(line('a') + line('b'));
    try {
      Link(index.path).createSync(target.path);
    } on FileSystemException catch (error) {
      return markTestSkipped('this machine will not create a symlink: $error');
    }

    await prune(const CodexStoreEditor(), {'a'});

    expect(FileSystemEntity.isLinkSync(index.path), isTrue);
    expect(target.readAsStringSync(), line('b'));
  });
}
