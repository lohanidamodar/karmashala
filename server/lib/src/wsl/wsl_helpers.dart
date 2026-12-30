import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import '../pty/win32.dart';

const int _synchronize = 0x00100000;
const int _queryLimitedInformation = 0x1000;

/// Windows' own helper processes of the WSL virtual machine, held so that
/// their end is seen at once: they go when WSL stops. The machine's process
/// (`vmmemWSL`) belongs to the system and cannot be opened (measured
/// 2026-12-30); these run as the user.
abstract interface class WslHelpers {
  /// Whether there was one to hold. Without one nothing tells of a stop.
  bool get any;

  /// Whether every one held still runs. Asks no process and starts none.
  bool get alive;

  void release();

  /// The ones running now; [any] is false off Windows.
  static WslHelpers take() =>
      Platform.isWindows ? _WindowsWslHelpers.take() : const NoWslHelpers();
}

class NoWslHelpers implements WslHelpers {
  const NoWslHelpers();

  @override
  bool get any => false;
  @override
  bool get alive => false;
  @override
  void release() {}
}

class _WindowsWslHelpers implements WslHelpers {
  _WindowsWslHelpers(this._k, this._handles);

  static const _names = {'wslhost.exe', 'wslrelay.exe'};

  /// How many are held, oldest first: those start with the machine and its
  /// distribution and last as long. Younger ones come and go with commands.
  static const _held = 3;

  static _WindowsWslHelpers take() {
    final k = Kernel32.open();
    final found = <({int handle, int started})>[];
    for (final pid in _pids(k)) {
      final handle = k.openProcess(
        _synchronize | _queryLimitedInformation,
        0,
        pid,
      );
      if (handle == 0) continue;
      found.add((handle: handle, started: _started(k, handle)));
    }
    found.sort((a, b) => a.started.compareTo(b.started));
    for (final young in found.skip(_held)) {
      k.closeHandle(young.handle);
    }
    return _WindowsWslHelpers(k, [
      for (final old in found.take(_held)) old.handle,
    ]);
  }

  final Kernel32 _k;
  final List<int> _handles;

  @override
  bool get any => _handles.isNotEmpty;

  @override
  bool get alive =>
      any && _handles.every((h) => _k.waitForSingleObject(h, 0) != 0);

  @override
  void release() {
    _handles
      ..forEach(_k.closeHandle)
      ..clear();
  }

  static List<int> _pids(Kernel32 k) {
    final snapshot = k.createToolhelp32Snapshot(kTh32csSnapProcess, 0);
    if (snapshot == -1 || snapshot == 0) return const [];
    final entry = calloc<ProcessEntry32W>()
      ..ref.dwSize = sizeOf<ProcessEntry32W>();
    final out = <int>[];
    try {
      var more = k.process32FirstW(snapshot, entry);
      while (more != 0) {
        if (_names.contains(_nameOf(entry.ref))) {
          out.add(entry.ref.th32ProcessID);
        }
        more = k.process32NextW(snapshot, entry);
      }
    } finally {
      calloc.free(entry);
      k.closeHandle(snapshot);
    }
    return out;
  }

  static String _nameOf(ProcessEntry32W entry) {
    final out = StringBuffer();
    for (var i = 0; i < 260 && entry.szExeFile[i] != 0; i++) {
      out.writeCharCode(entry.szExeFile[i]);
    }
    return out.toString().toLowerCase();
  }

  static int _started(Kernel32 k, int handle) {
    final times = calloc<Uint64>(4);
    try {
      final ok = k.getProcessTimes(
        handle,
        times,
        times + 1,
        times + 2,
        times + 3,
      );
      return ok == 0 ? 0 : times.value;
    } finally {
      calloc.free(times);
    }
  }
}
