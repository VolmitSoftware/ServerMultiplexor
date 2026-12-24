/// Terminal input event model and incremental escape-sequence parser.
///
/// The parser is pure: feed it bytes with [TermEventParser.add] and it emits
/// [TermEvent]s. When a read times out while a partial sequence is pending,
/// call [TermEventParser.timeout] to resolve ambiguity (a lone ESC byte is a
/// real Escape key press only once no continuation arrived).
library;

import 'dart:convert';

enum TermEventKind {
  char,
  enter,
  escape,
  backspace,
  tab,
  ctrlC,
  ctrlK,

  /// Ctrl with the letter in [TermEvent.char], for the letters that have no
  /// kind of their own.
  control,

  /// Pasted text in [TermEvent.char], delivered whole.
  paste,
  arrowUp,
  arrowDown,
  arrowLeft,
  arrowRight,
  home,
  end,
  pageUp,
  pageDown,
  delete,
  mouseDown,
  mouseUp,
  mouseMove,
  wheelUp,
  wheelDown,
  cursorReport,
  unknown,
}

class TermEvent {
  const TermEvent(
    this.kind, {
    this.char = '',
    this.row = 0,
    this.col = 0,
    this.button = 0,
    this.alt = false,
    this.shift = false,
  });

  final TermEventKind kind;

  /// Printable character for [TermEventKind.char], the letter for
  /// [TermEventKind.control] and the text for [TermEventKind.paste].
  final String char;

  /// 1-based terminal row for mouse events and cursor reports.
  final int row;

  /// 1-based terminal column for mouse events and cursor reports.
  final int col;

  /// Raw button code for mouse events (0 left, 1 middle, 2 right). A
  /// [TermEventKind.mouseMove] carries the button being dragged, 3 for none.
  final int button;

  /// Alt (Option, Meta) was held. Alt+Left and Alt+Right are word moves.
  final bool alt;

  /// Shift was held with a navigation key or Tab.
  final bool shift;

  TermEvent _with({bool alt = false, bool shift = false}) => TermEvent(
    kind,
    char: char,
    row: row,
    col: col,
    button: button,
    alt: alt || this.alt,
    shift: shift || this.shift,
  );

  @override
  String toString() =>
      'TermEvent(${kind.name}'
      '${alt ? ', alt' : ''}'
      '${shift ? ', shift' : ''}'
      '${char.isEmpty ? '' : ', char=$char'}'
      '${row == 0 && col == 0 ? '' : ', row=$row, col=$col'})';
}

enum _ParseState {
  ground,
  escape,
  escapeEscape,
  csi,
  ss3,
  utf8,
  x10Mouse,
  paste,
}

class TermEventParser {
  _ParseState _state = _ParseState.ground;
  final List<int> _csiBytes = <int>[];
  final List<int> _utf8Bytes = <int>[];
  final List<int> _x10Bytes = <int>[];
  int _utf8Expected = 0;

  final List<int> _pasteBytes = <int>[];
  int _pasteSilence = 0;
  static const List<int> _pasteEnd = <int>[27, 91, 50, 48, 49, 126];
  static const int _pasteLimit = 256 * 1024;

  /// An ESC prefix marked the sequence in progress as an Alt chord.
  bool _alt = false;

  bool get hasPartial => _state != _ParseState.ground;

  /// Feeds one byte; returns zero or more completed events.
  List<TermEvent> add(int byte) {
    switch (_state) {
      case _ParseState.ground:
        return _ground(byte);
      case _ParseState.escape:
        return _afterEscape(byte);
      case _ParseState.escapeEscape:
        return _afterEscapeEscape(byte);
      case _ParseState.csi:
        return _inCsi(byte);
      case _ParseState.ss3:
        _state = _ParseState.ground;
        return <TermEvent>[_finish(_ss3Key(byte))];
      case _ParseState.utf8:
        return _inUtf8(byte);
      case _ParseState.x10Mouse:
        return _inX10(byte);
      case _ParseState.paste:
        return _inPaste(byte);
    }
  }

  /// Resolves a pending partial sequence after a read timeout.
  TermEvent? timeout() {
    final _ParseState state = _state;
    // A large paste can pause between chunks; give up on one that never ends.
    if (state == _ParseState.paste && ++_pasteSilence < 20) return null;
    _state = _ParseState.ground;
    if (state == _ParseState.paste) return _pasted();
    _csiBytes.clear();
    _utf8Bytes.clear();
    _x10Bytes.clear();
    _utf8Expected = 0;
    _alt = false;
    if (state == _ParseState.escape || state == _ParseState.escapeEscape) {
      return const TermEvent(TermEventKind.escape);
    }
    if (state == _ParseState.ground) {
      return null;
    }
    return const TermEvent(TermEventKind.unknown);
  }

