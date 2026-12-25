import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../utils/process_runner.dart';
import 'machine.dart';
import 'machine_build.dart';
import 'machine_connection.dart';
import 'machine_links.dart';
import 'machine_protocol.dart';
import 'machine_server.dart';
import 'machine_shell.dart';
import 'machine_ssh.dart';
import 'machine_store.dart';
import 'machine_tools.dart';

/// How a setup talks to its owner, in the terminal or in the dashboard.
abstract interface class MachineSetupView {
  Future<bool> confirm(String question);

  Future<T> step<T>(String doing, Future<T> Function() work);

  void warn(String message);
}

final class MachineSetupCancelled implements Exception {
  const MachineSetupCancelled();
}

/// The RCON ports of the servers Multiplexor creates: the first thousand game
/// ports plus 10000.
const String _rconPorts = '35565:36564';

/// Adds machines and installs what they need.
final class MachineSetup {
  MachineSetup(this.links, this.view, {MachineBuild? build})
    : build = build ?? MachineBuild.current();

  final MachineLinks links;
  final MachineSetupView view;
  final MachineBuild build;

  MachineStore get _store => links.store;

  /// Prepares the machine at [address] and saves it as [name]. A [hostKey]
  /// fingerprint given up front replaces the question about it.
  Future<Machine> add(
    String name,
    MachineAddress address, {
    String? workspace,
    String? hostKey,
  }) async {
    final List<Machine> known = _store.list();
    final String? problem = Machine.problemWithName(name);
    if (problem != null) throw FormatException(problem);
    if (known.any(
      (Machine it) => it.name.toLowerCase() == name.toLowerCase(),
    )) {
      throw FormatException('A machine named $name already exists.');
    }
    if (!Machine.isValidTarget(address.target)) {
      throw FormatException('Not an SSH target: ${address.target}');
    }
    final String id = Machine.idFor(name, known.map((Machine it) => it.id));
    MachineShell shell = MachineShell(links.ssh, id, address);
    await _trust(shell, hostKey);
    bool saved = false;
    try {
      _Probe probe = await view.step(
        'Looking at $name',
        () => _probe(shell, name, workspace),
      );
      if (probe.system == MachineSystem.linux) {
        await _installTmux(shell, probe, name);
        await _guardRcon(shell, probe, name);
        if (probe.root && !probe.installed) {
          shell = shell.as(await _createUser(shell, name));
          probe = await _probe(shell, name, workspace);
        }
      } else if (probe.system == MachineSystem.macos) {
        await _installTmux(shell, probe, name);
      }
      final Machine machine = Machine(
        id: id,
        name: name,
        target: shell.address.target,
        port: shell.address.port,
        identityFile: shell.address.identityFile,
        system: probe.system,
        architecture: probe.architecture,
        root: probe.workspace,
        executable: probe.system.paths.join(
          probe.workspace,
          probe.system == MachineSystem.windows
              ? 'multiplexor.exe'
              : 'multiplexor',
        ),
      );
      if (!probe.installed || !await _isCurrent(machine)) {
        await _install(shell, machine);
      }
      await _prepare(machine);
      _store.save(machine);
      saved = true;
      return machine;
    } finally {
      if (!saved) {
        await links.forget(id);
        _store.remove(id);
      }
    }
  }

  /// Installs the build this computer runs on [machine], and Java where that
  /// is missing.
  Future<void> update(Machine machine) async {
    if (!await _isCurrent(machine)) {
      await _install(
        MachineShell(links.ssh, machine.id, machine.address),
        machine,
      );
      await links.forget(machine.id);
    }
    await _prepare(machine);
  }

  Future<void> _trust(MachineShell shell, String? expected) async {
    final HostKeys found = await view.step(
      'Reading the host key of ${shell.address.target}',
      shell.readHostKeys,
    );
    if (expected == null) {
      if (!await view.confirm(
        'Trust ${shell.address.target}? ${found.fingerprint}',
      )) {
        throw const MachineSetupCancelled();
      }
    } else if (!found.fingerprint.endsWith(' $expected')) {
      throw StateError(
        '${shell.address.target} has another host key: ${found.fingerprint}',
      );
    }
    _store.trust(shell.id, found.keys);
  }

