import 'package:multiplexor/cli/global_options.dart';
import 'package:test/test.dart';

void main() {
  test('global options are taken out wherever they stand', () {
    final GlobalOptions options = GlobalOptions.parse(<String>[
      '--root',
      '/srv/mx',
      'runtime',
      'start',
      '--machine=pc',
      'lobby',
      '--consumer',
      'fabric',
      '-v',
      '--no-console',
    ]);
    expect(options.args, <String>['runtime', 'start', 'lobby', '--no-console']);
    expect(options.root, '/srv/mx');
    expect(options.machine, 'pc');
    expect(options.consumer, 'fabric');
    expect(options.verbose, isTrue);
  });

  test('a destination keeps its own machine', () {
    final GlobalOptions options = GlobalOptions.parse(<String>[
      '--machine',
      'pc',
      'projects',
      'destination',
      'lobby',
      '--instance',
      'lobby',
      '--machine',
      'ohio',
    ]);
    expect(options.machine, 'pc');
    expect(options.args.skip(4), <String>['lobby', '--machine', 'ohio']);
    expect(
      GlobalOptions.parse(<String>[
        'projects',
        'destination',
        'lobby',
        '--machine=ohio',
      ]).args.last,
      '--machine=ohio',
    );
  });

  test('a missing value is an error', () {
    expect(
      () => GlobalOptions.parse(<String>['--machine', '--root', '/srv']),
      throwsFormatException,
    );
    expect(
      () => GlobalOptions.parse(<String>['list', '--consumer']),
      throwsFormatException,
    );
  });
}