  List<TermEvent> _ground(int byte) {
    if (byte == 0x1B) {
      _state = _ParseState.escape;
      return const <TermEvent>[];
    }
    if (byte == 0x0D || byte == 0x0A) {
      return const <TermEvent>[TermEvent(TermEventKind.enter)];
    }
    if (byte == 0x09) {
      return const <TermEvent>[TermEvent(TermEventKind.tab)];
    }
    if (byte == 0x7F || byte == 0x08) {
      return const <TermEvent>[TermEvent(TermEventKind.backspace)];
    }
    if (byte == 0x0b) return const [TermEvent(TermEventKind.ctrlK)];
    if (byte == 0x03) {
      return const <TermEvent>[TermEvent(TermEventKind.ctrlC)];
    }
    if (byte > 0 && byte < 0x1B) {
      return <TermEvent>[
        TermEvent(
          TermEventKind.control,
          char: String.fromCharCode(byte + 0x60),
        ),
      ];
    }
    if (byte >= 0x20 && byte < 0x7F) {
      return <TermEvent>[
        TermEvent(TermEventKind.char, char: String.fromCharCode(byte)),
      ];
    }
    if (byte >= 0xC0) {
      _utf8Bytes
        ..clear()
        ..add(byte);
      _utf8Expected = byte >= 0xF0
          ? 4
          : byte >= 0xE0
          ? 3
          : 2;
      _state = _ParseState.utf8;
      return const <TermEvent>[];
    }
    return const <TermEvent>[TermEvent(TermEventKind.unknown)];
  }

  List<TermEvent> _afterEscape(int byte) {
    if (byte == 0x5B) {
      _state = _ParseState.csi;
      _csiBytes.clear();
      return const <TermEvent>[];
    }
    if (byte == 0x4F) {
      _state = _ParseState.ss3;
      return const <TermEvent>[];
    }
    if (byte == 0x1B) {
      // iTerm2 "Esc+" prefixes Alt chords on keys that already start with
      // ESC, so the second ESC may open a sequence of its own.
      _state = _ParseState.escapeEscape;
      return const <TermEvent>[];
    }
    _state = _ParseState.ground;
    final TermEvent? chord = _altChord(byte);
    if (chord != null) {
      return <TermEvent>[chord];
    }
    return <TermEvent>[const TermEvent(TermEventKind.escape), ..._ground(byte)];
  }

  List<TermEvent> _afterEscapeEscape(int byte) {
    if (byte == 0x5B || byte == 0x4F) {
      _alt = true;
      return _afterEscape(byte);
    }
    if (byte == 0x1B) {
      return const <TermEvent>[TermEvent(TermEventKind.escape)];
    }
    // A real Escape press; the second ESC pairs with [byte] on its own.
    _state = _ParseState.escape;
    return <TermEvent>[
      const TermEvent(TermEventKind.escape),
      ..._afterEscape(byte),
    ];
  }

  /// The Alt (Option as Meta) word keys terminals send as ESC then [byte],
  /// or null. Any other byte after ESC is an Escape press typed ahead of that
  /// key, so both must reach the screen.
  static TermEvent? _altChord(int byte) {
    switch (byte) {
      case 0x62: // b
        return const TermEvent(TermEventKind.arrowLeft, alt: true);
      case 0x66: // f
        return const TermEvent(TermEventKind.arrowRight, alt: true);
      case 0x7F:
      case 0x08:
        return const TermEvent(TermEventKind.backspace, alt: true);
    }
    return null;
  }

  TermEvent _finish(TermEvent event) {
    final bool alt = _alt;
    _alt = false;
    return alt ? event._with(alt: true) : event;
  }

  List<TermEvent> _inPaste(int byte) {
    _pasteSilence = 0;
    // Over the limit only the end marker still matters.
    if (_pasteBytes.length >= _pasteLimit) {
      _pasteBytes.removeAt(_pasteBytes.length - _pasteEnd.length);
    }
    _pasteBytes.add(byte);
    final int start = _pasteBytes.length - _pasteEnd.length;
    if (byte != _pasteEnd.last || start < 0) return const <TermEvent>[];
    for (int index = 0; index < _pasteEnd.length; index++) {
      if (_pasteBytes[start + index] != _pasteEnd[index]) {
        return const <TermEvent>[];
      }
    }
    _pasteBytes.length = start;
    _state = _ParseState.ground;
    return <TermEvent>[_pasted()];
  }

