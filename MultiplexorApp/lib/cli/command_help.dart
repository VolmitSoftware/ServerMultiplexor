import 'dart:io';

const String multiplexorSourceVersion = '1.0.0';
const String multiplexorVersion = String.fromEnvironment(
  'MULTIPLEXOR_VERSION',
  defaultValue: multiplexorSourceVersion,
);
const bool multiplexorReleaseBuild = bool.fromEnvironment(
  'MULTIPLEXOR_RELEASE',
);

class CommandHelpGroup {
  const CommandHelpGroup(this.command, this.forms);

  final String command;
  final List<String> forms;
}

const List<CommandHelpGroup> commandHelpGroups = <CommandHelpGroup>[
  CommandHelpGroup('update', <String>[
    'install',
    'check',
    'status',
    'auto [on|off]',
  ]),
  CommandHelpGroup('remote', <String>[
    'connect --url <https://panel> [--id <id>] [--name <name>] [--ca <pem>] [--application] [--replace]',
    'account list',
    'account add --url <https://panel> [--id <id>] [--name <name>] [--ca <pem>] [--application] [--replace]',
    'account use <id> | account rename <id> <name>',
    'account key [id] [--role <client|application>]',
    'account remove <id> --confirm <id>',
    'profiles (alias for account list)',
    'verify [--profile <id>]',
    'list [--profile <id>]',
    'nodes [--profile <id>]',
    'catalog [--profile <id>]',
    'stats <server> [--profile <id>] | stats --all [--profile <id>]',
    'history <server> [--since <15m|6h|7d>] [--limit <n>] [--json] [--profile <id>]',
    'drive install [--profile <id>|--all-profiles] [--username <name>] [--mount-root <path>] [--known-hosts <path>] [--no-key] [--no-open]',
    'drive add [--profile <id>] [--username <name>] [--no-key]',
    'drive remove [profile] --confirm <profile>',
    'drive password [profile]',
    'drive trust [server] [--profile <id>]',
    'drive doctor',
    'drive start',
    'drive status',
    'drive open [server] [--profile <id>]',
    'drive stop',
    'files <...> (compatibility alias for drive)',
    'smb <...> (compatibility alias for drive)',
    'permissions <server> [--profile <id>]',
    'activity <server> [--page <n>] [--per-page <1-100>] [--profile <id>]',
    'settings <server> [--profile <id>]',
    '<start|stop|restart|kill> <server> [--profile <id>]',
    'bulk <start|stop|restart|kill|reinstall|delete> [servers...] [--all] [--state <running|offline>] [--concurrency <1-8>] [--confirm <token>] [--force] [--profile <id>]',
    'console <server> [--profile <id>]',
    'command <server> <command> [--profile <id>]',
    'pull <server> --as <local> [--profile <id>] [--consumer <plugin|forge|fabric|neoforge>]',
    'push <local> [--to <server>] [--mirror] [--link] [--start|--no-restart] [--confirm <token>] [--profile <id>] [--consumer <plugin|forge|fabric|neoforge>]',
    'upload <server> <jar...> [--dir <plugins|mods|path>] [--restart] [--profile <id>]',
    'push <local> --new <name> (--template <server>|--egg <id|name>) [--owner <id|username|email>] [--node <id|name>] [--image <label|value>] [--env <KEY=VALUE,...>] [--memory <MiB>] [--swap <MiB>] [--disk <MiB>] [--io <10-1000>] [--cpu <percent>] [--databases <count>] [--allocations <count>] [--backups <count>] [--link] [--start] [--confirm <token>] [--profile <id>] [--consumer <plugin|forge|fabric|neoforge>]',
    'create <name> (--template <server>|--egg <id|name>) [--owner <id|username|email>] [--node <id|name>] [--image <label|value>] [--env <KEY=VALUE,...>] [--memory <MiB>] [--swap <MiB>] [--disk <MiB>] [--io <10-1000>] [--cpu <percent>] [--databases <count>] [--allocations <count>] [--backups <count>] [--start] [--profile <id>]',
    'create-many (--template <server>|--egg <id|name>) (--names <a,b,c>|--prefix <name> --count <1-100>) [--owner <id|username|email>] [--node <id|name>] [--image <label|value>] [--env <KEY=VALUE,...>] [--memory <MiB>] [--swap <MiB>] [--disk <MiB>] [--io <10-1000>] [--cpu <percent>] [--databases <count>] [--allocations <count>] [--backups <count>] [--start] [--concurrency <1-8>] [--profile <id>]',
    'rename <server> <name> [--description <text>] [--profile <id>]',
    'reinstall <server> --confirm <server> [--profile <id>]',
    'delete <server> --confirm <server> [--force] [--profile <id>]',
    'variable <server> --key <variable> --value <value> [--profile <id>]',
    'image <server> --image <docker-image> [--profile <id>]',
    'limits <server> [--memory <MiB>] [--swap <MiB>] [--disk <MiB>] [--io <10-1000>] [--cpu <percent>] [--threads <set>|--clear-threads] [--databases <count>] [--allocations <count>] [--backups <count>] [--allocation <id>] [--add-allocation <id,...>] [--remove-allocation <id,...>] [--oom-disabled|--oom-enabled] [--profile <id>]',
    'startup <server> --command <command> [--profile <id>]',
    'profile host-set <server> --ssh-target <target> [--ssh-port <port>] [--identity-file <path>] [--known-hosts-file <path>] [--sudo-docker] [--profile <id>]',
    'profile check <server> [--profile <id>]',
    'profile start <server> (--startup|--attach) [--duration <120s|5m|1h>] [--agent-dir <path>|--agent-version <version>] [--config <path>] [--session-id <id>] [--live] [--port <port>] [--restart] [--profile <id>]',
    'profile status <server> [--profile <id>]',
    'profile fetch <server> [--output <directory>] [--open] [--profile <id>]',
    'profile recover <server> [--profile <id>]',
    'profile live <server> [--local-port <port>] [--profile <id>]',
  ]),
  CommandHelpGroup('machine', <String>[
    'list [--json]',
    'add <name> <user@host[:port]> [--identity <path>] [--workspace <path>] [--host-key <SHA256:...>]',
    'check <machine>',
    'update <machine> | update --all',
    'rename <machine> <name>',
    'remove <machine>',
    'copy <server> --to <machine|local> [--as <name>]',
  ]),
  CommandHelpGroup('consumer', <String>[
    'list',
    'show',
    'use <plugin|forge|fabric|neoforge>',
    'path',
  ]),
  CommandHelpGroup('projects', <String>[
    'init <path> [--id <id>] [--name <name>] [--java <major>] [--apply] [--json]',
    'scan <path> [--json]',
    'list [--json]',
    'sources <project> [--json]',
    'source <project> (--working-tree|--branch <name>|--worktree <path|branch>) [--json]',
    'plan [project] [--all] [--target <id,...>] [--all-targets] [--json]',
    'plan <project> (--working-tree|--branch <name>|--worktree <path|branch>) [--target <id,...>] [--json]',
    'plan --targets <project:target,...> [--json]',
    'build [project] [--all] [--target <id,...>] [--all-targets] [--changed|--rebuild] [--skip-tests] [--packaging <local|compact>] [--jobs <count>] [--memory <total-MiB>] [--workers <total-count>] [--wait] [--json]',
    'build <project> (--working-tree|--branch <name>|--worktree <path|branch>) [--target <id,...>] [--changed|--rebuild] [--skip-tests] [--packaging <local|compact>] [--jobs <count>] [--memory <total-MiB>] [--workers <total-count>] [--wait] [--json]',
    'build --targets <project:target,...> [--changed|--rebuild] [--skip-tests] [--packaging <local|compact>] [--jobs <count>] [--memory <total-MiB>] [--workers <total-count>] [--wait] [--json]',
    'limits [--mode <auto|quiet|hold>] [--auto] [--jobs <count>] [--memory <total-MiB>] [--workers <total-count>] [--cache-size <GiB>] [--json]',
    'status [run] [--json]',
    'logs <run> [--target <id>] [--follow]',
    'cancel <run>',
    'kill <run>',
    'retry <run> [--packaging <local|compact>] [--wait] [--json]',
    'deploy [run] --to <name> [--target <project:target>|--targets <project:target,...>] [--preview] [--json]',
    'destinations [--json]',
    'destination <name> (--path <path>|--instance <name>|--dropins|--server <name|id>) [--machine <name>] [--platform <plugin|fabric|forge|neoforge|velocity|bungee>] [--mc <version>] [--auto <on|off>] [--json]',
    'destination <name> --server <name|id> [--connection <id>] [--dir <plugins|mods>] [--restart] --platform <platform> --mc <version>',
    'destination <name> --remove [--json]',
    'dashboard',
  ]),
  CommandHelpGroup('instance', <String>[
    'list',
    'bulk <start|stop|restart|force-stop|backup|delete> <name>... [--concurrency <1-8>] [--confirm <token>]',
    'current',
    'create <name> [--isolated]',
    'clone <source> <target>',
    'activate <name>',
    'path [name]',
    'open [name]',
    'update <name> [--mc <version>] [--jar <path>] [--type <type>] [--loader <version>] [--installer <version>] [--auto-build]',
    'safe-update <name> [--mc <version>] [--jar <path>] [--type <type>] [--loader <version>] [--installer <version>] [--auto-build] [--promote] [--cleanup] [--keep-staging] [--label <label>] [--timeout <seconds>]',
    'isolated [name] [true|false]',
    'lock <name> [--pin <digits>]',
    'unlock <name> [--pin <digits>]',
    'locked [name]',
    'port [instance] [port]',
    'motd-style [name|--all]',
    'reset <name>',
    'delete <name>',
    'delete-all [--everywhere] [--force]',
  ]),
  CommandHelpGroup('server', <String>[
    'create <name> --type <type> [--mc <version>] [--loader <version>] [--installer <version>] [--auto-build] [--isolated] [--mod-dropins] [--plugin-dropins] [--artifact <dropin.jar> ...]',
    'create <name> --jar <path> [--type label] [--isolated] [--mod-dropins] [--plugin-dropins] [--artifact <dropin.jar> ...]',
    'create-many --types <a,b,c> [--prefix N] [--mc <v>] [--auto-build] [--isolated]',
  ]),
  CommandHelpGroup('network', <String>[
    'list [--json]',
    'candidates [--json]',
    'recover',
    'create <name> --members <a,b> --default <alias> [--proxy velocity] [--port <port>] [--bind <127.0.0.1|0.0.0.0>] [--fallback <a,b>] [--jar <path>] [--proxy-version <version>] [--offline]',
    'add <name> <instance> [--alias <alias>] [--port <port>]',
    'remove <name> <alias>',
    'configure <name> [--default <alias>] [--fallback <a,b>] [--port <port>] [--bind <127.0.0.1|0.0.0.0>]',
    'delete <name> --confirm <name>',
    'start <name> [--timeout <seconds>]',
    'stop <name>',
    'restart <name> [--timeout <seconds>]',
    'status <name> [--json]',
    'check <name> [--json]',
    'repair <name>',
    'console <name>',
    'plugins-sync <name>',
  ]),
  CommandHelpGroup('runtime', <String>[
    'watch [--once]',
    'start [instance] [--instance <name>] [--no-console]',
    'console [instance] [--instance <name>]',
    'consoles',
    'consoles-lateral',
    'command <instance> <command...>',
    'stop [instance] [--graceful|--force]',
    'restart [instance] [--no-console]',
    'status [instance]',
    'stats [instance]',
    'states',
    'metrics',
    'list',
    'settings show [--instance <name>]',
    'settings presets',
    'settings check [--instance <name>]',
    'settings set-java <executable> [--instance <name>]',
    'settings set-heap <size> [--instance <name>]',
    'settings set-preset <aikar|vanilla|conservative> [--instance <name>]',
    'settings set-wrap <on|off> [--instance <name>]',
    'settings set-log-format <default|minimal> [--instance <name>]',
    'settings reset [--instance <name>]',
  ]),
  CommandHelpGroup('build', <String>[
    '<paper|purpur|folia|canvas|leaf|spigot|forge|mohist|fabric|neoforge> [--mc <version>] [--loader <version>] [--installer <version>] [--force]',
    'latest <type>',
    'versions [type]',
    'cache-info [type] [--mc <version>]',
    'list',
    'list-all [type]',
    'test-latest [--spigot-mc <version>]',
    'prune [all|type]',
  ]),
  CommandHelpGroup('storage', <String>[
    'show',
    'keep-downloads <on|off>',
    'clear-logs',
  ]),
  CommandHelpGroup('plugins', <String>[
    'show-source',
    'sync [instance|--all] [--clean]',
    'copy <isolated-instance> --artifact <dropin.jar> [--artifact <dropin.jar> ...]',
    'watch-status',
    'watch-start',
    'watch-stop',
    'iris-packs-path',
    'iris-packs-link [instance|--all]',
  ]),
  CommandHelpGroup('mods', <String>[
    'show-source',
    'sync [instance|--all] [--clean]',
    'copy <isolated-instance> --artifact <dropin.jar> [--artifact <dropin.jar> ...]',
    'watch-status',
    'watch-start',
    'watch-stop',
  ]),
  CommandHelpGroup('config', <String>[
    'status [instance]',
    'localize [instance|--all]',
  ]),
  CommandHelpGroup('backup', <String>[
    'create [instance] [--label <label>] [--include-logs]',
    'list [instance|--all]',
    'restore [instance] <backup-id> [--instance <name>]',
    'verify [instance] <backup-id> [--instance <name>]',
    'delete [instance] <backup-id> [--instance <name>]',
    'prune [instance] [--keep <n>]',
  ]),
  CommandHelpGroup('addons', <String>[
    'catalog [--json]',
    'add <definition.json>',
    'add <id> --provider <file|url|modrinth> --source <location> --servers <type,...> [--kind <plugin|mod>] [--name <name>]',
    'list [instance] [--mc <version>] [--json]',
    'set [instance] (--select <id,id,...>|--none) [--mc <version>]',
    'update [instance] [--mc <version>]',
  ]),
  CommandHelpGroup('updates', <String>[
    'preview [instance] [--mc <version>] [--jar <path>] [--offline] [--json]',
    'apply <review-id> <component>',
    'discard <review-id>',
  ]),
  CommandHelpGroup('content', <String>[
    'search <query>',
    'install <modrinth-slug|url> [--mc <version>] [--loader <loader>] [--name <alias>] [--file <filename.jar>] [--sync]',
    'list',
    'update [name|--all] [--sync]',
    'remove <name>',
    'sync [instance|--all] [--clean]',
  ]),
  CommandHelpGroup('gameplay', <String>[
    'setup',
    'doctor [--version <version>] [--json]',
    'list [--json]',
    'swarm-profiles [--json]',
    'sessions validate <profile.json> [--instance <name>] [--network <name>] [--prepare] [--json]',
    'sessions start <profile.json> [--instance <name>] [--network <name>] [--prepare] [--start] [--stop-after] [--startup-timeout <seconds>] [--viewer-port <port>] [--no-viewer] [--json]',
    'sessions list [--json]',
    'sessions status <run> [--json]',
    'sessions stop <run> [--json]',
    'sessions resume <run> [--json]',
    'sessions report <run> [--json]',
    'swarm <idle|wander|redstone|workshop|mixed|stress|plan.json> [instance] [--instance <name>] [--bots <1-256>] [--duration <seconds>] [--seed <uint32>] [--join-interval <milliseconds>] [--radius <4-64>] [--prefix <name>] [--build-arena] [--origin <x,y,z>] [--scatter <8-4096>] [--workload <path.json>] [--bounds <minX,minY,minZ:maxX,maxY,maxZ>] [--goals <activity=count,...>] [--completion <duration|goals>] [--chat] [--prepare] [--start] [--stop-after] [--startup-timeout <seconds>] [--connect-timeout <seconds>] [--action-timeout <seconds>] [--version <version>] [--viewer-port <port>] [--no-viewer] [--json]',
    'prepare [instance] [--instance <name>]',
    'run <scenario> [instance] [--scenario <path>] [--instance <name>] [--profiles-folder <path>] [--version <version>] [--start] [--stop-after] [--prepare] [--username <name>] [--auth <offline|microsoft>] [--timeout <seconds>] [--startup-timeout <seconds>] [--connect-timeout <seconds>] [--assertion-timeout <seconds>] [--command <text>] [--expect <regex>] [--effect <name>] [--viewer-port <port>] [--no-viewer] [--no-op] [--json]',
  ]),
  CommandHelpGroup('doctor', <String>['[--fix] [--json]']),
];

