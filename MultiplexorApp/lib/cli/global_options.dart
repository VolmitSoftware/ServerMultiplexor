/// The options every command accepts, and what is left for the command.
final class GlobalOptions {
  const GlobalOptions._({
    required this.args,
    required this.consumer,
    required this.root,
    required this.machine,
    required this.verbose,
  });

  factory GlobalOptions.parse(List<String> arguments) {
    final List<String> args = <String>[];
    final Map<String, String> values = <String, String>{};
    bool verbose = false;
    for (int index = 0; index < arguments.length; index++) {
      final String word = arguments[index];
      if (word == '--verbose' || word == '-v') {
        verbose = true;
        continue;
      }
      final int equals = word.indexOf('=');
      final String name = equals < 0 ? word : word.substring(0, equals);
      if (!_names.contains(name) || _ownedByCommand(name, args)) {
        args.add(word);
      } else if (equals >= 0) {
        values[name] = word.substring(equals + 1);
      } else if (index + 1 < arguments.length &&
          !arguments[index + 1].startsWith('--')) {
        values[name] = arguments[++index];
      } else {
        throw FormatException('Missing value for $name');
      }
    }
    return GlobalOptions._(
      args: args,
      consumer: values['--consumer'],
      root: values['--root'],
      machine: values['--machine'],
      verbose: verbose,
    );
  }

  static const Set<String> _names = <String>{
    '--consumer',
    '--root',
    '--machine',
  };

  /// A destination names the machine it delivers to.
  static bool _ownedByCommand(String option, List<String> command) =>
      option == '--machine' &&
      command.length >= 2 &&
      command[0] == 'projects' &&
      command[1] == 'destination';

  final List<String> args;
  final String? consumer;
  final String? root;

  /// The machine that runs the command, null for this computer.
  final String? machine;
  final bool verbose;
}
