import 'package:multiplexor/utils/terminal/term_events.dart';
import 'package:test/test.dart';

List<TermEvent> feed(TermEventParser parser, String sequence) {
  final List<TermEvent> events = <TermEvent>[];
  for (final int byte in sequence.codeUnits) {
    events.addAll(parser.add(byte));
  }
  return events;
}

void main() {
  group('TermEventParser keys', () {
    test('parses printable characters', () {
      final TermEventParser parser = TermEventParser();
      final List<TermEvent> events = feed(parser, 'q');
      expect(events, hasLength(1));
      expect(events.single.kind, TermEventKind.char);
      expect(events.single.char, 'q');
    });

    test('preserves case for uppercase letters', () {
      final TermEventParser parser = TermEventParser();
      final List<TermEvent> events = feed(parser, 'R');
      expect(events, hasLength(1));
      expect(events.single.kind, TermEventKind.char);
      expect(events.single.char, 'R');
    });

    test('parses enter for both CR and LF', () {
      final TermEventParser parser = TermEventParser();
      expect(feed(parser, '\r').single.kind, TermEventKind.enter);
      expect(feed(parser, '\n').single.kind, TermEventKind.enter);
    });

    test('parses arrow keys from CSI sequences', () {
      final TermEventParser parser = TermEventParser();
      expect(feed(parser, '\x1B[A').single.kind, TermEventKind.arrowUp);
      expect(feed(parser, '\x1B[B').single.kind, TermEventKind.arrowDown);
      expect(feed(parser, '\x1B[C').single.kind, TermEventKind.arrowRight);
      expect(feed(parser, '\x1B[D').single.kind, TermEventKind.arrowLeft);
    });

    test('parses SS3 arrow variants', () {
      final TermEventParser parser = TermEventParser();
      expect(feed(parser, '\x1BOA').single.kind, TermEventKind.arrowUp);
    });

    test('parses ctrl-c', () {
      final TermEventParser parser = TermEventParser();
      expect(feed(parser, '\x03').single.kind, TermEventKind.ctrlC);
    });

    test('parses tab', () {
      final TermEventParser parser = TermEventParser();
      expect(feed(parser, '\t').single.kind, TermEventKind.tab);
    });

    test('resolves a lone escape via timeout', () {
      final TermEventParser parser = TermEventParser();
      expect(feed(parser, '\x1B'), isEmpty);
      expect(parser.hasPartial, isTrue);
      final TermEvent? resolved = parser.timeout();
      expect(resolved?.kind, TermEventKind.escape);
      expect(parser.hasPartial, isFalse);
    });

    test('timeout returns null when nothing is pending', () {
      final TermEventParser parser = TermEventParser();
      expect(parser.timeout(), isNull);
    });

    test('parses utf8 multi-byte character', () {
      final TermEventParser parser = TermEventParser();
      final List<TermEvent> events = <TermEvent>[];
      for (final int byte in <int>[0xC3, 0xA9]) {
        events.addAll(parser.add(byte));
      }
      expect(events.single.kind, TermEventKind.char);
      expect(events.single.char, 'é');
    });
  });

  group('TermEventParser mouse', () {
    test('parses SGR left button press with position', () {
      final TermEventParser parser = TermEventParser();
      final List<TermEvent> events = feed(parser, '\x1B[<0;34;12M');
      expect(events, hasLength(1));
      expect(events.single.kind, TermEventKind.mouseDown);
      expect(events.single.col, 34);
      expect(events.single.row, 12);
      expect(events.single.button, 0);
    });

    test('parses SGR left button release', () {
      final TermEventParser parser = TermEventParser();
      final TermEvent event = feed(parser, '\x1B[<0;5;7m').single;
      expect(event.kind, TermEventKind.mouseUp);
      expect(event.row, 7);
    });

    test('parses wheel up and wheel down', () {
      final TermEventParser parser = TermEventParser();
      expect(feed(parser, '\x1B[<64;1;1M').single.kind, TermEventKind.wheelUp);
      expect(
        feed(parser, '\x1B[<65;1;1M').single.kind,
        TermEventKind.wheelDown,
      );
    });

    test('parses SGR motion with no button held as mouseMove', () {
      final TermEventParser parser = TermEventParser();
      final TermEvent event = feed(parser, '\x1B[<35;10;5M').single;
      expect(event.kind, TermEventKind.mouseMove);
      expect(event.col, 10);
      expect(event.row, 5);
    });

    test('parses SGR drag motion (button held) as mouseMove', () {
      final TermEventParser parser = TermEventParser();
      final TermEvent event = feed(parser, '\x1B[<32;3;4M').single;
      expect(event.kind, TermEventKind.mouseMove);
      expect(event.col, 3);
      expect(event.row, 4);
    });

    test(
      'parses SGR motion with release-suffix identically to press-suffix',
      () {
        final TermEventParser parser = TermEventParser();
        final TermEvent event = feed(parser, '\x1B[<35;10;5m').single;
        expect(event.kind, TermEventKind.mouseMove);
        expect(event.col, 10);
        expect(event.row, 5);
      },
    );
  });

  group('TermEventParser legacy X10 mouse', () {
    // X10 encoding: ESC [ M cb cx cy with each value offset by 32. Sent by
    // terminals that ignore the SGR-1006 extension.
    String x10(int cb, int col, int row) {
      return '\x1B[M${String.fromCharCode(cb + 32)}'
          '${String.fromCharCode(col + 32)}${String.fromCharCode(row + 32)}';
    }

    test('parses a left button press with position', () {
      final TermEventParser parser = TermEventParser();
      final List<TermEvent> events = feed(parser, x10(0, 34, 12));
      expect(events, hasLength(1));
      expect(events.single.kind, TermEventKind.mouseDown);
      expect(events.single.col, 34);
      expect(events.single.row, 12);
      expect(events.single.button, 0);
    });

    test('parses a release (X10 reports button 3 on release)', () {
      final TermEventParser parser = TermEventParser();
      final TermEvent event = feed(parser, x10(3, 5, 7)).single;
      expect(event.kind, TermEventKind.mouseUp);
      expect(event.row, 7);
      expect(event.col, 5);
    });

    test('parses wheel up and wheel down', () {
      final TermEventParser parser = TermEventParser();
      expect(feed(parser, x10(64, 1, 1)).single.kind, TermEventKind.wheelUp);
      expect(feed(parser, x10(65, 1, 1)).single.kind, TermEventKind.wheelDown);
    });

    test('ignores motion events', () {
      final TermEventParser parser = TermEventParser();
      expect(feed(parser, x10(32, 9, 9)).single.kind, TermEventKind.unknown);
    });

    test('press then release then a key parses in sequence', () {
      final TermEventParser parser = TermEventParser();
      final List<TermEvent> events = feed(
        parser,
        '${x10(0, 10, 6)}${x10(3, 10, 6)}q',
      );
      expect(events, hasLength(3));
      expect(events[0].kind, TermEventKind.mouseDown);
      expect(events[1].kind, TermEventKind.mouseUp);
      expect(events[2].kind, TermEventKind.char);
      expect(events[2].char, 'q');
    });

    test('timeout mid-sequence resolves to unknown and recovers', () {
      final TermEventParser parser = TermEventParser();
      expect(feed(parser, '\x1B[M'), isEmpty);
      expect(parser.timeout()!.kind, TermEventKind.unknown);
      expect(feed(parser, 'q').single.kind, TermEventKind.char);
    });
  });

  group('TermEventParser cursor report', () {
    test('parses CPR response', () {
      final TermEventParser parser = TermEventParser();
      final TermEvent event = feed(parser, '\x1B[24;80R').single;
      expect(event.kind, TermEventKind.cursorReport);
      expect(event.row, 24);
      expect(event.col, 80);
    });

    test('recovers cleanly when garbage precedes a CPR response', () {
      final TermEventParser parser = TermEventParser();
      final List<TermEvent> events = feed(parser, 'ab\x1B[3;1R');
      expect(events, hasLength(3));
      expect(events.last.kind, TermEventKind.cursorReport);
      expect(events.last.row, 3);
    });
  });

  group('TermEventParser alt keys', () {
    test('maps Option+Left and Option+Right (ESC b, ESC f) to word moves', () {
      final TermEventParser parser = TermEventParser();
      final TermEvent left = feed(parser, '\x1Bb').single;
      expect(left.kind, TermEventKind.arrowLeft);
      expect(left.alt, isTrue);
      final TermEvent right = feed(parser, '\x1Bf').single;
      expect(right.kind, TermEventKind.arrowRight);
      expect(right.alt, isTrue);
      expect(parser.hasPartial, isFalse);
    });

    test('reads ESC then a letter in one chunk as Escape, then the letter', () {
      final TermEventParser parser = TermEventParser();
      final List<TermEvent> events = feed(parser, '\x1Bq');
      expect(events.map((TermEvent e) => e.kind), <TermEventKind>[
        TermEventKind.escape,
        TermEventKind.char,
      ]);
      expect(events.last.char, 'q');
      expect(events.any((TermEvent e) => e.alt), isFalse);
      expect(parser.hasPartial, isFalse);
    });

    test('keeps every key after an Escape typed ahead', () {
      final TermEventParser parser = TermEventParser();
      final List<TermEvent> events = feed(parser, '\x1Bxq');
      expect(events.map((TermEvent e) => e.kind), <TermEventKind>[
        TermEventKind.escape,
        TermEventKind.char,
        TermEventKind.char,
      ]);
      expect(events.skip(1).map((TermEvent e) => e.char), <String>['x', 'q']);
    });

    test('reads ESC then a multi-byte character as Escape, then it', () {
      final TermEventParser parser = TermEventParser();
      final List<TermEvent> events = <TermEvent>[];
      for (final int byte in <int>[0x1B, 0xC3, 0xA9]) {
        events.addAll(parser.add(byte));
      }
      expect(events.map((TermEvent e) => e.kind), <TermEventKind>[
        TermEventKind.escape,
        TermEventKind.char,
      ]);
      expect(events.last.char, '\u00E9');
      expect(events.last.alt, isFalse);
    });

    test('reads ESC then a control key as Escape, then that key', () {
      final TermEventParser parser = TermEventParser();
      final List<TermEvent> events = feed(parser, '\x1B\r');
      expect(events.map((TermEvent e) => e.kind), <TermEventKind>[
        TermEventKind.escape,
        TermEventKind.enter,
      ]);
      expect(events.last.alt, isFalse);
    });

    test('a stray continuation byte after ESC does not leak alt', () {
      final TermEventParser parser = TermEventParser();
      expect(parser.add(0x1B), isEmpty);
      expect(parser.add(0xA9).map((TermEvent e) => e.kind), <TermEventKind>[
        TermEventKind.escape,
        TermEventKind.unknown,
      ]);
      expect(feed(parser, '\x1B[D').single.alt, isFalse);
    });

    test('maps Option+Backspace (ESC DEL, ESC ^H) to an alt backspace', () {
      final TermEventParser parser = TermEventParser();
      for (final String chord in <String>['\x1B\x7F', '\x1B\x08']) {
        final TermEvent event = feed(parser, chord).single;
        expect(event.kind, TermEventKind.backspace);
        expect(event.alt, isTrue);
      }
      expect(parser.hasPartial, isFalse);
    });

    test('maps ESC ESC CSI (iTerm2 Esc+) to the key with alt', () {
      final TermEventParser parser = TermEventParser();
      final TermEvent event = feed(parser, '\x1B\x1B[D').single;
      expect(event.kind, TermEventKind.arrowLeft);
      expect(event.alt, isTrue);
      final TermEvent up = feed(parser, '\x1B\x1BOA').single;
      expect(up.kind, TermEventKind.arrowUp);
      expect(up.alt, isTrue);
    });

    test('reads the xterm alt modifier on CSI keys', () {
      final TermEventParser parser = TermEventParser();
      final TermEvent event = feed(parser, '\x1B[1;3D').single;
      expect(event.kind, TermEventKind.arrowLeft);
      expect(event.alt, isTrue);
      expect(feed(parser, '\x1B[1;2D').single.alt, isFalse);
      expect(feed(parser, '\x1B[D').single.alt, isFalse);
    });

    test('a lone escape still resolves to escape on timeout', () {
      final TermEventParser parser = TermEventParser();
      expect(feed(parser, '\x1B'), isEmpty);
      expect(parser.timeout()!.kind, TermEventKind.escape);
    });

    test('a double escape with nothing after resolves to one escape', () {
      final TermEventParser parser = TermEventParser();
      expect(feed(parser, '\x1B\x1B'), isEmpty);
      expect(parser.timeout()!.kind, TermEventKind.escape);
      expect(parser.hasPartial, isFalse);
    });

    test('the alt flag does not leak into the next key', () {
      final TermEventParser parser = TermEventParser();
      feed(parser, '\x1B\x1B[D');
      expect(feed(parser, '\x1B[D').single.alt, isFalse);
      feed(parser, '\x1B\x1B');
      parser.timeout();
      expect(feed(parser, '\x1B[C').single.alt, isFalse);
    });
  });

  group('TermEventParser mouse buttons and modifiers', () {
    test('keeps wheel direction under Shift and Ctrl', () {
      final TermEventParser parser = TermEventParser();
      expect(feed(parser, '\x1B[<68;1;1M').single.kind, TermEventKind.wheelUp);
      expect(
        feed(parser, '\x1B[<69;1;1M').single.kind,
        TermEventKind.wheelDown,
      );
      expect(feed(parser, '\x1B[<80;1;1M').single.kind, TermEventKind.wheelUp);
      expect(
        feed(parser, '\x1B[<81;1;1M').single.kind,
        TermEventKind.wheelDown,
      );
    });

    test('ignores horizontal scrolling', () {
      final TermEventParser parser = TermEventParser();
      expect(feed(parser, '\x1B[<66;1;1M').single.kind, TermEventKind.unknown);
      expect(feed(parser, '\x1B[<67;1;1M').single.kind, TermEventKind.unknown);
      expect(feed(parser, '\x1B[<70;1;1M').single.kind, TermEventKind.unknown);
    });

    test('ignores back and forward buttons', () {
      final TermEventParser parser = TermEventParser();
      expect(feed(parser, '\x1B[<128;3;4M').single.kind, TermEventKind.unknown);
      expect(feed(parser, '\x1B[<128;3;4m').single.kind, TermEventKind.unknown);
      expect(feed(parser, '\x1B[<129;3;4M').single.kind, TermEventKind.unknown);
    });

    test('reads a modified click as the same button', () {
      final TermEventParser parser = TermEventParser();
      final TermEvent event = feed(parser, '\x1B[<16;3;4M').single;
      expect(event.kind, TermEventKind.mouseDown);
      expect(event.button, 0);
      expect(feed(parser, '\x1B[<6;3;4M').single.button, 2);
    });

    test('applies the same rules to legacy X10 reports', () {
      final TermEventParser parser = TermEventParser();
      String x10(int cb) => '\x1B[M${String.fromCharCode(cb + 32)}!!';
      expect(feed(parser, x10(68)).single.kind, TermEventKind.wheelUp);
      expect(feed(parser, x10(66)).single.kind, TermEventKind.unknown);
      expect(feed(parser, x10(128)).single.kind, TermEventKind.unknown);
    });
  });

  group('TermEventParser chords, drags and pastes', () {
    test('names the letter of a control chord', () {
      final TermEvent event = feed(TermEventParser(), '\x06').single;
      expect(event.kind, TermEventKind.control);
      expect(event.char, 'f');
    });

    test('reports Shift with navigation keys and Tab', () {
      final TermEventParser parser = TermEventParser();
      final TermEvent up = feed(parser, '\x1B[1;2A').single;
      expect(up.kind, TermEventKind.arrowUp);
      expect(up.shift, isTrue);
      expect(up.alt, isFalse);
      expect(feed(parser, '\x1B[A').single.shift, isFalse);
      final TermEvent back = feed(parser, '\x1B[Z').single;
      expect(back.kind, TermEventKind.tab);
      expect(back.shift, isTrue);
    });

    test('a drag carries the held button', () {
      final TermEvent event = feed(TermEventParser(), '\x1B[<32;5;6M').single;
      expect(event.kind, TermEventKind.mouseMove);
      expect((event.button, event.col, event.row), (0, 5, 6));
    });

    test('a paste arrives whole, however it is chunked', () {
      final TermEventParser parser = TermEventParser();
      expect(feed(parser, '\x1B[200~say h\u0001i\r\nstop'), isEmpty);
      expect(parser.timeout(), isNull);
      final TermEvent event = feed(parser, '\nq\x1B[201~').single;
      expect(event.kind, TermEventKind.paste);
      expect(event.char, 'say h\u0001i\nstop\nq');
      expect(feed(parser, 'q').single.kind, TermEventKind.char);
    });

    test('a paste that never ends is given up', () {
      final TermEventParser parser = TermEventParser();
      feed(parser, '\x1B[200~abc');
      TermEvent? event;
      for (int tick = 0; tick < 20 && event == null; tick++) {
        event = parser.timeout();
      }
      expect(event?.char, 'abc');
      expect(feed(parser, 'q').single.kind, TermEventKind.char);
    });
  });
}
