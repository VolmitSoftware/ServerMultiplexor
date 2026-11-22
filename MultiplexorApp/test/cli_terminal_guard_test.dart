import 'dart:async';

import 'package:multiplexor/cli/runner.dart';
import 'package:test/test.dart';

void main() {
  group('runWithTerminalGuard', () {
    test(
      'restores the terminal before reporting an unawaited failure',
      () async {
        final List<String> calls = <String>[];
        final Completer<int> exited = Completer<int>();
        runWithTerminalGuard(
          () async {
            unawaited(Future<void>.error(StateError('render loop died')));
            await Completer<void>().future;
          },
          restore: () => calls.add('restore'),
          report: (String message) => calls.add(message),
          exitWith: exited.complete,
        );
        final int code = await exited.future;
        expect(code, isNot(0));
        expect(calls.first, 'restore');
        expect(calls.skip(1).join('\n'), contains('render loop died'));
      },
    );

    test('routes a failure of the body itself the same way', () async {
      final List<String> calls = <String>[];
      final Completer<int> exited = Completer<int>();
      runWithTerminalGuard(
        () async {
          await Future<void>.delayed(Duration.zero);
          throw const FormatException('late');
        },
        restore: () => calls.add('restore'),
        report: calls.add,
        exitWith: exited.complete,
      );
      expect(await exited.future, isNot(0));
      expect(calls.first, 'restore');
    });

    test('still reports and exits when the restore itself fails', () async {
      final List<String> calls = <String>[];
      final Completer<int> exited = Completer<int>();
      runWithTerminalGuard(
        () async => throw StateError('boom'),
        restore: () => throw StateError('no tty'),
        report: calls.add,
        exitWith: exited.complete,
      );
      expect(await exited.future, isNot(0));
      expect(calls.join('\n'), contains('boom'));
    });

    test('leaves a clean run alone', () async {
      bool restored = false;
      final Completer<void> done = Completer<void>();
      runWithTerminalGuard(
        () async => done.complete(),
        restore: () => restored = true,
        report: (_) {},
        exitWith: (_) => fail('exit called'),
      );
      await done.future;
      await Future<void>.delayed(Duration.zero);
      expect(restored, isFalse);
    });
  });
}