  Future<_Probe> _probe(
    MachineShell shell,
    String name,
    String? workspace,
  ) async {
    final CapturedResult kernel = await shell.plain('uname -s');
    if (kernel.exitCode == 255) {
      throw StateError(
        MachineSsh.explain(name, kernel.exitCode, kernel.stderr),
      );
    }
    final MachineSystem system = switch (kernel.stdout.trim()) {
      'Linux' => MachineSystem.linux,
      'Darwin' => MachineSystem.macos,
      _ => MachineSystem.windows,
    };
    final CapturedResult result = system == MachineSystem.windows
        ? await shell.powershell(_windowsProbe)
        : await shell.posix(_posixProbe);
    final Map<String, String> facts = <String, String>{};
    final List<String> found = <String>[];
    for (final String line in result.stdout.split('\n')) {
      final RegExpMatch? fact = RegExp(
        r'^mux:(\w+)=(.*?)\s*$',
      ).firstMatch(line);
      if (fact == null) continue;
      fact[1] == 'workspace' ? found.add(fact[2]!) : facts[fact[1]!] = fact[2]!;
    }
    final String? architecture = switch (facts['arch']?.toLowerCase()) {
      'x86_64' || 'amd64' => 'x64',
      'aarch64' || 'arm64' => 'arm64',
      _ => null,
    };
    if (architecture == null) {
      throw StateError(
        '$name has an unsupported processor: ${facts['arch'] ?? 'unknown'}',
      );
    }
    if (facts['libc'] == 'musl') {
      throw StateError(
        '$name runs a system without glibc, such as Alpine. '
        'Multiplexor cannot run there.',
      );
    }
    final String root =
        workspace ?? found.firstOrNull ?? _defaultWorkspace(system, facts);
    if (!system.paths.isAbsolute(root) || !Machine.isSafeRemotePath(root)) {
      throw FormatException('Use a workspace path without spaces: $root');
    }
    return _Probe(
      system: system,
      architecture: architecture,
      root: facts['uid'] == '0',
      sudo: facts['sudo'] == 'yes',
      tools: facts['tools']?.split(' ').toSet() ?? <String>{},
      public: facts['public'] == 'yes',
      workspace: root,
      installed:
          found.contains(root) ||
          workspace != null && await _exists(shell, system, root),
    );
  }

  static Future<bool> _exists(
    MachineShell shell,
    MachineSystem system,
    String root,
  ) async => system == MachineSystem.windows
      ? (await shell.powershell(
          "if (-not (Test-Path '$root\\multiplexor.exe')) { exit 1 }",
        )).success
      : (await shell.posix("test -x '$root/multiplexor'\n")).success;

  static String _defaultWorkspace(
    MachineSystem system,
    Map<String, String> facts,
  ) {
    final String home = system.paths.join(facts['home'] ?? '', 'Multiplexor');
    return system == MachineSystem.windows && !Machine.isSafeRemotePath(home)
        ? system.paths.join(facts['drive'] ?? 'C:\\', 'Multiplexor')
        : home;
  }

  Future<bool> _isCurrent(Machine machine) async {
    final MachineConnection connection = links.separate(machine);
    try {
      await connection.connect();
      return connection.greeting['version'] == links.version &&
          connection.greeting['build'] == multiplexorBuildId;
    } on MachineOffline {
      return false;
    } finally {
      await connection.close();
    }
  }

  Future<void> _install(MachineShell shell, Machine machine) async {
    final Directory temporary = await Directory.systemTemp.createTemp(
      'multiplexor-machine-',
    );
    final bool windows = machine.system == MachineSystem.windows;
    final String pending = windows
        ? '${machine.root}\\multiplexor-new.exe'
        : '${machine.root}/multiplexor-new';
    try {
      _check(
        windows
            ? await shell.powershell(
                "New-Item -ItemType Directory -Force '${machine.root}\\.multiplexor' | Out-Null",
              )
            : await shell.posix("mkdir -p '${machine.root}/.multiplexor'\n"),
        'Creating ${machine.root}',
      );
      if (build.buildsFor(machine.system, machine.architecture)) {
        final File executable = await view.step(
          'Preparing Multiplexor for ${machine.system.label}',
          () =>
              build.executable(machine.system, machine.architecture, temporary),
        );
        await view.step(
          'Copying Multiplexor to ${machine.name}',
          () => _send(shell, machine, executable, pending),
        );
      } else if (windows) {
        await _compileOnWindows(shell, machine, temporary, pending);
      } else {
        throw StateError(
          'Only a released Multiplexor can be installed on '
          '${machine.system.label} ${machine.architecture} from here.',
        );
      }
      await view.step('Installing Multiplexor', () async {
        // A running program cannot be overwritten on Windows, but renamed.
        _check(
          windows
              ? await shell.powershell('''
\$new = '$pending'; \$exe = '${machine.executable}'
& \$new version | Out-Null; if (\$LASTEXITCODE) { throw 'The new Multiplexor does not start' }
Get-ChildItem '${machine.root}' -Filter 'multiplexor-old-*.exe' | Remove-Item -Force -ErrorAction SilentlyContinue
if (Test-Path \$exe) { Rename-Item \$exe ('multiplexor-old-' + [DateTime]::Now.Ticks + '.exe') }
Rename-Item \$new 'multiplexor.exe'
''')
              : await shell.posix('''
set -e
chmod 755 '$pending'
'$pending' version >/dev/null
mv -f '$pending' '${machine.executable}'
'''),
          'Installing Multiplexor',
        );
      });
    } finally {
      await temporary.delete(recursive: true);
    }
  }

