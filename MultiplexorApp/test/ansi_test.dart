import 'package:multiplexor/utils/terminal/ansi.dart';
import 'package:test/test.dart';

void main() {
  group('Ansi.fg256', () {
    test('renders a 256-color foreground escape sequence', () {
      expect(Ansi.fg256(45), '\x1B[38;5;45m');
    });

    test('renders index 0', () {
      expect(Ansi.fg256(0), '\x1B[38;5;0m');
    });
  });

  group('Ansi.fgRgb', () {
    test('renders a truecolor foreground escape sequence', () {
      expect(Ansi.fgRgb(47, 182, 170), '\x1B[38;2;47;182;170m');
    });

    test('renders black', () {
      expect(Ansi.fgRgb(0, 0, 0), '\x1B[38;2;0;0;0m');
    });
  });

  group('Ansi.strip', () {
    test('removes 256-color foreground codes', () {
      expect(Ansi.strip('${Ansi.fg256(45)}hi${Ansi.reset}'), 'hi');
    });

    test('removes truecolor foreground codes', () {
      expect(Ansi.strip('${Ansi.fgRgb(1, 2, 3)}hi${Ansi.reset}'), 'hi');
    });
  });

  group('Ansi.visibleLength', () {
    test('counts only visible characters around a truecolor code', () {
      expect(Ansi.visibleLength('${Ansi.fgRgb(1, 2, 3)}ab${Ansi.reset}'), 2);
    });

    test('counts only visible characters around a 256-color code', () {
      expect(Ansi.visibleLength('${Ansi.fg256(45)}ab${Ansi.reset}'), 2);
    });
  });

  group('Ansi.clipVisible', () {
    test('returns short plain text unchanged', () {
      expect(Ansi.clipVisible('hello', 10), 'hello');
    });

    test('clips plain text to the visible width', () {
      expect(Ansi.clipVisible('hello world', 5), 'hello');
    });

    test('returns styled text unchanged when it fits', () {
      final String styled = Ansi.style('hi', Ansi.cyan);
      expect(Ansi.clipVisible(styled, 10), styled);
    });

    test('clips styled text by visible columns, not raw length', () {
      final String styled = Ansi.style('hello world', Ansi.cyan);
      final String clipped = Ansi.clipVisible(styled, 5);
      expect(Ansi.strip(clipped), 'hello');
    });

    test('preserves escape sequences before the clip point', () {
      final String text = '${Ansi.cyan}ab${Ansi.reset}cdef';
      final String clipped = Ansi.clipVisible(text, 3);
      expect(clipped.contains(Ansi.cyan), isTrue);
      expect(Ansi.strip(clipped), 'abc');
    });

    test('terminates clipped styled text with a reset', () {
      final String styled = Ansi.style('hello world', Ansi.cyan);
      final String clipped = Ansi.clipVisible(styled, 5);
      expect(clipped.endsWith(Ansi.reset), isTrue);
    });

    test('does not append a duplicate reset when nothing was clipped', () {
      expect(Ansi.clipVisible('plain', 10), 'plain');
    });

    test('handles zero width', () {
      expect(Ansi.strip(Ansi.clipVisible('hello', 0)), '');
    });

    test('exact-width text is unchanged', () {
      expect(Ansi.clipVisible('12345', 5), '12345');
    });
  });

  group('Ansi.visibleLength columns', () {
    test('counts East Asian wide characters as two columns', () {
      expect(Ansi.visibleLength('玩家加入了游戏'), 14);
      expect(Ansi.visibleLength('${Ansi.cyan}服务器${Ansi.reset} ok'), 9);
      expect(Ansi.visibleLength('ｆｕｌｌ'), 8);
      expect(Ansi.visibleLength('한국어'), 6);
    });

    test('counts combining marks as zero columns', () {
      expect(Ansi.visibleLength('Jose\u0301'), 4);
      expect(Ansi.visibleLength('a\u20DD'), 1);
    });

    test(
      'counts zero-width joiners, spaces and variation selectors as zero',
      () {
        expect(Ansi.visibleLength('a\u200Bb'), 2);
        expect(Ansi.visibleLength('a\u200Db'), 2);
        expect(Ansi.visibleLength('\u2764\uFE0E'), 1);
        expect(Ansi.visibleLength('\uFEFFx'), 1);
      },
    );

    test('draws a narrow base with VS16 as a two-column emoji', () {
      expect(Ansi.visibleLength('\u2764\uFE0F'), 2);
      expect(Ansi.visibleLength('\u26A0\uFE0F'), 2);
      expect(Ansi.visibleLength('\u2714\uFE0F'), 2);
      expect(Ansi.visibleLength('a\u2764\uFE0Fb'), 4);
      expect(Ansi.visibleLength('1\uFE0F\u20E3'), 2);
      expect(Ansi.visibleLength('\u{1F170}\uFE0F'), 2);
    });

    test('leaves the base alone without VS16 or with VS15', () {
      expect(Ansi.visibleLength('\u2764'), 1);
      expect(Ansi.visibleLength('\u26A0'), 1);
      expect(Ansi.visibleLength('\u2764\uFE0E'), 1);
      expect(Ansi.visibleLength('\u26A0\uFE0E'), 1);
      expect(Ansi.visibleLength('\u2714\uFE0E'), 1);
    });

    test('VS16 adds nothing to a wide base or on its own', () {
      expect(Ansi.visibleLength('\u2614\uFE0F'), 2);
      expect(Ansi.visibleLength('\u{1F600}\uFE0F'), 2);
      expect(Ansi.visibleLength('\uFE0F'), 0);
      expect(Ansi.visibleLength('e\u0301\uFE0F'), 1);
    });

    test('counts an astral emoji once, as two columns', () {
      expect(Ansi.visibleLength('\u{1F600}'), 2);
      expect(Ansi.visibleLength('go \u{1F680}!'), 6);
      expect(Ansi.visibleLength('\u{20000}'), 2);
    });

    test('keeps the app glyphs one column wide', () {
      expect(Ansi.visibleLength('┌─▸✓●◆◴⠋▁█…·–'), 13);
    });

    test('counts ascii and stray escapes as before', () {
      expect(Ansi.visibleLength('plain text'), 10);
      expect(Ansi.visibleLength('\x1B]x'), 3);
      expect(Ansi.visibleLength('\x1B[1;38;5;45mhi\x1B[0m'), 2);
    });
  });

  group('Ansi.clipVisible columns', () {
    test('clips wide characters by columns', () {
      expect(Ansi.clipVisible('玩家加入了游戏', 6), '玩家加');
    });

    test('pads with a space instead of splitting a wide character', () {
      final String clipped = Ansi.clipVisible('玩家加入了游戏', 5);
      expect(clipped, '玩家 ');
      expect(Ansi.visibleLength(clipped), 5);
    });

    test('never splits a surrogate pair', () {
      final String clipped = Ansi.clipVisible('a\u{1F600}b', 2);
      expect(clipped, 'a ');
      expect(Ansi.clipVisible('a\u{1F600}b', 3), 'a\u{1F600}');
    });

    test('keeps a VS16 emoji whole or pads in its place', () {
      expect(Ansi.clipVisible('a\u2764\uFE0Fb', 3), 'a\u2764\uFE0F');
      final String clipped = Ansi.clipVisible('a\u2764\uFE0Fb', 2);
      expect(clipped, 'a ');
      expect(Ansi.visibleLength(clipped), 2);
    });

    test('keeps combining marks that belong to the last kept character', () {
      expect(Ansi.clipVisible('Jose\u0301 Luis', 4), 'Jose\u0301');
    });

    test('returns text that already fits untouched', () {
      expect(Ansi.clipVisible('Jose\u0301', 4), 'Jose\u0301');
    });
  });

  group('Ansi.padVisible columns', () {
    test('pads wide text by the columns it occupies', () {
      expect(Ansi.padVisible('玩家', 6), '玩家  ');
    });
  });

  group('Ansi.eraseWrapped', () {
    test('erases a line that fits with a single erase', () {
      expect(Ansi.eraseWrapped(10, 80), '\r${Ansi.eraseLine}');
    });

    test('treats a line that exactly fills the row as one row', () {
      expect(Ansi.eraseWrapped(80, 80), '\r${Ansi.eraseLine}');
    });

    test('climbs back over every row a long line wrapped onto', () {
      expect(
        Ansi.eraseWrapped(81, 40),
        '\r${Ansi.eraseLine}'
        '\x1B[1A${Ansi.eraseLine}'
        '\x1B[1A${Ansi.eraseLine}',
      );
    });
  });

  group('Ansi.skipVisible', () {
    test('drops columns and keeps the style they were painted in', () {
      const String text = '\x1B[31mab\x1B[0m\x1B[32mcdef\x1B[0mg';
      final String rest = Ansi.skipVisible(text, 3);
      expect(Ansi.strip(rest), 'defg');
      expect(rest, startsWith('\x1B[32md'));
      expect(rest, isNot(contains('\x1B[31m')));
    });

    test('blanks the uncovered half of a wide character', () {
      expect(Ansi.skipVisible('\u4E2Dab', 1), ' ab');
    });

    test('is empty past the end', () {
      expect(Ansi.strip(Ansi.skipVisible('abc', 5)), isEmpty);
    });
  });

  group('Ansi.ellipsize', () {
    test('leaves text that fits alone', () {
      expect(Ansi.ellipsize('short', 10, '…'), 'short');
      expect(Ansi.ellipsize('exactly10!', 10, '…'), 'exactly10!');
    });

    test('ends cut text with the marker inside the width', () {
      expect(Ansi.ellipsize('abcdefghijkl', 6, '…'), 'abcde…');
      expect(Ansi.visibleLength(Ansi.ellipsize('玩家加入了游戏', 6, '…')), 6);
    });

    test('degrades to a plain clip when there is no room for the marker', () {
      expect(Ansi.ellipsize('abc', 1, '…'), 'a');
      expect(Ansi.ellipsize('abc', 0, '…'), '');
    });
  });
}
