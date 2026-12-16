/// What a suspended host link holds, and what it can send again: a busy
/// server writes hundreds of small frames in the seconds a phone is away, and
/// none of that may cost the link its resume.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:karmashala_remote/remote.dart';
import 'package:test/test.dart';

void main() {
  late SealedChannel hostChannel;
  late SealedChannel phoneChannel;
  late SealedHostLink host;
  late SealedHostLink phone;
  late List<Uint8List> toPhone;
  late List<int> phoneGot;

  setUp(() async {
    final key = SecretKeyData(List<int>.generate(32, (i) => i + 1));
    hostChannel = await SealedChannel.forDevice(
      deviceKey: key,
      role: ChannelRole.host,
    );
    phoneChannel = await SealedChannel.forDevice(
      deviceKey: key,
      role: ChannelRole.companion,
    );
    toPhone = [];
    phoneGot = [];
    host = SealedHostLink(
      channel: hostChannel,
      sendSealed: toPhone.add,
      nextReceiveSequence: 0,
      retainForResume: true,
    );
    phone = SealedHostLink(
      channel: phoneChannel,
      sendSealed: (_) {},
      nextReceiveSequence: 0,
      retainForResume: true,
    );
    phone.incoming.listen(phoneGot.addAll);
  });

  /// [count] writes, each sealed as a frame of its own where one is sealed.
  Future<List<int>> write(int count, {int size = 1}) async {
    final wrote = <int>[];
    for (var i = 0; i < count && !host.isClosed; i++) {
      final bytes = Uint8List(size)..fillRange(0, size, i & 0xff);
      wrote.addAll(bytes);
      host.add(bytes);
      await host.flush();
    }
    return wrote;
  }

  Future<void> deliver() async {
    for (final frame in toPhone.toList()) {
      phone.receive(await phoneChannel.unseal(frame));
    }
    toPhone.clear();
  }

  /// The phone's `link.resume` and the server's answer, as the owners of the
  /// two ends drive them.
  Future<bool> resume() async {
    phone.suspend();
    late int last;
    final asked = await phone.sealResume((sequence, lastReceived, skip) {
      last = lastReceived;
      return [1];
    });
    final ask = await hostChannel.unseal(asked!);
    toPhone.clear();
    final took = await host.resume(
      peerLastReceived: last,
      peerResumeSequence: ask.sequence,
      answer: (sequence, lastReceived, skip) => [2],
    );
    if (!took) return false;
    await host.flush();
    final answer = await phoneChannel.unseal(toPhone.removeAt(0));
    final done = await phone.completeResume(
      peerLastReceived: host.lastReceived,
      peerAnswerSequence: answer.sequence,
    );
    if (!done) return false;
    await deliver();
    await pumpEventQueue();
    return true;
  }

  test('a busy server\'s small writes do not end a suspended link: all of '
      'them arrive, in order, after the resume', () async {
    final before = await write(3);
    await deliver();
    host.suspend();
    final during = await write(5000);
    expect(host.isClosed, isFalse, reason: '${host.closeReason}');
    expect(toPhone, isEmpty);

    expect(await resume(), isTrue);
    final after = await write(2);
    await deliver();
    await pumpEventQueue();
    expect(phoneGot, [...before, ...during, ...after]);
  });

  test(
    'what is withheld does not push out what the dropped socket lost',
    () async {
      final lost = await write(200);
      host.suspend();
      final during = await write(200);

      expect(await resume(), isTrue, reason: '${host.closeReason}');
      expect(phoneGot, [...lost, ...during]);
    },
  );

  test('a dead socket that took thousands of small frames before it was '
      'noticed is still resumed', () async {
    final lost = await write(2000);
    host.suspend();

    expect(await resume(), isTrue, reason: '${host.closeReason}');
    expect(phoneGot, lost);
  });

  test('bytes still bound what a suspended link holds', () async {
    host.suspend();
    await write(20, size: kHostLinkRetainBytes ~/ 16);
    expect(host.isClosed, isTrue);
    expect(host.closeReason, contains('the resume window overflowed'));
  });

  test('the frames a resume may carry fit the channel\'s forward gap', () {
    expect(
      kHostLinkRetainFrames + kHostLinkMaxResumeFrames,
      lessThan(kDefaultMaxForwardGap),
    );
  });
}
