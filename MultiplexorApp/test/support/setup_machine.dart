import 'dart:io';

import 'package:multiplexor/services/machines/machine.dart';
import 'package:multiplexor/services/machines/machine_build.dart';
import 'package:multiplexor/services/machines/machine_setup.dart';
import 'package:multiplexor/services/machines/machine_ssh.dart';
import 'package:path/path.dart' as p;

/// Stands in for `ssh`: runs the last argument here, among programs that make
/// this computer look like a new Linux machine without tmux.
const String _ssh = r'''#!/bin/bash
target=; hosts=
here=$(cd "$(dirname "$0")" && pwd)
case "$*" in *ControlPath=none*) ;; *) echo "ssh $*" >> "$here/shared" ;; esac
for word in "$@"; do
  case "$word" in
    UserKnownHostsFile=*) hosts=${word#*=}; hosts=${hosts//\"/} ;;
    StrictHostKeyChecking=accept-new) scan=yes ;;
    *@*) target=$word ;;
  esac
done
if [ -n "$scan" ]; then
  echo "machine $(cut -d' ' -f1,2 "$here/key.pub")" > "$hosts"; exit 255
fi
export FAKE="$here" FAKE_USER="${target%@*}" HOME="$here/home/${target%@*}"
export SHELL="$here/login" PATH="$here/bin:$here/usr" SSH_CONNECTION="1.2.3.4 5 6.7.8.9 2222"
mkdir -p "$HOME"
exec /bin/sh -c "${!#}"
''';

const String _scp = r'''#!/bin/bash
here=$(cd "$(dirname "$0")" && pwd)
case "$*" in *ControlPath=none*) ;; *) echo "scp $*" >> "$here/shared" ;; esac
words=("$@"); to=${words[$#-1]}
cp "${words[$#-2]}" "${to#*:}"
[ -e "$here/damage" ] && echo x >> "${to#*:}"
exit 0
''';

const Map<String, String> _programs = <String, String>{
  'uname': r'[ "$1" = -s ] && echo Linux || cat "$FAKE/arch"',
  'id':
      r'case "$1" in -u) [ "$FAKE_USER" = root ] && echo 0 || echo 1000 ;; *) test -d "$FAKE/home/$1" ;; esac',
  'hostname': r'cat "$FAKE/addresses"',
  'systemctl': 'echo inactive',
  'ls': r'test ! -e "$FAKE/musl"',
  'sudo': r'test -e "$FAKE/sudo" && { shift; exec "$@"; }',
  'env':
      r'while case "$1" in *=*) true ;; *) false ;; esac; do shift; done; exec "$@"',
  'apt-get':
      r'echo "apt-get $*" >> "$FAKE/log"; case "$*" in *install*) printf "#!/bin/sh\n" > "$FAKE/bin/tmux"; chmod +x "$FAKE/bin/tmux" ;; esac',
  'ufw':
      r'case "$*" in status) echo "Status: $(cat "$FAKE/firewall")" ;; "show added") echo "Added user rules:" ;; *) echo "ufw $*" >> "$FAKE/log" ;; esac',
  'useradd':
      r'echo "useradd $*" >> "$FAKE/log"; mkdir -p "$FAKE/home/multiplexor"',
  'getent': r'echo "$2:x:1001:1001::$FAKE/home/$2:/bin/bash"',
  'chown': r'echo "chown $1" >> "$FAKE/log"',
};

/// A machine nobody has prepared yet.
final class NewMachine {
  NewMachine(this.directory) {
    _script('ssh', _ssh);
    _script('scp', _scp);
    Process.runSync('/bin/sh', <String>[
      '-c',
      r'mkdir "$1"; ln -s /usr/bin/* /bin/* "$1"; rm -f "$1/tmux"',
      'sh',
      p.join(directory.path, 'usr'),
    ]);
    _script('login', '#!/bin/sh\nexec /bin/sh -c "\$2"\n');
    for (final MapEntry<String, String> program in _programs.entries) {
      _script(p.join('bin', program.key), '#!/bin/sh\n${program.value}\n');
    }
    write('arch', 'aarch64\n');
    write('addresses', '192.168.1.20\n');
    write('firewall', 'inactive\n');
    write(
      'key.pub',
      'ssh-ed25519 '
          'AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl\n',
    );
    final ProcessResult printed = Process.runSync('ssh-keygen', <String>[
      '-lf',
      p.join(directory.path, 'key.pub'),
    ]);
    fingerprint = '${printed.stdout}'.split(' ')[1];
  }

  final Directory directory;
  late final String fingerprint;

  MachineSsh ssh(File knownHosts) => MachineSsh(
    knownHosts,
    program: p.join(directory.path, 'ssh'),
    copyProgram: p.join(directory.path, 'scp'),
  );

  void write(String name, String text) => File(p.join(directory.path, name))
    ..createSync(recursive: true)
    ..writeAsStringSync(text);

  void _script(String name, String text) {
    write(name, text);
    Process.runSync('chmod', <String>['755', p.join(directory.path, name)]);
  }

  /// Puts a Multiplexor where the setup looks for one.
  void install(String user) => _script(
    p.join('home', user, 'Multiplexor', 'multiplexor'),
    '#!/bin/sh\n',
  );

  /// What was run to change the machine.
  List<String> get log => _lines('log');

  /// Calls that would accept a connection opened by another program.
  List<String> get sharedConnections => _lines('shared');

  List<String> _lines(String name) {
    final File file = File(p.join(directory.path, name));
    return file.existsSync() ? file.readAsLinesSync() : const <String>[];
  }
}

/// Answers a setup and records what it said.
final class RecordedSetup implements MachineSetupView {
  RecordedSetup([this.answers = const <bool>[]]);

  /// For the questions in order; yes to the rest.
  final List<bool> answers;
  final List<String> questions = <String>[];
  final List<String> steps = <String>[];
  final List<String> warnings = <String>[];

  @override
  Future<bool> confirm(String question) async {
    questions.add(question);
    return questions.length > answers.length || answers[questions.length - 1];
  }

  @override
  Future<T> step<T>(String doing, Future<T> Function() work) {
    steps.add(doing);
    return work();
  }

  @override
  void warn(String message) => warnings.add(message);
}

/// Hands out a script instead of compiling for minutes.
class QuickBuild extends MachineBuild {
  const QuickBuild({this.starts = true})
    : super(sourceDirectory: '', release: false);

  final bool starts;

  @override
  Future<File> executable(
    MachineSystem system,
    String architecture,
    Directory output,
  ) async =>
      File(p.join(output.path, 'multiplexor'))
        ..writeAsStringSync('#!/bin/sh\nexit ${starts ? 0 : 1}\n');
}