bool isCliVersionRequest(List<String> args) {
  return args.length == 1 &&
      (args.first == 'version' ||
          args.first == '--version' ||
          args.first == '-V');
}

bool isCliHelpRequest(List<String> args) {
  if (args.isEmpty) {
    return false;
  }
  if (_isHelpToken(args.first)) {
    return true;
  }
  return args.skip(1).any(_isHelpFlag);
}

int printCliHelpForArgs(
  List<String> args, {
  void Function(String line)? write,
  void Function(String line)? error,
}) {
  final void Function(String line) out =
      write ?? (String line) => stdout.writeln(line);
  final void Function(String line) err =
      error ?? (String line) => stderr.writeln(line);
  final topic = _helpTopicFromArgs(args);
  if (topic == null) {
    writeGlobalHelp(out);
    return 0;
  }
  final group = _findGroup(topic);
  if (group == null) {
    err('[ERROR] Unknown help topic: $topic');
    writeAvailableHelpTopics(out);
    return 2;
  }
  writeCommandHelp(group, out);
  return 0;
}

void printCliVersion({void Function(String line)? write}) {
  final void Function(String line) out =
      write ?? (String line) => stdout.writeln(line);
  out('Multiplexor CLI v$multiplexorVersion');
  out('Minecraft server profile manager');
}

