import 'package:agent_cli/process.dart';
import 'package:karmashala_host/src/wsl/wsl_helpers.dart';
import 'package:karmashala_host/src/wsl/wsl_running.dart';
import 'package:test/test.dart';

class _Helpers implements WslHelpers {
  _Helpers(this._machine);
  final _Machine _machine;
  late final int _boot = _machine.boot;
  late final bool _any = _machine.on && _machine.tells;
  @override
  bool get any => _any;
  @override
  bool get alive => _any && _machine.on && _machine.boot == _boot;
  @override
  void release() {}
}

/// WSL as Windows shows it: on or off, and how often it was asked.
class _Machine {
  bool on = true;
  bool tells = true;
  int boot = 0;
  int asked = 0;
  int exitCode = 0;
  var now = DateTime.utc(2026, 12, 30);

  WslHelpers helpers() {
    final taken = _Helpers(this);
    taken.any;
    taken._boot;
    return taken;
  }

  Future<CommandResult> run(CommandRequest request) async {
    expect(request.arguments, ['-l', '--running', '-q']);
    asked++;
    return CommandResult(
      exitCode: exitCode,
      stdout: on ? 'a\u0000r\u0000c\u0000h\u0000\r\n' : '',
      stderr: '',
    );
  }

  late final wsl = WslRunning(run: run, helpers: helpers, clock: () => now);

  void pass(Duration time) => now = now.add(time);
}

void main() {
  late _Machine machine;
  setUp(() => machine = _Machine());
  const tick = Duration(milliseconds: 400);

  test(
    'an empty answer means nothing runs, not that nothing is known',
    () async {
      machine.on = false;
      expect(await machine.wsl.isRunning('arch'), isFalse);
    },
  );

  test(
    'a stop is known at the next question, not when the answer is old',
    () async {
      expect(await machine.wsl.isRunning('Arch'), isTrue);
      machine.pass(const Duration(seconds: 3));
      expect(await machine.wsl.isRunning('arch'), isTrue);
      expect(machine.asked, 1);
      machine.on = false;
      machine.pass(tick);
      expect(await machine.wsl.isRunning('arch'), isFalse);
      expect(machine.asked, 2);
    },
  );

  test('a stop right after the answer is never read as running', () async {
    await machine.wsl.isRunning('arch');
    machine.on = false;
    machine.pass(tick);
    expect(await machine.wsl.isRunning('arch'), isNot(isTrue));
  });

  test(
    'stopped, Windows is asked again only when old or WSL is back',
    () async {
      machine.on = false;
      for (var i = 0; i < 30; i++) {
        expect(await machine.wsl.isRunning('arch'), isFalse);
        machine.pass(tick);
      }
      expect(machine.asked, 1);
      machine
        ..on = true
        ..boot = 1
        ..pass(const Duration(seconds: 2));
      expect(await machine.wsl.isRunning('arch'), isTrue);
    },
  );

  test('with nothing to tell of a stop, "running" is not kept', () async {
    machine.tells = false;
    expect(await machine.wsl.isRunning('arch'), isTrue);
    machine.pass(tick);
    expect(await machine.wsl.isRunning('arch'), isNull);
    machine.pass(const Duration(seconds: 15));
    expect(await machine.wsl.isRunning('arch'), isTrue);
  });

  test('a question that failed is not known, and reaches nothing', () async {
    machine.exitCode = 1;
    expect(await machine.wsl.isRunning('arch'), isNull);
    expect(await machine.wsl.mayRead(r'\\wsl.localhost\arch\home'), isFalse);
  });

  test('only a path in a distribution is held back', () async {
    machine.on = false;
    expect(await machine.wsl.mayRead(r'C:\Users\u'), isTrue);
    expect(machine.asked, 0);
    expect(await machine.wsl.mayRead(r'\\wsl$\arch\home'), isFalse);
    expect(wslDistributionOfPath('//wsl.localhost/Arch/home'), 'Arch');
    expect(wslDistributionOfPath(r'\\server\share'), isNull);
  });

  test('questions asked together are one', () async {
    await Future.wait([
      for (var i = 0; i < 5; i++) machine.wsl.isRunning('arch'),
    ]);
    expect(machine.asked, 1);
  });
}