  static Future<void> _send(
    MachineShell shell,
    Machine machine,
    File file,
    String target,
  ) async {
    final String wanted = '${await sha256.bind(file.openRead()).first}';
    await shell.copy(file, target);
    final CapturedResult hashed = machine.system == MachineSystem.windows
        ? await shell.powershell("(Get-FileHash '$target').Hash")
        : await shell.posix(
            "sha256sum '$target' 2>/dev/null || shasum -a 256 '$target'\n",
          );
    if (!hashed.stdout.toLowerCase().contains(wanted)) {
      throw StateError('${p.basename(file.path)} arrived damaged');
    }
  }

  Future<void> _compileOnWindows(
    MachineShell shell,
    Machine machine,
    Directory temporary,
    String pending,
  ) async {
    final String work = '${machine.root}\\.multiplexor';
    final File sources = await build.sources(temporary);
    await view.step(
      'Copying the sources to ${machine.name}',
      () => _send(shell, machine, sources, '$work\\sources.tar.gz'),
    );
    final String version = Platform.version.split(' ').first;
    await view.step('Compiling on ${machine.name}', () async {
      _check(
        await shell.powershell('''
\$work = '$work'; \$sdk = "\$work\\dart-$version"
if (-not (Test-Path "\$sdk\\bin\\dart.exe")) {
  \$zip = "\$work\\dart.zip"; \$url = 'https://storage.googleapis.com/dart-archive/channels/stable/release/$version/sdk/dartsdk-windows-${machine.architecture}-release.zip'
  Invoke-WebRequest \$url -OutFile \$zip -UseBasicParsing
  \$sum = [Text.Encoding]::ASCII.GetString((Invoke-WebRequest "\$url.sha256sum" -UseBasicParsing).Content).Substring(0, 64)
  if ((Get-FileHash \$zip).Hash -ne \$sum) { throw 'The Dart SDK arrived damaged' }
  New-Item -ItemType Directory -Force "\$sdk.new" | Out-Null
  & "\$env:SystemRoot\\System32\\tar.exe" -xf \$zip -C "\$sdk.new" --strip-components 1
  Get-ChildItem \$work -Filter 'dart-*' -Directory | Where-Object Name -ne (Split-Path "\$sdk.new" -Leaf) | Remove-Item -Recurse -Force
  Rename-Item "\$sdk.new" \$sdk; Remove-Item \$zip
}
Remove-Item "\$work\\source" -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory "\$work\\source" | Out-Null
& "\$env:SystemRoot\\System32\\tar.exe" -xzf "\$work\\sources.tar.gz" -C "\$work\\source"
Set-Location "\$work\\source"
\$ErrorActionPreference = 'Continue'
& "\$sdk\\bin\\dart.exe" pub get --enforce-lockfile 2>&1 | Out-Null; if (\$LASTEXITCODE) { throw 'dart pub get failed' }
\$log = & "\$sdk\\bin\\dart.exe" run tool/build_exe.dart --output '$pending' 2>&1; if (\$LASTEXITCODE) { throw "\$log" }
Set-Location \$work
Remove-Item "\$work\\source", "\$work\\sources.tar.gz" -Recurse -Force
'''),
        'Compiling Multiplexor',
      );
    });
  }