void writeGlobalHelp(void Function(String line) write) {
  write('Multiplexor');
  write('Minecraft server workspace manager');
  write('');

  _writeHelpSection(write, 'Usage');
  _writeHelpCommand(write, './start.sh', 'open the interactive wizard');
  _writeHelpCommand(write, './start.sh <command>', 'run a direct command');
  _writeHelpCommand(
    write,
    './start.sh --consumer <profile> <command>',
    'target plugin, forge, fabric, or neoforge',
  );
  write('');

  _writeHelpSection(write, 'Common Workflows');
  _writeHelpCommand(
    write,
    './start.sh server create demo --type purpur --auto-build',
    'create a latest-upstream Purpur server',
  );
  _writeHelpCommand(
    write,
    './start.sh runtime start demo',
    'start and attach to a server console',
  );
  _writeHelpCommand(
    write,
    './start.sh remote verify',
    'verify and inspect the saved Pterodactyl panel',
  );
  _writeHelpCommand(
    write,
    './start.sh remote pull survival --as survival-local',
    'copy a remote server into a linked, stopped local instance',
  );
  _writeHelpCommand(
    write,
    './start.sh plugins sync --all',
    'copy plugin drop-ins to every plugin instance',
  );
  _writeHelpCommand(
    write,
    './start.sh backup create demo --label before-change',
    'create a restore point for an instance',
  );
  _writeHelpCommand(
    write,
    './start.sh doctor',
    'check local tools, workspace state, and instance metadata',
  );
  _writeHelpCommand(
    write,
    './start.sh gameplay run connect qa --prepare --start --stop-after',
    'run a Mineflayer player-protocol smoke test',
  );
  write('');

  _writeHelpSection(write, 'Commands');
  for (final group in commandHelpGroups) {
    _writeHelpGroup(write, group);
  }
  write('');

  _writeHelpSection(write, 'Global Flags');
  _writeHelpCommand(
    write,
    '--consumer <profile>',
    'temporary profile override',
  );
  _writeHelpCommand(write, '--machine <name>', 'run on another machine');
  _writeHelpCommand(write, '--root <path>', 'use a different workspace root');
  _writeHelpCommand(write, '--verbose', 'print debug argument normalization');
  write('');
  write('Run ./start.sh help <command> for focused command help.');
}

