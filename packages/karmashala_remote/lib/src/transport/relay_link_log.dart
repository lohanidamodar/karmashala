/// What a relay connection did, and a log of it that can be read: a link
/// that is "unstable" is otherwise only ever seen from the far side of the
/// relay, where nobody looks.
library;

import 'package:karmashala_relay_protocol/karmashala_relay_protocol.dart';

/// How often a repeated line about one relay may be written again.
const Duration kRelayLogWindow = Duration(minutes: 10);

/// How many drops of connections a peer was using are written per window.
const int kRelayLogPeerDrops = 20;

enum RelayLinkEventKind {
  /// A connection that was up ended, and not because its owner closed it.
  closed,

  /// A dial did not get a connection.
  failed,

  /// A connection came up after [RelayLinkEvent.failures] failed dials.
  recovered,
}

/// One thing that happened to one relay connection. Never carries the
/// rendezvous, an access token or a frame.
class RelayLinkEvent {
  const RelayLinkEvent({
    required this.relay,
    required this.kind,
    this.heardPeer = false,
    this.hungUp = false,
    this.closeCode,
    this.held,
    this.silence,
    this.error,
    this.failures = 0,
    this.retryIn,
  });

  /// The relay's host name alone.
  final String relay;
  final RelayLinkEventKind kind;

  /// Whether the peer ever sent a frame on the connection that ended.
  final bool heardPeer;

  /// Whether this end dropped the connection itself, to dial it afresh.
  final bool hungUp;
  final int? closeCode;

  /// How long the connection had been up.
  final Duration? held;

  /// How long nothing at all had arrived on it, when past the heartbeat.
  final Duration? silence;

  /// Why a dial failed, already scrubbed.
  final String? error;
  final int failures;

  /// The wait before this end dials again.
  final Duration? retryIn;
}

/// Turns [RelayLinkEvent]s into lines, at most a few per relay per
/// [kRelayLogWindow]: a host holds three listeners for every paired device,
/// and a relay that restarts drops them all at once. What was held back is
/// counted in the next line of its kind.
class RelayLinkLog {
  RelayLinkLog(this._write, {this.redials = true, Duration Function()? clock})
    : _clock = clock ?? _monotonic();

  final void Function(String line) _write;

  /// Whether the transport itself dials again, so the wait is worth saying. A
  /// client's does not: its dialer walks the routes instead.
  final bool redials;
  final Duration Function() _clock;
  final Map<(String, RelayLinkEventKind, bool), _Window> _windows = {};

  void note(RelayLinkEvent event) {
    final now = _clock();
    final window = _windows.putIfAbsent((
      event.relay,
      event.kind,
      event.heardPeer,
    ), () => _Window(now));
    if (now - window.since >= kRelayLogWindow) {
      window
        ..since = now
        ..written = 0;
    }
    if (window.written >= (event.heardPeer ? kRelayLogPeerDrops : 1)) {
      window.held++;
      return;
    }
    window.written++;
    final more = window.held;
    window.held = 0;
    _write(
      'relay ${event.relay}: ${_say(event)}'
      '${more == 0 ? '' : ' ($more more like it since the last line)'}',
    );
  }

  String _say(RelayLinkEvent event) {
    final wait = event.retryIn;
    final again = !redials || wait == null
        ? ''
        : '; dialling again in ${_tenths(wait)}s';
    switch (event.kind) {
      case RelayLinkEventKind.recovered:
        return 'connected after ${event.failures} failed '
            'dial${event.failures == 1 ? '' : 's'}';
      case RelayLinkEventKind.failed:
        return 'could not connect: ${event.error}$again';
      case RelayLinkEventKind.closed:
        final what = event.heardPeer
            ? 'a connection in use'
            : 'an idle connection';
        final held = event.held;
        final silence = event.silence;
        return '$what closed'
            '${held == null ? '' : ' after ${held.inSeconds}s'}: '
            '${event.hungUp ? 'hung up by this end' : _code(event.closeCode)}'
            '${silence == null ? '' : ', nothing heard for '
                      '${silence.inSeconds}s'}'
            '$again';
    }
  }

  static String _tenths(Duration wait) =>
      (wait.inMilliseconds / 1000).toStringAsFixed(1);

  static String _code(int? code) => switch (code) {
    null || 1005 || 1006 => 'no close frame, the network dropped it',
    kClosePeerLeft => '$code, the other end left',
    kClosePeerFailed => '$code, the other end\'s socket failed',
    kCloseNoPeer => '$code, nobody else came',
    kCloseBusy => '$code, the rendezvous was full',
    kCloseFrameTooLarge => '$code, a frame was too large',
    kCloseImpatient => '$code, too much was sent before the other end came',
    1001 => '$code, going away or no heartbeat answer',
    _ => '$code',
  };
}

class _Window {
  _Window(this.since);

  Duration since;
  int written = 0;
  int held = 0;
}

Duration Function() _monotonic() {
  final watch = Stopwatch()..start();
  return () => watch.elapsed;
}
