import 'package:archive/archive.dart';

const Set<String> _paperConsoleServerTypes = <String>{
  'paper',
  'purpur',
  'folia',
  'canvas',
  'leaf',
};

/// Whether [serverType] provides Paper's JLine-backed terminal appender.
///
/// Keeping that appender active is what lets the server itself complete its
/// real Brigadier/plugin command tree and current player names.
bool usesPaperTerminalConsole(String serverType) =>
    _paperConsoleServerTypes.contains(serverType.trim().toLowerCase());

// Paperclip bundles the Log4j plugin before the first launch. Check the
// actual jar since forks can adopt Pearl at different builds, and extracted
// libraries can remain on disk after a downgrade.
bool _bundlesPearl(String jarPath) {
  InputFileStream? input;
  try {
    input = InputFileStream(jarPath);
    final directory = ZipDirectory()..read(input);
    return directory.fileHeaders.any(
      (entry) =>
          entry.filename.startsWith(
            'META-INF/libraries/io/papermc/pearl/pearl-console-log4j/',
          ) &&
          entry.filename.endsWith('.jar'),
    );
  } catch (_) {
    // Unrecognized launchers retain the legacy Paper configuration.
    return false;
  } finally {
    input?.closeSync();
  }
}

/// Retain the server's terminal appender for interactive input and completion.
String buildMinimalLog4jConfig(String serverType, {String? jarPath}) {
  final paper = usesPaperTerminalConsole(serverType);
  final pearl = paper && jarPath != null && _bundlesPearl(jarPath);
  final appender = pearl
      ? 'PearlConsole'
      : paper
      ? 'TerminalConsole'
      : 'Console';
  final target = paper ? '' : ' target="SYSTEM_OUT"';
  final shutdownHook = pearl ? ' shutdownHook="disable"' : '';
  return '''
<?xml version="1.0" encoding="UTF-8"?>
<Configuration status="WARN" monitorInterval="30"$shutdownHook>
    <Appenders>
        <$appender name="MinimalConsole"$target>
            <PatternLayout>
                <Pattern>%msg%n%xEx</Pattern>
            </PatternLayout>
        </$appender>
        <RollingRandomAccessFile name="File"
                                 fileName="logs/latest.log"
                                 filePattern="logs/%d{yyyy-MM-dd}-%i.log.gz">
            <PatternLayout>
                <Pattern>[%d{HH:mm:ss}] [%t/%level]: [%logger] %msg%n</Pattern>
            </PatternLayout>
            <Policies>
                <TimeBasedTriggeringPolicy />
                <OnStartupTriggeringPolicy />
            </Policies>
        </RollingRandomAccessFile>
    </Appenders>
    <Loggers>
        <Root level="info">
            <RegexFilter regex="(?s).*RCON Client.*" useRawMsg="false" onMatch="DENY" onMismatch="NEUTRAL"/>
            <AppenderRef ref="MinimalConsole"/>
            <AppenderRef ref="File"/>
        </Root>
    </Loggers>
</Configuration>
''';
}