  TermEvent _pasted() {
    final String text = utf8
        .decode(_pasteBytes, allowMalformed: true)
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n');
    _pasteBytes.clear();
    _pasteSilence = 0;
    return TermEvent(TermEventKind.paste, char: text);
  }

  List<TermEvent> _inCsi(int byte) {
    if (byte == 0x4D && _csiBytes.isEmpty) {
      // ESC [ M with no parameters: legacy X10 mouse report; three
      // offset-encoded payload bytes (button, column, row) follow.
      _state = _ParseState.x10Mouse;
      _x10Bytes.clear();
      _alt = false;
      return const <TermEvent>[];
    }
    if (byte >= 0x40 && byte <= 0x7E) {
      _state = _ParseState.ground;
      final String params = String.fromCharCodes(_csiBytes);
      _csiBytes.clear();
      if (byte == 0x7E && params == '200') {
        _alt = false;
        _state = _ParseState.paste;
        return const <TermEvent>[];
      }
      return <TermEvent>[_finish(_csiEvent(params, byte))];
    }
    _csiBytes.add(byte);
    if (_csiBytes.length > 32) {
      _state = _ParseState.ground;
      _csiBytes.clear();
      _alt = false;
      return const <TermEvent>[TermEvent(TermEventKind.unknown)];
    }
    return const <TermEvent>[];
  }

  List<TermEvent> _inUtf8(int byte) {
    if (byte < 0x80 || byte >= 0xC0) {
      // Malformed continuation; reprocess this byte from ground state.
      _state = _ParseState.ground;
      _utf8Bytes.clear();
      _utf8Expected = 0;
      return _ground(byte);
    }
    _utf8Bytes.add(byte);
    if (_utf8Bytes.length < _utf8Expected) {
      return const <TermEvent>[];
    }
    _state = _ParseState.ground;
    final List<int> bytes = List<int>.from(_utf8Bytes);
    _utf8Bytes.clear();
    _utf8Expected = 0;
    try {
      final String decoded = String.fromCharCodes(_decodeUtf8(bytes));
      return <TermEvent>[TermEvent(TermEventKind.char, char: decoded)];
    } catch (_) {
      return const <TermEvent>[TermEvent(TermEventKind.unknown)];
    }
  }

  List<int> _decodeUtf8(List<int> bytes) {
    int value = bytes.first;
    value &= bytes.length == 2
        ? 0x1F
        : bytes.length == 3
        ? 0x0F
        : 0x07;
    for (int i = 1; i < bytes.length; i++) {
      value = (value << 6) | (bytes[i] & 0x3F);
    }
    return <int>[value];
  }

  TermEvent _ss3Key(int byte) {
    switch (String.fromCharCode(byte)) {
      case 'A':
        return const TermEvent(TermEventKind.arrowUp);
      case 'B':
        return const TermEvent(TermEventKind.arrowDown);
      case 'C':
        return const TermEvent(TermEventKind.arrowRight);
      case 'D':
        return const TermEvent(TermEventKind.arrowLeft);
      case 'H':
        return const TermEvent(TermEventKind.home);
      case 'F':
        return const TermEvent(TermEventKind.end);
    }
    return const TermEvent(TermEventKind.unknown);
  }

  TermEvent _csiEvent(String params, int finalByte) {
    final String terminator = String.fromCharCode(finalByte);

    if (params.startsWith('<') && (terminator == 'M' || terminator == 'm')) {
      return _sgrMouse(params.substring(1), pressed: terminator == 'M');
    }

    if (terminator == 'R') {
      final List<int> values = _intParams(params);
      if (values.length >= 2) {
        return TermEvent(
          TermEventKind.cursorReport,
          row: values[0],
          col: values[1],
        );
      }
      return const TermEvent(TermEventKind.unknown);
    }

    final int modifiers = _modifiers(params);
    return _csiKey(params, terminator)._with(
      // Alt and Meta.
      alt: modifiers & 0x0A != 0,
      shift: modifiers & 0x01 != 0,
    );
  }

