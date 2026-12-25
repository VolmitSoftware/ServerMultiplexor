import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Starts a program that outlives this one and returns its process ID.
Future<int> startDetached(
  String executable,
  List<String> arguments, {
  required String workingDirectory,
  Map<String, String>? environment,
}) async {
  if (Platform.isWindows && Platform.environment.containsKey('SSH_CLIENT')) {
    return _startOutsideSession(
      windowsCommandLine(<String>[executable, ...arguments]),
      workingDirectory,
    );
  }
  final Process process = await Process.start(
    executable,
    arguments,
    workingDirectory: workingDirectory,
    environment: environment,
    includeParentEnvironment: environment == null,
    mode: ProcessStartMode.detached,
  );
  return process.pid;
}

/// Windows ends every process of an SSH session with it, so another service
/// has to start the program. It gets the user's environment, not this one.
Future<int> _startOutsideSession(String command, String directory) async {
  final ProcessResult result = await Process.run('powershell.exe', <String>[
    '-NoProfile',
    '-NonInteractive',
    '-EncodedCommand',
    encodePowerShell(windowsLaunchScript(command, directory)),
  ]);
  final int? pid = int.tryParse('${result.stdout}'.trim());
  if (result.exitCode == 0 && pid != null) return pid;
  throw ProcessException(command, const <String>[], 'Could not start it');
}

String windowsLaunchScript(String command, String directory) {
  String quoted(String text) => "'${text.replaceAll("'", "''")}'";
  return '''
\$ProgressPreference = 'SilentlyContinue'
\$startup = New-CimInstance -ClassName Win32_ProcessStartup -ClientOnly -Property @{ CreateFlags = [uint32]8; ShowWindow = [uint16]0 }
\$started = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = ${quoted(command)}; CurrentDirectory = ${quoted(directory)}; ProcessStartupInformation = \$startup }
if (\$started.ReturnValue -ne 0) { exit 1 }
\$started.ProcessId
''';
}

/// [words] the way Windows programs split their command line again.
String windowsCommandLine(List<String> words) => words
    .map((String word) {
      if (word.isNotEmpty && !RegExp(r'[\s"]').hasMatch(word)) return word;
      final String escaped = word
          .replaceAllMapped(
            RegExp(r'(\\*)"'),
            (Match match) => '${match[1]}${match[1]}\\"',
          )
          .replaceAllMapped(
            RegExp(r'(\\+)$'),
            (Match match) => '${match[1]}${match[1]}',
          );
      return '"$escaped"';
    })
    .join(' ');

/// [script] for `-EncodedCommand`, which no shell on the way can change.
String encodePowerShell(String script) {
  final ByteData bytes = ByteData(script.length * 2);
  for (int index = 0; index < script.length; index++) {
    bytes.setUint16(index * 2, script.codeUnitAt(index), Endian.little);
  }
  return base64Encode(bytes.buffer.asUint8List());
}