void writeCommandHelp(
  CommandHelpGroup group,
  void Function(String line) write,
) {
  write('Multiplexor ${group.command}');
  write('');
  _writeHelpSection(write, 'Usage');
  for (final form in group.forms) {
    write('  ./start.sh ${group.command} $form');
  }
  write('');
  if (group.command == 'projects') {
    write(
      'Build packaging defaults to compact; use --packaging local for faster compression.',
    );
    write(
      'Kill stops a run at once without waiting for Gradle and deletes its record, logs and scratch files.',
    );
    write(
      'Retry rebuilds the failed, blocked, interrupted and cancelled targets of a run from current sources.',
    );
    write(
      'Retry preserves the saved packaging mode unless --packaging overrides it.',
    );
    write(
      'An unchanged target reuses its last build when its build files name only exact dependency versions. --changed reuses it regardless; --rebuild always runs Gradle.',
    );
    write(
      '--skip-tests leaves out Gradle Test tasks and marks the result untested. Retry keeps it.',
    );
    write(
      'Multiplexor sizes each build from what it needed before and pauses the newest ones while the machine is crowded. Projects cannot set workers or memory.',
    );
    write(
      'Use limits --mode quiet for one build at a time or --mode hold to stop new launches. Resume with --mode auto.',
    );
    write('Use limits --auto to clear saved job, memory and worker ceilings.');
    write(
      'Each project builds from its source: the working tree, another Git worktree, or the committed tree of a branch. plan and build with --working-tree, --branch or --worktree pick one for that run only.',
    );
    write(
      'A saved worktree or branch that no longer exists builds the working tree with a warning.',
    );
    write(
      'Builds use ~/.gradle and keep one workspace per target, so later builds are incremental.',
    );
    write(
      'Workspaces stay under limits --cache-size (default 40 GiB) and leave 20 GiB of disk free; the least recently built go first.',
    );
    write(
      'The last successful jars of each target and source are kept for deploy and instance delivery.',
    );
    write(
      'deploy without a run delivers the last good jars of each project\'s selected source; with a run, that run\'s jars.',
    );
    write(
      'After each successful build, its jars go to every destination they fit unless that destination has --auto off.',
    );
    write(
      'Artifacts with type resourcepack are .zip files and go only to folder destinations.',
    );
    write(
      'A delivery that fails is a warning on the build, never a failed build.',
    );
    write(
      '--machine with --instance or --dropins installs on another machine.',
    );
    write(
      '--server adds a Remote panel server, resolved once through the active connection unless --connection names another. Uploads go to --dir (plugins for plugin and proxy platforms, mods otherwise), replace older copies, and with --restart restart a running server.',
    );
    write('');
  }
  if (group.command == 'updates') {
    write(
      'Preview checks Multiplexor, managed content for this consumer, and the named or active instance.',
    );
    write(
      'Apply one component using its review ID. Offline preview uses local addon sources and cached server jars.',
    );
    write(
      'Server and addon changes require a stopped instance. In its console, enter list, wait until nobody is online, then enter stop and wait for shutdown.',
    );
    write(
      'Discard a review after applying its components to free its staged artifacts.',
    );
    write('');
  }
  if (group.command == 'addons') {
    write(
      'Add a local JAR with addons add <id> --provider file --source <path> --servers paper.',
    );
    write(
      'Use addons set to install a catalog entry and updates preview to review managed updates.',
    );
    write('');
  }
  if (group.command == 'instance') {
    write(
      'instance reset takes only the instance name and does not ask for confirmation, so there is no --yes option. It refuses locked instances.',
    );
    write(
      'It stops the instance and clears its worlds, plugins, mods, logs and config. It keeps the server jar, isolated status and lock.',
    );
    write('');
  }
  if (group.command == 'storage') {
    write(
      'Keep downloads cached is off by default: server builds keep the latest build of each platform plus the jars instances use, and a successful Remote Push removes its pre-Push backup.',
    );
    write(
      'Turning it off clears what is already stored the same way. Turn it on to keep superseded server builds, BuildTools and Push backups.',
    );
    write(
      'Project builds keep persistent workspaces and the last good jars per target, capped by projects limits --cache-size (default 40 GiB) plus a 20 GiB free-space floor, independent of keep-downloads.',
    );
    write('');
  }
  write('Run ./start.sh help for the full command list.');
}