  /// Installs Java where it is missing and says what else is.
  Future<void> _prepare(Machine machine) async {
    final MachineConnection connection = links.connection(machine);
    final MachineFrame status = await view.step(
      'Checking ${machine.name}',
      () => connection.request('tools'),
    );
    if (status.value<bool>('java_needed')) {
      try {
        await view.step(
          'Installing Java $machineJava',
          () => connection.request('java.install'),
        );
      } on MachineFailure catch (error) {
        view.warn(
          '${error.message}. Install Java $machineJava on ${machine.name}, '
          'or run machine update ${machine.id} later.',
        );
      }
    }
  }

  Future<void> _installTmux(
    MachineShell shell,
    _Probe probe,
    String name,
  ) async {
    if (probe.tools.contains('tmux')) return;
    final String? install = probe.packages('tmux');
    if (install == null) {
      view.warn('Install tmux on $name. Servers cannot start without it.');
      return;
    }
    final String? script = probe.installs('tmux');
    if (script == null) {
      view.warn('Servers on $name need tmux. Run there: sudo $install');
      return;
    }
    final CapturedResult result = await view.step(
      'Installing tmux',
      () => shell.posix('$script\n'),
    );
    if (!result.success) {
      view.warn('Installing tmux on $name failed: ${_reason(result)}');
    }
  }

  /// RCON sends its password unencrypted, and Minecraft cannot limit it to
  /// this machine. Only a machine with a public address is asked about.
  Future<void> _guardRcon(MachineShell shell, _Probe probe, String name) async {
    if (!probe.public || probe.tools.contains('firewalld-active')) return;
    const String deny = 'ufw prepend deny proto tcp to any port $_rconPorts';
    if (probe.asAdmin('true') == null) {
      view.warn(
        'RCON on $name can be reached from the internet. '
        'Run there: sudo $deny',
      );
      return;
    }
    final CapturedResult state = await shell.posix(
      '${probe.asAdmin('ufw status')} 2>/dev/null; '
      '${probe.asAdmin('ufw show added')} 2>/dev/null\n',
    );
    final bool active = state.stdout.contains('Status: active');
    if (!active) {
      if (RegExp(r'^ufw ', multiLine: true).hasMatch(state.stdout)) {
        view.warn(
          'The firewall of $name has rules but is off. '
          'Block TCP ports $_rconPorts there before you start servers.',
        );
        return;
      }
      if (!await view.confirm(
        'Turn on the firewall of $name to block the RCON ports '
        '(TCP $_rconPorts)? Everything else stays open.',
      )) {
        return;
      }
    }
    final String? install = probe.tools.contains('ufw')
        ? null
        : probe.installs('ufw');
    if (!active && !probe.tools.contains('ufw') && install == null) {
      view.warn('Install ufw on $name, then run: sudo $deny');
      return;
    }
    // SSH first: a mistake here would lock everyone out.
    final CapturedResult result = await view.step(
      'Blocking the RCON ports',
      () => shell.posix('''
set -e
ssh_port=\${SSH_CONNECTION##* }
${install ?? ''}
${active ? '' : '${probe.asAdmin('ufw allow')} "\$ssh_port"/tcp\n${probe.asAdmin('ufw default allow incoming')}'}
${probe.asAdmin(deny)}
${active ? '' : probe.asAdmin('ufw --force enable')}
'''),
    );
    if (!result.success) {
      view.warn('The firewall of $name was not set: ${_reason(result)}');
    }
  }

  /// Minecraft servers must not run as root. The new account accepts the same
  /// SSH keys.
  Future<MachineAddress> _createUser(MachineShell shell, String name) async {
    _check(
      await view.step(
        'Creating the user multiplexor on $name',
        () => shell.posix('''
set -e
id multiplexor >/dev/null 2>&1 || useradd -m -s /bin/bash multiplexor
home=\$(getent passwd multiplexor | cut -d: -f6)
keys="\$home/.ssh/authorized_keys"
mkdir -p "\$home/.ssh"
touch "\$keys"
[ -z "\$(tail -c 1 "\$keys")" ] || echo >> "\$keys"
while IFS= read -r key || [ -n "\$key" ]; do
  grep -qxF -- "\$key" "\$keys" || printf '%s\n' "\$key" >> "\$keys"
done < "\$HOME/.ssh/authorized_keys"
chown -R multiplexor: "\$home/.ssh"
chmod 700 "\$home/.ssh"; chmod 600 "\$keys"
'''),
      ),
      'Creating the user multiplexor',
    );
    final MachineAddress old = shell.address;
    return (
      target: 'multiplexor@${old.target.split('@').last}',
      port: old.port,
      identityFile: old.identityFile,
    );
  }

