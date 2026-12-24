import 'package:multiplexor/services/monitor/console_text.dart';
import 'package:multiplexor/utils/terminal/ansi.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/test.dart';

void main() {
  test('a redrawn prompt before the line is erased', () {
    expect(consoleText('> \r\x1b[KSaved the game\r'), 'Saved the game');
    expect(consoleText('> say h\rDone'), 'Done');
    expect(consoleText('plain\r'), 'plain');
  });

  test('server colors survive and end reset', () {
    final String text = consoleText(
      '\x1b[38;2;85;85;85m[\x1b[38;2;85;255;85mIris\x1b[38;2;85;85;85m]\x1b[0m ok',
    );
    expect(Ansi.strip(text), '[Iris] ok');
    expect(text, contains('\x1b[38;2;85;255;85mIris'));
    expect(text, endsWith('ok'));
    expect(consoleText('\x1b[31mred'), endsWith('red\x1b[0m'));
  });

  test('backgrounds, cursor moves, titles and controls are dropped', () {
    expect(
      consoleText(
        '\x1b]0;title\x07\x1b[2;5Ha\x1b[41mb\x1b[?25l\u202ec\x00\x1b[7md',
      ),
      'abcd',
    );
    expect(consoleText('\tat a.B.c(B.java:1)'), '    at a.B.c(B.java:1)');
  });

  test('a command typed at the prompt reads as it looked in the end', () {
    // A capture of JLine coloring words while `whitelist add Ann` is typed.
    const String typed =
        '> \x1b[?2026lw\b\x1b[31mwh\x1b[0m\x1b[K\x1b[31mi\x1b[0m'
        '\x1b[31mt\x1b[0m\x1b[4Dwhitelist\x1b[K\x1b[31m \x1b[0m'
        '\x1b[31ma\x1b[0m\x1b[31md\x1b[0m\b\b\b add\x1b[K\x1b[31m \x1b[0m'
        '\b \x1b[36mA\x1b[0m\x1b[K\x1b[36mn\x1b[0m\x1b[36mn\x1b[0m\r\r';
    final String text = consoleText(typed);
    expect(Ansi.strip(text), '> whitelist add Ann');
    expect(text, startsWith('> whitelist add \x1b['));
    expect(consoleText('> sya\b\b\x1b[Kay hi'), '> say hi');
    expect(consoleText('> sayt hi\x1b[4D\x1b[P\x1b[3C!'), '> say hi!');
    expect(consoleText('> sy hi\x1b[4D\x1b[@a'), '> say hi');
    expect(consoleText('> give 木\x1b[2D石'), '> give 石');
    expect(consoleText('abc\x1b[2Gxy\x1b[9D!'), '!xy');
    expect(consoleText('> old\x1b[2K\rnew\bt'), 'net');
  });

  test('section codes become colors and unknown ones stay text', () {
    final String text = consoleText('§aHi §lthere§r done §z');
    expect(Ansi.strip(text), 'Hi there done §z');
    expect(text, contains('\x1b[38;2;85;255;85mHi '));
  });

  test('dark colors are lifted until they read on the panel', () {
    final RegExpMatch match = RegExp(
      r'38;2;(\d+);(\d+);(\d+)',
    ).firstMatch(consoleText('§1dark blue'))!;
    expect(int.parse(match[3]!), greaterThan(170));
    expect(int.parse(match[1]!), greaterThan(60));
  });

  test('256-color terminals get palette codes and plain ones get none', () {
    expect(
      consoleText('\x1b[38;2;255;0;0mx', depth: ColorDepth.ansi256),
      '\x1b[38;5;196mx\x1b[0m',
    );
    expect(consoleText('\x1b[31mx\x1b[0m', depth: ColorDepth.none), 'x');
  });

  test('a broken sequence at the end of the line is not printed', () {
    expect(consoleText('ok\x1b['), 'ok');
    expect(consoleText('ok\x1b[38;2;1'), 'ok');
    expect(consoleText('ok\x1b]0;half'), 'ok');
  });

  test('a runaway line is cut with a marker', () {
    final String text = consoleText('x' * 20000);
    expect(text.length, lessThan(9000));
    expect(text, endsWith('…'));
  });
}
