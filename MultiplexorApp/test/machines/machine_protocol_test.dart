import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:multiplexor/services/machines/machine_protocol.dart';
import 'package:test/test.dart';

void main() {
  List<MachineFrame> decode(Uint8List wire, int Function() step) {
    final MachineFrameDecoder decoder = MachineFrameDecoder();
    final List<MachineFrame> frames = <MachineFrame>[];
    for (int at = 0; at < wire.length;) {
      final int end = min(wire.length, at + step());
      frames.addAll(decoder.add(wire.sublist(at, end)));
      at = end;
    }
    return frames;
  }

  test('messages survive being cut anywhere', () {
    final Random random = Random(7);
    for (int round = 0; round < 60; round++) {
      final List<MachineFrame> sent = <MachineFrame>[
        for (int index = 0; index < 6; index++)
          MachineFrame(
            <String, Object?>{'id': index, 'text': 'line\n§ü ${'x' * index}'},
            random.nextBool()
                ? Uint8List.fromList(
                    List<int>.generate(
                      random.nextInt(9000),
                      (_) => random.nextInt(256),
                    ),
                  )
                : null,
          ),
      ];
      final BytesBuilder wire = BytesBuilder();
      for (final MachineFrame frame in sent) {
        wire.add(encodeMachineFrame(frame));
      }
      final List<MachineFrame> received = decode(
        wire.takeBytes(),
        () => 1 + random.nextInt(round.isEven ? 7 : 4000),
      );
      expect(received, hasLength(sent.length));
      for (int index = 0; index < sent.length; index++) {
        expect(received[index].id, index);
        expect(received[index].head['text'], sent[index].head['text']);
        expect(received[index].bytes, sent[index].bytes);
      }
    }
  });

  test('output of login scripts before the greeting is skipped', () {
    final MachineFrameDecoder decoder = MachineFrameDecoder(greeting: true);
    expect(decoder.add(utf8.encode('Welcome to Ubuntu\n{"id":1}\n')), isEmpty);
    final List<MachineFrame> frames = decoder.add(
      utf8.encode('\x1b[0m$machineGreeting{"protocol":1}\n{"id":2}\n'),
    );
    expect(frames.first.head['protocol'], 1);
    expect(frames.last.id, 2);
  });

  test('endless output without a greeting is refused', () {
    final MachineFrameDecoder decoder = MachineFrameDecoder(greeting: true);
    expect(() {
      for (int index = 0; index < 2000; index++) {
        decoder.add(utf8.encode('${'x' * 1000}\n'));
      }
    }, throwsFormatException);
  });

  test('a message the other side would refuse is never sent', () {
    expect(
      () => encodeMachineFrame(
        MachineFrame(<String, Object?>{'id': 1, 'text': 'x' * maxMachineLine}),
      ),
      throwsStateError,
    );
  });

  test('a broken line and a bad size are refused', () {
    expect(
      () => MachineFrameDecoder().add(utf8.encode('[]\n')),
      throwsFormatException,
    );
    expect(
      () => MachineFrameDecoder().add(utf8.encode('{"id":1,"bytes":-4}\n')),
      throwsFormatException,
    );
  });
}
