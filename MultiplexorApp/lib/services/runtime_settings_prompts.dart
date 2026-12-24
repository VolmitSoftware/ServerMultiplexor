import '../utils/process_runner.dart';
import '../utils/user_prompt.dart';
import 'passthrough_service.dart';
import 'quiet_command.dart';

/// JVM and console settings as `runtime settings show` prints them.
final class RuntimeSettings {
  const RuntimeSettings({
    this.java = 'java',
    this.heap = '4G',
    this.preset = 'aikar',
    this.wrap = false,
    this.logFormat = 'minimal',
  });

  factory RuntimeSettings.parse(String text) {
    String? value(String key) => RegExp(
      '^$key:\\s*(.+)\$',
      multiLine: true,
    ).firstMatch(text)?.group(1)?.trim();
    const RuntimeSettings defaults = RuntimeSettings();
    return RuntimeSettings(
      java: value('java executable') ?? defaults.java,
      heap: value('heap size') ?? defaults.heap,
      preset: value('flags profile') ?? defaults.preset,
      wrap: value('console wrap')?.startsWith('on') ?? defaults.wrap,
      logFormat: value('console log') ?? defaults.logFormat,
    );
  }

  final String java;
  final String heap;
  final String preset;
  final bool wrap;
  final String logFormat;
}

/// Prompts that change the runtime settings of [instance], or the defaults of
/// the consumer when it is null.
final class RuntimeSettingsPrompts {
  const RuntimeSettingsPrompts(this.commands, {this.instance});

  final PassthroughService commands;
  final String? instance;

  static const List<String> _heapSizes = <String>[
    '2G',
    '4G',
    '6G',
    '8G',
    '10G',
    '12G',
    '16G',
  ];

  List<String> get _scope => <String>[
    if (instance != null) ...<String>['--instance', instance!],
  ];

  String get _suffix => instance == null ? '' : ' for $instance';

  Future<RuntimeSettings> load() async {
    final CapturedResult result = await commands.capture(<String>[
      'runtime',
      'settings',
      'show',
      ..._scope,
    ]);
    return RuntimeSettings.parse(result.success ? result.stdout : '');
  }

  Future<void> java(RuntimeSettings current) async {
    final String path = await Ui.input(
      'Java executable',
      initialValue: current.java,
      validator: (String value) => value.isNotEmpty,
      validationMessage: 'Enter a command name or path.',
    );
    await _set('set-java', path, 'Java');
  }

  Future<void> heap(RuntimeSettings current) async {
    final String heap = current.heap.toUpperCase();
    final List<String> sizes = <String>[
      if (!_heapSizes.contains(heap)) heap,
      ..._heapSizes,
    ];
    final String size =
        await menuSelect<String>('Heap size', <MenuEntry<String>>[
          for (final String size in sizes) MenuEntry<String>(size, value: size),
          const MenuEntry<String>('Other size', value: '', shortcut: 'o'),
        ], initialIndex: sizes.indexOf(heap));
    await _set(
      'set-heap',
      size.isNotEmpty
          ? size
          : (await Ui.input(
              'Heap size',
              initialValue: heap,
              validator: (String value) => RegExp(
                r'^[1-9][0-9]*[MG]$',
                caseSensitive: false,
              ).hasMatch(value),
              validationMessage: 'Use a size such as 4G or 512M.',
            )).toUpperCase(),
      'Heap size',
    );
  }

  Future<void> preset(RuntimeSettings current) async {
    const List<MenuEntry<String>> presets = <MenuEntry<String>>[
      MenuEntry<String>('Aikar', value: 'aikar', detail: 'recommended'),
      MenuEntry<String>('Vanilla', value: 'vanilla', detail: 'minimal flags'),
      MenuEntry<String>(
        'Conservative',
        value: 'conservative',
        detail: 'lower pause pressure',
      ),
    ];
    await _set(
      'set-preset',
      await menuSelect<String>(
        'JVM flag profile',
        presets,
        initialIndex: presets
            .indexWhere(
              (MenuEntry<String> entry) =>
                  entry.value == current.preset.toLowerCase(),
            )
            .clamp(0, presets.length - 1),
      ),
      'JVM flags',
    );
  }

  Future<void> wrap(RuntimeSettings current) async => _set(
    'set-wrap',
    await Ui.pick('Console line wrap', const <String>[
      'off',
      'on',
    ], initialIndex: current.wrap ? 1 : 0),
    'Console line wrap',
  );

  Future<void> logFormat(RuntimeSettings current) async => _set(
    'set-log-format',
    await Ui.pick('Console log format', const <String>[
      'minimal',
      'default',
    ], initialIndex: current.logFormat.startsWith('default') ? 1 : 0),
    'Console log format',
  );

  Future<void> reset() => commands.quiet(
    <String>['runtime', 'settings', 'reset', ..._scope],
    doing: 'Resetting runtime settings',
    done: 'Reset the runtime settings$_suffix',
  );

  Future<void> _set(String action, String value, String label) =>
      commands.quiet(
        <String>['runtime', 'settings', action, value, ..._scope],
        doing: 'Saving $label',
        done: '$label$_suffix set to $value',
      );
}
