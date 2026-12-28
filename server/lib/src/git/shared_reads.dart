import 'dart:async';

/// One read of a kind at a time, however often it is asked.
///
/// Every turn that ends has each client read its checkout again. When WSL
/// stopped answering, each of those asks started another `git status` beside
/// the ones already hanging. Here an ask made while the same read runs waits
/// for **one** read that starts after it, shared with every other such ask:
/// never the running one, whose answer may predate the change being asked
/// about.
class SharedReads {
  final _running = <String, _Next?>{};

  /// [read]'s answer; asks with the same [key] are the same read.
  Future<Object?> run(String key, Future<Object?> Function() read) {
    if (!_running.containsKey(key)) return _start(key, read);
    return (_running[key] ??= _Next(read)).answer.future;
  }

  Future<Object?> _start(String key, Future<Object?> Function() read) async {
    _running[key] = null;
    try {
      return await read();
    } finally {
      final next = _running.remove(key);
      if (next != null) next.answer.complete(_start(key, next.read));
    }
  }
}

/// The read asked for while another ran, and what its askers wait on.
class _Next {
  _Next(this.read);

  final Future<Object?> Function() read;
  final answer = Completer<Object?>();
}
