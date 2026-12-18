/// Pairing with a server from the code `karmashala_host pair` printed, on a
/// machine that is told where that server is — a desktop window (Settings →
/// Machines → *Add a machine*) or another server using its devices
/// (`devicePeers.add`). A phone races its routes instead; that stays the
/// app's.
library;

import '../pairing/host_pairing_invite.dart';
import '../pairing/pairing_code.dart';
import '../pairing/pairing_payload.dart';
import '../protocol.dart';
import '../transport/remote_transport.dart';
import 'companion_pairing_client.dart';
import 'companion_store.dart';
import 'desktop_client.dart' show parseEndpoint;

/// The pairing a code made, and the `host:port` it was reached at when that
/// was an address rather than a relay: the first route every later dial
/// tries ([CompanionPairing.directEndpoint]).
typedef ServerCodePairing = ({CompanionPairing record, String? direct});

/// Pairs [client] with the server [code] names: its host invite, its QR
/// payload, or the typed code with [address] (`host:port`). [lanDialer]
/// opens a socket to an address. [grantsHint] is the `pair` flag the person
/// should have used, for the sentence a code that is not one quotes (e.g.
/// `--grants desktop`). Throws [CompanionPairingException] in words.
///
/// Only the exchange: whether the grants it came back with are the ones
/// wanted is the caller's to judge.
Future<ServerCodePairing> pairWithServerCode({
  required CompanionPairingClient client,
  required String code,
  required RemoteTransport Function(String host, int port) lanDialer,
  String? address,
  String grantsHint = '',
  Duration timeout = const Duration(seconds: 30),
}) async {
  final text = code.trim();
  final typedAddress = address?.trim().isEmpty ?? true ? null : address!.trim();
  if (typedAddress != null && parseEndpoint(typedAddress) == null) {
    throw const CompanionPairingException(
      'The address is host:port — the server\'s address and its phone '
      'listener\'s port (47820 unless its server.json says otherwise).',
    );
  }
  RemoteTransport? lan(String? endpoint) {
    final at = parseEndpoint(endpoint);
    if (at == null) return null;
    return lanDialer(at.$1, at.$2);
  }

  if (HostPairingInvite.looksLike(text)) {
    final HostPairingInvite invite;
    try {
      invite = HostPairingInvite.decode(text);
    } on HostInviteExpiredException catch (error) {
      throw CompanionPairingException(error.message);
    } on HostInviteTooNewException {
      throw const CompanionPairingException(
        'This code was made by a newer Karmashala. Update this app, then '
        'try it again.',
      );
    } on ProtocolException {
      throw const CompanionPairingException('That is not a Karmashala code.');
    }
    final direct = invite.route == HostRoute.direct
        ? invite.endpoint
        : typedAddress;
    final record = await client.pairWithTypedCode(
      codeSecret: PairingCode.tryDecode(invite.code)!,
      relay: invite.relay ?? Uri.parse('https://invalid.local'),
      transport: lan(direct),
      timeout: timeout,
    );
    return (record: record, direct: direct);
  }
  if (text.startsWith('{')) {
    final PairingPayload payload;
    try {
      payload = PairingPayload.decode(text);
    } on Object {
      throw const CompanionPairingException('That is not a Karmashala code.');
    }
    if (typedAddress == null && !namesRelay(payload)) {
      throw const CompanionPairingException(
        'This code names no relay: give the server\'s address too.',
      );
    }
    final record = await client.pair(
      payload,
      transport: lan(typedAddress),
      timeout: timeout,
    );
    return (record: record, direct: typedAddress);
  }
  final secret = PairingCode.tryDecode(text);
  if (secret == null) {
    throw CompanionPairingException(
      'That is not a Karmashala code. Paste the code `karmashala_host pair'
      '${grantsHint.isEmpty ? '' : ' $grantsHint'}` printed, or its payload.',
    );
  }
  if (typedAddress == null) {
    throw const CompanionPairingException(
      'A typed code needs the server\'s address (host:port), or paste the '
      'whole payload instead.',
    );
  }
  final record = await client.pairWithTypedCode(
    codeSecret: secret,
    relay: Uri.parse('https://invalid.local'),
    transport: lan(typedAddress),
    timeout: timeout,
  );
  return (record: record, direct: typedAddress);
}

/// Whether [payload] names a relay to meet its server on: a desktop's own
/// code made with no relay names `invalid.local`, which is nowhere.
bool namesRelay(PairingPayload payload) =>
    payload.relay.host != 'invalid.local';

/// [record] with the address it was paired at as its first route, when it
/// was paired at one.
CompanionPairing withDirectRoute(CompanionPairing record, String? direct) =>
    direct == null
    ? record
    : record.copyWith(directEndpoint: direct, route: HostRoute.direct);