  /// xterm reports modifiers as a second parameter, `1 + bits` with Shift as
  /// bit 1, Alt as bit 2 and Meta as bit 8: `ESC [1;3D` is Alt+Left.
  int _modifiers(String params) {
    if (!params.contains(';')) return 0;
    final List<int> values = _intParams(params);
    return values.length < 2 || values[1] < 1 ? 0 : values[1] - 1;
  }

  TermEvent _csiKey(String params, String terminator) {
    switch (terminator) {
      case 'A':
        return const TermEvent(TermEventKind.arrowUp);
      case 'B':
        return const TermEvent(TermEventKind.arrowDown);
      case 'C':
        return const TermEvent(TermEventKind.arrowRight);
      case 'D':
        return const TermEvent(TermEventKind.arrowLeft);
      case 'H':
        return const TermEvent(TermEventKind.home);
      case 'F':
        return const TermEvent(TermEventKind.end);
      case 'Z':
        return const TermEvent(TermEventKind.tab, shift: true);
      case '~':
        final List<int> values = _intParams(params);
        final int code = values.isEmpty ? -1 : values.first;
        switch (code) {
          case 1:
          case 7:
            return const TermEvent(TermEventKind.home);
          case 3:
            return const TermEvent(TermEventKind.delete);
          case 4:
          case 8:
            return const TermEvent(TermEventKind.end);
          case 5:
            return const TermEvent(TermEventKind.pageUp);
          case 6:
            return const TermEvent(TermEventKind.pageDown);
        }
        return const TermEvent(TermEventKind.unknown);
    }
    return const TermEvent(TermEventKind.unknown);
  }

  List<TermEvent> _inX10(int byte) {
    _x10Bytes.add(byte);
    if (_x10Bytes.length < 3) {
      return const <TermEvent>[];
    }
    _state = _ParseState.ground;
    final int cb = _x10Bytes[0] - 32;
    final int col = _x10Bytes[1] - 32;
    final int row = _x10Bytes[2] - 32;
    _x10Bytes.clear();
    return <TermEvent>[_x10Event(cb, col, row)];
  }

  TermEvent _x10Event(int raw, int col, int row) {
    final int cb = raw & ~_mouseModifierBits;
    if (cb < 0 || cb >= 128) {
      return const TermEvent(TermEventKind.unknown);
    }
    if ((cb & 64) != 0) {
      return _wheel(cb, row, col);
    }
    if ((cb & 32) != 0) {
      // Motion/drag tracking; menus do not use it.
      return const TermEvent(TermEventKind.unknown);
    }
    // X10 reports button 3 for any release.
    if ((cb & 0x03) == 3) {
      return TermEvent(TermEventKind.mouseUp, row: row, col: col);
    }
    return TermEvent(
      TermEventKind.mouseDown,
      row: row,
      col: col,
      button: cb & 0x03,
    );
  }

  TermEvent _sgrMouse(String params, {required bool pressed}) {
    final List<int> values = _intParams(params);
    if (values.length < 3) {
      return const TermEvent(TermEventKind.unknown);
    }
    final int code = values[0] & ~_mouseModifierBits;
    final int col = values[1];
    final int row = values[2];

    if (code < 0 || code >= 128) {
      // Buttons 8 and up: back, forward, and other extras.
      return const TermEvent(TermEventKind.unknown);
    }
    if ((code & 64) != 0) {
      if (!pressed) {
        return const TermEvent(TermEventKind.unknown);
      }
      return _wheel(code, row, col);
    }
    if ((code & 32) != 0) {
      return TermEvent(
        TermEventKind.mouseMove,
        row: row,
        col: col,
        button: code & 0x03,
      );
    }
    return TermEvent(
      pressed ? TermEventKind.mouseDown : TermEventKind.mouseUp,
      row: row,
      col: col,
      button: code & 0x03,
    );
  }

  /// Shift, Meta, and Ctrl bits of a mouse button code.
  static const int _mouseModifierBits = 0x1C;

  /// Vertical wheel only: codes 66 and 67 are horizontal scrolling.
  TermEvent _wheel(int code, int row, int col) {
    switch (code & 0x03) {
      case 0:
        return TermEvent(TermEventKind.wheelUp, row: row, col: col);
      case 1:
        return TermEvent(TermEventKind.wheelDown, row: row, col: col);
    }
    return const TermEvent(TermEventKind.unknown);
  }

  List<int> _intParams(String params) {
    return params
        .split(';')
        .map((String part) => int.tryParse(part.trim()) ?? -1)
        .toList(growable: false);
  }
}
