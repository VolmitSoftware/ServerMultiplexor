import 'dart:convert';
import 'dart:io';

/// Puts text on the system clipboard.
class Clipboard {
  Clipboard({this.start = Process.start, String? platform})
    : _platform = platform ?? Platform.operatingSystem;

  final Future<Process> Function(String executable, List<String> arguments)
  start;
  final String _platform;

  List<List<String>> get _tools => switch (_platform) {
    'macos' => const <List<String>>[
      <String>['pbcopy'],
    ],
    'windows' => const <List<String>>[
      <String>['clip'],
    ],
    _ => const <List<String>>[
      <String>['wl-copy'],
      <String>['xclip', '-selection', 'clipboard'],
      <String>['xsel', '--clipboard', '--input'],
    ],
  };

  /// Copies [text] and returns null, or returns the sequence that asks the
  /// terminal itself to copy when no clipboard tool runs here, as over SSH.
  Future<String?> copy(String text) async {
    for (final List<String> tool in _tools) {
      try {
        final Process process = await start(tool.first, tool.sublist(1));
        process.stdin.add(utf8.encode(text));
        await process.stdin.close();
        if (await process.exitCode == 0) return null;
      } on ProcessException {
        continue;
      } on IOException {
        continue;
      }
    }
    return '\x1b]52;c;${base64.encode(utf8.encode(text))}\x07';
  }
}