void writeAvailableHelpTopics(void Function(String line) write) {
  write('Available help topics:');
  write('  ${commandHelpGroups.map((group) => group.command).join(', ')}');
}

bool _isHelpToken(String token) {
  return token == 'help' || _isHelpFlag(token);
}

bool _isHelpFlag(String token) => token == '--help' || token == '-h';

String? _helpTopicFromArgs(List<String> args) {
  if (args.isEmpty) {
    return null;
  }
  if (_isHelpToken(args.first)) {
    if (args.length < 2) {
      return null;
    }
    if (_isHelpToken(args[1])) {
      return null;
    }
    return args[1].trim().toLowerCase();
  }
  if (args.skip(1).any(_isHelpFlag)) {
    return args.first.trim().toLowerCase();
  }
  return null;
}

CommandHelpGroup? _findGroup(String command) {
  for (final group in commandHelpGroups) {
    if (group.command == command) {
      return group;
    }
  }
  return null;
}

void _writeHelpSection(void Function(String line) write, String title) {
  write('$title:');
}

void _writeHelpCommand(
  void Function(String line) write,
  String command,
  String detail,
) {
  const column = 58;
  if (command.length >= column - 2) {
    write('  $command');
    write('      $detail');
    return;
  }
  write('  ${command.padRight(column)}$detail');
}

void _writeHelpGroup(void Function(String line) write, CommandHelpGroup group) {
  write('  ${group.command}');
  for (final form in group.forms) {
    write('      $form');
  }
}