  static void _check(CapturedResult result, String doing) {
    if (!result.success) {
      throw StateError('$doing failed: ${_reason(result)}');
    }
  }

  static String _reason(CapturedResult result) {
    final List<String> lines = <String>[
      for (final String line in '${result.stdout}\n${result.stderr}'.split(
        '\n',
      ))
        if (line.trim().isNotEmpty) line.trim(),
    ];
    // PowerShell reports errors as XML when nobody watches.
    final String text = lines.lastOrNull ?? 'exit code ${result.exitCode}';
    final RegExpMatch? message = RegExp(
      r'<S S="Error">(.*?)(?:_x000D__x000A_)?</S>',
    ).firstMatch(text);
    return message?[1] ?? text;
  }
}

final class _Probe {
  const _Probe({
    required this.system,
    required this.architecture,
    required this.root,
    required this.sudo,
    required this.tools,
    required this.public,
    required this.workspace,
    required this.installed,
  });

  final MachineSystem system;
  final String architecture;
  final bool root;
  final bool sudo;
  final Set<String> tools;
  final bool public;
  final String workspace;
  final bool installed;

  /// The command to type that installs [package], null when none is known.
  String? packages(String package) => switch (tools) {
    _ when tools.contains('brew') => 'brew install $package',
    _ when tools.contains('apt-get') => 'apt-get install -y $package',
    _ when tools.contains('dnf') => 'dnf install -y $package',
    _ when tools.contains('pacman') => 'pacman -S --noconfirm $package',
    _ when tools.contains('zypper') => 'zypper -n install $package',
    _ => null,
  };

  /// The script that installs [package], null when somebody has to type a
  /// password or nothing is known to install it.
  String? installs(String package) {
    if (!tools.contains('apt-get') || tools.contains('brew')) {
      final String? command = packages(package);
      return command == null ? null : asAdmin(command);
    }
    // A new machine has no package lists and may be updating itself.
    final String? apt = asAdmin(
      'env DEBIAN_FRONTEND=noninteractive '
      'apt-get -o DPkg::Lock::Timeout=120 -q',
    );
    return apt == null ? null : '$apt update && $apt install -y $package';
  }

  /// [command] with the rights to change the system, null without them.
  String? asAdmin(String command) => root || system == MachineSystem.macos
      ? command
      : sudo
      ? 'sudo -n $command'
      : null;
}

const String _posixProbe = r'''
say() { printf 'mux:%s=%s\n' "$1" "$2"; }
say arch "$(uname -m)"
say home "$HOME"
say uid "$(id -u)"
sudo -n true 2>/dev/null && say sudo yes
if [ "$(uname -s)" = Linux ] && ! ls /lib*/ld-linux* /lib/*/ld-linux* >/dev/null 2>&1; then say libc musl; fi
tools=''
for tool in tmux ufw brew apt-get dnf pacman zypper; do
  PATH="$PATH:/usr/sbin:/sbin" command -v "$tool" >/dev/null 2>&1 && tools="$tools$tool "
done
[ "$(systemctl is-active firewalld 2>/dev/null)" = active ] && tools="${tools}firewalld-active "
say tools "$tools"
for address in $(hostname -I 2>/dev/null); do
  case "$address" in
    10.*|127.*|169.254.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*) ;;
    100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*) ;;
    *.*.*.*) say public yes ;;
  esac
done
for place in "$HOME/Multiplexor" "$HOME/ServerMultiplexor" /opt/multiplexor; do
  [ -x "$place/multiplexor" ] && say workspace "$place"
done
exit 0
''';

const String _windowsProbe = r'''
"mux:arch=$env:PROCESSOR_ARCHITECTURE"
"mux:home=$env:USERPROFILE"
"mux:drive=$env:SystemDrive\"
foreach ($place in "$env:USERPROFILE\Multiplexor", "$env:USERPROFILE\ServerMultiplexor", "$env:SystemDrive\Multiplexor") {
  if (Test-Path "$place\multiplexor.exe") { "mux:workspace=$place" }
}
''';
