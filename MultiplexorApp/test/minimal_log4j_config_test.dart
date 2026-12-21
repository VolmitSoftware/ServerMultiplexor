import 'dart:io';

import 'package:archive/archive.dart';
import 'package:multiplexor/services/minimal_log4j_config.dart';
import 'package:test/test.dart';

void main() {
  group('minimal Log4j console appender', () {
    test('selects Pearl from the launch jar and handles downgrades', () {
      final dir = Directory.systemTemp.createTempSync('multiplexor-log4j-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final jar = File('${dir.path}/server.jar');
      void writeJar(String library) {
        final archive = Archive()
          ..addFile(ArchiveFile('META-INF/libraries/$library', 1, [0]));
        jar.writeAsBytesSync(ZipEncoder().encodeBytes(archive));
      }

      writeJar(
        'io/papermc/pearl/pearl-console-log4j/0.0.2/pearl-console-log4j-0.0.2.jar',
      );
      for (final type in ['paper', 'purpur']) {
        final config = buildMinimalLog4jConfig(type, jarPath: jar.path);
        expect(config, contains('<PearlConsole name="MinimalConsole">'));
        expect(config, contains('</PearlConsole>'));
        expect(config, contains('shutdownHook="disable"'));
        expect(config, isNot(contains('TerminalConsole')));
      }
      expect(
        buildMinimalLog4jConfig('fabric', jarPath: jar.path),
        contains('<Console name="MinimalConsole" target="SYSTEM_OUT">'),
      );

      writeJar(
        'net/minecrell/terminalconsoleappender/1.3.0/terminalconsoleappender-1.3.0.jar',
      );
      expect(
        buildMinimalLog4jConfig('purpur', jarPath: jar.path),
        contains('<TerminalConsole name="MinimalConsole">'),
      );
    });

    test('retains legacy Paper terminal input without a known jar', () {
      for (final String type in <String>[
        'paper',
        'purpur',
        'folia',
        'canvas',
        'leaf',
      ]) {
        final String config = buildMinimalLog4jConfig(type);

        expect(usesPaperTerminalConsole(type), isTrue, reason: type);
        expect(config, contains('<TerminalConsole name="MinimalConsole">'));
        expect(config, isNot(contains('<Console name="MinimalConsole"')));
      }
    });

    test('keeps the portable appender for other server families', () {
      for (final String type in <String>[
        'forge',
        'mohist',
        'fabric',
        'neoforge',
        'custom',
      ]) {
        final String config = buildMinimalLog4jConfig(type);

        expect(usesPaperTerminalConsole(type), isFalse, reason: type);
        expect(
          config,
          contains('<Console name="MinimalConsole" target="SYSTEM_OUT">'),
        );
        expect(config, isNot(contains('<TerminalConsole')));
      }
    });

    test('normalizes source type and retains compact/full log patterns', () {
      final String config = buildMinimalLog4jConfig(' PurPur ');

      expect(usesPaperTerminalConsole(' PurPur '), isTrue);
      expect(config, contains('<Pattern>%msg%n%xEx</Pattern>'));
      expect(config, contains('[%d{HH:mm:ss}] [%t/%level]: [%logger] %msg%n'));
      expect(config, contains('RCON Client'));
    });
  });
}
