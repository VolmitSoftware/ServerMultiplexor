import 'package:multiplexor/utils/terminal/term_events.dart';
import 'package:multiplexor/utils/terminal/windows_console.dart';
import 'package:test/test.dart';

/// Win32 MOUSE_EVENT_RECORD button and flag bits.
const int _left = 0x0001;
const int _back = 0x0008;
const int _moved = 0x0001;
const int _wheeled = 0x0004;
const int _hWheeled = 0x0008;

List<TermEvent> _parse(String? report) {
  if (report == null) return const <TermEvent>[];
  final TermEventParser parser = TermEventParser();
  return <TermEvent>[
    for (final int byte in report.codeUnits) ...parser.add(byte),
  ];
}

void main() {
  group('WindowsMouseTranslator', () {
    test('reports a left click as an SGR press and release', () {
      final WindowsMouseTranslator mouse = WindowsMouseTranslator();
      final TermEvent down = _parse(
        mouse.translate(col: 4, row: 2, buttons: _left, flags: 0),
      ).single;
      expect(down.kind, TermEventKind.mouseDown);
      expect(down.col, 4);
      expect(down.row, 2);
      final TermEvent up = _parse(
        mouse.translate(col: 4, row: 2, buttons: 0, flags: 0),
      ).single;
      expect(up.kind, TermEventKind.mouseUp);
    });

    test('maps the vertical wheel by the sign of its delta', () {
      final WindowsMouseTranslator mouse = WindowsMouseTranslator();
      expect(
        _parse(
          mouse.translate(col: 1, row: 1, buttons: 120 << 16, flags: _wheeled),
        ).single.kind,
        TermEventKind.wheelUp,
      );
      expect(
        _parse(
          mouse.translate(
            col: 1,
            row: 1,
            buttons: (-120 & 0xFFFF) << 16,
            flags: _wheeled,
          ),
        ).single.kind,
        TermEventKind.wheelDown,
      );
    });

    test('ignores the horizontal wheel instead of reporting a press', () {
      final WindowsMouseTranslator mouse = WindowsMouseTranslator();
      expect(
        mouse.translate(col: 1, row: 1, buttons: 120 << 16, flags: _hWheeled),
        isNull,
      );
      expect(mouse.translate(col: 1, row: 1, buttons: 0, flags: 0), isNull);
    });

    test('ignores back and forward buttons, press and release', () {
      final WindowsMouseTranslator mouse = WindowsMouseTranslator();
      expect(mouse.translate(col: 3, row: 3, buttons: _back, flags: 0), isNull);
      expect(mouse.translate(col: 3, row: 3, buttons: 0, flags: 0), isNull);
    });

    test('reports plain motion only while hover is on', () {
      final WindowsMouseTranslator mouse = WindowsMouseTranslator();
      expect(
        mouse.translate(col: 3, row: 5, buttons: 0, flags: _moved),
        isNull,
      );
      mouse.hover = true;
      final TermEvent event = _parse(
        mouse.translate(col: 3, row: 5, buttons: 0, flags: _moved),
      ).single;
      expect(event.kind, TermEventKind.mouseMove);
      expect(event.button, 3);
      expect((event.col, event.row), (3, 5));
    });
  });
}
