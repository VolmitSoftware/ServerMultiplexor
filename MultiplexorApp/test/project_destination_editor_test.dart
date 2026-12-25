import 'dart:collection';
import 'dart:io';

import 'package:multiplexor/services/machines/machine.dart';
import 'package:multiplexor/services/projects/project_build_limits.dart';
import 'package:multiplexor/services/projects/project_dashboard_prompts.dart';
import 'package:multiplexor/services/projects/project_dashboard_selection.dart';
import 'package:multiplexor/services/projects/project_destination_editor.dart';
import 'package:multiplexor/services/projects/project_remote.dart';
import 'package:multiplexor/services/projects/project_terminal.dart';
import 'package:multiplexor/services/pterodactyl/pterodactyl_models.dart';
import 'package:multiplexor/utils/native_directory_picker.dart';
import 'package:multiplexor/utils/terminal/ansi.dart';
import 'package:multiplexor/utils/terminal/term_events.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/test.dart';

import 'support/machine_pipe.dart';

void main() {
  test('folder picker selection stays a draft until Save', () async {
    List<String?> initial = <String?>[];
    _Outcome outcome = await _run(
      <TermEvent>[_char('f'), _char('s')],
      directoryPicker: ({String? initialDirectory}) async {
        initial.add(initialDirectory);
        return '/tmp/Plugin Outputs';
      },
    );
    expect(initial, <String>['/tmp/example-exports']);
    expect(outcome.result!.arguments, contains('/tmp/Plugin Outputs'));
    expect(outcome.terminal.activations, 2);
    expect(outcome.terminal.restores, 2);
  });

  test('New on a blank form starts editing the name', () async {
    _Outcome outcome = await _run(<TermEvent>[
      _char('a'),
      ..._text('release'),
      _enter,
      const TermEvent(TermEventKind.ctrlC),
    ], destinations: const <Map<String, Object?>>[]);
    expect(outcome.terminal.output, contains('release'));
  });

  test('New from a saved destination starts editing the name', () async {
    _Outcome outcome = await _run(<TermEvent>[
      _char('a'),
      ..._text('spare'),
      _enter,
      _tab,
      _tab,
      ..._edit('/tmp/spare'),
      _char('s'),
    ]);
    expect(outcome.result!.arguments, <String>[
      'destination',
      'spare',
      '--path',
      '/tmp/spare',
    ]);
  });

  test('New on an unsaved new form offers to discard it', () async {
    _Outcome outcome = await _run(<TermEvent>[
      ..._edit('draft'),
      _char('a'),
      _char('y'),
      const TermEvent(TermEventKind.ctrlC),
    ], destinations: const <Map<String, Object?>>[]);
    expect(outcome.terminal.output, contains('Discard unsaved changes'));
    expect(outcome.terminal.frames.last, isNot(contains('draft')));
  });

  test('cancelling the native folder picker retains the path', () async {
    _Outcome outcome = await _run(<TermEvent>[
      _char('f'),
      _char('s'),
    ], directoryPicker: ({String? initialDirectory}) async => null);
    expect(outcome.result!.arguments, _savedArguments);
    expect(outcome.terminal.activations, 2);
    expect(outcome.terminal.restores, 2);
  });

  test(
    'picker paths preserve filesystem characters without terminal controls',
    () async {
      const String selected = '/tmp/exports\x1b[31m';
      _Outcome outcome = await _run(<TermEvent>[
        _char('f'),
        _enter,
        _escape,
        _char('s'),
      ], directoryPicker: ({String? initialDirectory}) async => selected);
      expect(outcome.result!.arguments, contains(selected));
      expect(outcome.terminal.frames.join(), isNot(contains('\x1b[31m')));
    },
  );

  test('folder-picker errors leave the form usable for manual entry', () async {
    _Outcome outcome = await _run(
      <TermEvent>[
        _char('f'),
        ..._edit('/tmp/manual', previous: '/tmp/example-exports'),
        _char('s'),
      ],
      directoryPicker: ({String? initialDirectory}) async {
        throw const NativeDirectoryPickerException(
          'Picker unavailable; type the path.',
        );
      },
    );
    expect(outcome.result!.arguments, contains('/tmp/manual'));
    expect(
      outcome.terminal.output,
      contains('Picker unavailable; type the path.'),
    );
    expect(outcome.terminal.activations, 2);
    expect(outcome.terminal.restores, 2);
  });

  test(
    'Path browse button requires matching mouse press and release',
    () async {
      int opened = 0;
      for (int width in <int>[48, 80, 140]) {
        _Outcome rejected = await _run(
          <TermEvent>[
            TermEvent(TermEventKind.mouseDown, row: 6, col: width - 6),
            const TermEvent(TermEventKind.mouseUp, row: 6, col: 3),
            _escape,
          ],
          columns: width,
          lines: 14,
          directoryPicker: ({String? initialDirectory}) async {
            opened++;
            return null;
          },
        );
        expect(rejected.result, isNull);
        expect(opened, 0);
      }
      for (int width in <int>[48, 80, 140]) {
        _Outcome selected = await _run(
          <TermEvent>[
            TermEvent(TermEventKind.mouseDown, row: 6, col: width - 6),
            TermEvent(TermEventKind.mouseUp, row: 6, col: width - 6),
            _char('s'),
          ],
          columns: width,
          lines: 14,
          directoryPicker: ({String? initialDirectory}) async {
            opened++;
            return '/tmp/chosen';
          },
        );
        expect(selected.result!.arguments, contains('/tmp/chosen'));
        expect(
          Ansi.strip(selected.terminal.frames.first).split('\r\n')[5],
          contains(width < 64 ? '[Browse]' : '[f Browse]'),
        );
      }
      expect(opened, 3);
    },
  );

  test('the whole Browse chip opens the folder picker', () async {
    for (final int width in <int>[48, 80, 140]) {
      final _Outcome shown = await _run(
        <TermEvent>[_escape],
        columns: width,
        lines: 14,
      );
      final String row = Ansi.strip(
        shown.terminal.frames.first,
      ).split('\r\n')[5];
      final int start = row.lastIndexOf('[');
      final int end = row.lastIndexOf(']');
      expect(row.substring(start, end + 1), contains('Browse'));
      for (final int column in <int>[start, end]) {
        int opened = 0;
        await _run(
          <TermEvent>[
            TermEvent(TermEventKind.mouseDown, row: 6, col: column + 1),
            TermEvent(TermEventKind.mouseUp, row: 6, col: column + 1),
            _escape,
          ],
          columns: width,
          lines: 14,
          directoryPicker: ({String? initialDirectory}) async {
            opened++;
            return null;
          },
        );
        expect(opened, 1, reason: 'column $column of $width');
      }
    }
  });

  test('controls light up under the pointer until a key is pressed', () async {
    final MonitorTheme theme = MonitorTheme.detect(
      env: <String, String>{'COLORTERM': 'truecolor', 'LANG': 'en_US.UTF-8'},
      isTty: true,
    );
    final String lit = '${theme.bold}${theme.textStrong}Browse';
    final _Outcome outcome = await _run(
      <TermEvent>[
        const TermEvent(TermEventKind.mouseMove, row: 6, col: 72, button: 3),
        _tab,
        _escape,
      ],
      columns: 80,
      lines: 14,
      theme: theme,
      gap: const Duration(milliseconds: 60),
    );
    final List<bool> hovered = <bool>[
      for (final String frame in outcome.terminal.frames)
        if (frame.contains('Browse')) frame.contains(lit),
    ];
    expect(hovered, <bool>[false, true, false]);
  });

  test('an edit can be accepted or cancelled by its chips', () async {
    for (final (int column, String answer) in <(int, String)>[
      (5, 'Path: enter an export directory.'),
      (20, 'Name: use lowercase'),
    ]) {
      final _Outcome outcome = await _run(
        <TermEvent>[
          _char('a'),
          ..._text('nightly'),
          TermEvent(TermEventKind.mouseDown, row: 13, col: column),
          TermEvent(TermEventKind.mouseUp, row: 13, col: column),
          _char('s'),
          _escape,
          _char('y'),
        ],
        columns: 80,
        lines: 14,
      );
      expect(outcome.terminal.output, contains('[Enter Accept] [Esc Cancel]'));
      expect(outcome.terminal.output, contains(answer));
    }
  });

  test('servers and dropins can be on an added machine', () async {
    const Map<String, Object?> lobby = <String, Object?>{
      'name': 'lobby',
      'kind': 'instance',
      'instance': 'lobby',
      'platform': 'plugin',
      'minecraft': '26.3',
    };
    // Down to the row below Kind.
    const List<TermEvent> toMachine = <TermEvent>[_tab, _tab];
    final _Outcome alone = await _run(
      <TermEvent>[_escape],
      destinations: const <Map<String, Object?>>[lobby],
    );
    expect(alone.terminal.output, isNot(contains('< $thisMachineName >')));

    final _Outcome chosen = await _run(
      <TermEvent>[...toMachine, _right, _char('s')],
      destinations: const <Map<String, Object?>>[lobby],
      machines: <Machine>[testMachine()],
    );
    expect(chosen.terminal.output, contains('< $thisMachineName >'));
    expect(chosen.result!.arguments, <String>[
      'destination',
      'lobby',
      '--instance',
      'lobby',
      '--machine',
      'pc',
      '--platform',
      'plugin',
      '--mc',
      '26.3',
    ]);

    final _Outcome back = await _run(
      <TermEvent>[...toMachine, _right, _char('s')],
      destinations: const <Map<String, Object?>>[
        <String, Object?>{...lobby, 'machine': 'pc'},
      ],
      machines: <Machine>[testMachine()],
    );
    expect(back.terminal.output, contains('< PC >'));
    expect(back.result!.arguments, isNot(contains('--machine')));

    final _Outcome folder = await _run(
      <TermEvent>[_escape],
      machines: <Machine>[testMachine()],
    );
    expect(folder.terminal.output, isNot(contains('< $thisMachineName >')));
  });

  test('non-directory destinations do not open the folder picker', () async {
    int opened = 0;
    for (String kind in <String>['instance', 'dropins']) {
      _Outcome outcome = await _run(
        <TermEvent>[_char('f'), _escape],
        destinations: <Map<String, Object?>>[
          <String, Object?>{
            'name': 'target',
            'kind': kind,
            'instance': 'sample',
            'platform': 'plugin',
            'minecraft': '26.3',
          },
        ],
        directoryPicker: ({String? initialDirectory}) async {
          opened++;
          return '/tmp/chosen';
        },
      );
      expect(outcome.result, isNull);
      expect(outcome.terminal.output, isNot(contains('[ ... ]')));
    }
    expect(opened, 0);
  });

  test(
    'a blank version says what it means for every destination kind',
    () async {
      for (String kind in <String>['directory', 'instance', 'dropins']) {
        _Outcome outcome = await _run(
          <TermEvent>[
            const TermEvent(TermEventKind.end),
            const TermEvent(TermEventKind.arrowUp),
            _escape,
          ],
          destinations: <Map<String, Object?>>[
            <String, Object?>{
              'name': 'target',
              'kind': kind,
              'path': '/tmp/target',
              'instance': 'sample',
              'platform': 'plugin',
            },
          ],
          columns: 48,
          lines: 14,
        );
        expect(outcome.terminal.output, contains('Minecraft version'));
        expect(
          outcome.terminal.output,
          contains(switch (kind) {
            'directory' => 'Any version (optional)',
            'instance' => 'Use instance version',
            _ => 'Required, e.g. 26.3',
          }),
        );
      }
    },
  );

  test(
    'creates a directory destination by editing fields on one screen',
    () async {
      _Outcome outcome = await _run(
        <TermEvent>[
          ..._edit('exports'),
          _tab,
          _tab,
          ..._edit('/tmp/project-exports'),
          _tab,
          _right,
          _tab,
          ..._edit('26.3'),
          _char('s'),
        ],
        destinations: <Map<String, Object?>>[],
        newDestination: true,
      );
      expect(outcome.result!.action, ProjectDestinationEditAction.save);
      expect(outcome.result!.arguments, <String>[
        'destination',
        'exports',
        '--path',
        '/tmp/project-exports',
        '--platform',
        'plugin',
        '--mc',
        '26.3',
      ]);
      expect(outcome.terminal.activations, 1);
      expect(outcome.terminal.restores, 1);
    },
  );

  test(
    'saving an existing destination preserves its name and defaults',
    () async {
      _Outcome outcome = await _run(<TermEvent>[_char('s')]);
      expect(outcome.result!.action, ProjectDestinationEditAction.save);
      expect(outcome.result!.arguments, _savedArguments);
      expect(_exports['name'], 'exports');
      expect(_exports['path'], '/tmp/example-exports');
      expect(outcome.terminal.output, contains('exports'));
    },
  );

  test('platform and Minecraft filters can both be cleared', () async {
    _Outcome outcome = await _run(<TermEvent>[
      _tab,
      _tab,
      _tab,
      _left,
      _tab,
      ..._edit('', previous: '26.3'),
      _char('s'),
    ]);
    expect(outcome.result!.arguments, <String>[
      'destination',
      'exports',
      '--path',
      '/tmp/example-exports',
    ]);
  });

  test(
    'save focuses invalid names, duplicate names, and missing paths for correction',
    () async {
      _Outcome outcome = await _run(<TermEvent>[
        ..._edit('Bad Name'),
        _char('s'),
        ..._edit('exports', previous: 'Bad Name'),
        _char('s'),
        ..._edit('fresh', previous: 'exports'),
        _char('s'),
        ..._edit('/tmp/fresh'),
        _char('s'),
      ], newDestination: true);
      expect(outcome.result!.arguments, <String>[
        'destination',
        'fresh',
        '--path',
        '/tmp/fresh',
      ]);
      expect(outcome.terminal.output, contains('Name: use lowercase'));
      expect(
        outcome.terminal.output,
        contains('Name: this location already exists.'),
      );
      expect(
        outcome.terminal.output,
        contains('Path: enter an export directory.'),
      );
    },
  );

  test(
    'drop-ins use a supported consumer and require an exact version',
    () async {
      _Outcome outcome = await _run(
        <TermEvent>[
          _char('s'),
          ..._edit('26.*'),
          _char('s'),
          ..._edit('26.3', previous: '26.*'),
          _char('s'),
        ],
        destinations: <Map<String, Object?>>[
          <String, Object?>{
            'name': 'test-dropins',
            'kind': 'dropins',
            'platform': 'velocity',
          },
        ],
      );
      expect(outcome.result!.arguments, <String>[
        'destination',
        'test-dropins',
        '--dropins',
        '--platform',
        'plugin',
        '--mc',
        '26.3',
      ]);
      expect(outcome.terminal.output.toLowerCase(), contains('platform'));
      expect(outcome.terminal.output.toLowerCase(), contains('exact'));
    },
  );

  test(
    'instance destinations require a name and return an instance argument',
    () async {
      _Outcome outcome = await _run(
        <TermEvent>[_char('s'), ..._edit('build-test'), _char('s')],
        destinations: <Map<String, Object?>>[
          <String, Object?>{
            'name': 'test-instance',
            'kind': 'instance',
            'platform': 'plugin',
          },
        ],
      );
      expect(outcome.result!.arguments, <String>[
        'destination',
        'test-instance',
        '--instance',
        'build-test',
        '--platform',
        'plugin',
      ]);
      expect(outcome.terminal.output.toLowerCase(), contains('instance'));
    },
  );

  test('q is literal text during inline editing', () async {
    _Outcome outcome = await _run(<TermEvent>[
      ..._edit('queue-exports'),
      _tab,
      _tab,
      ..._edit('/tmp/queue-exports'),
      _char('s'),
    ], newDestination: true);
    expect(outcome.result!.arguments, <String>[
      'destination',
      'queue-exports',
      '--path',
      '/tmp/queue-exports',
    ]);
  });

  test('Escape cancels only the active field edit', () async {
    _Outcome outcome = await _run(<TermEvent>[
      _tab,
      _tab,
      _enter,
      ..._text('/discarded'),
      _escape,
      _char('s'),
    ]);
    expect(outcome.result!.arguments, _savedArguments);
  });

  test('dirty Back can keep changes or discard without a command', () async {
    for (TermEvent keep in <TermEvent>[_char('n'), _escape]) {
      _Outcome outcome = await _run(<TermEvent>[
        _tab,
        _tab,
        ..._edit('/tmp/changed', previous: '/tmp/example-exports'),
        _escape,
        keep,
        _char('s'),
      ]);
      expect(outcome.result!.arguments, <String>[
        'destination',
        'exports',
        '--path',
        '/tmp/changed',
        '--platform',
        'plugin',
        '--mc',
        '26.3',
      ]);
    }
    for (TermEvent confirm in <TermEvent>[_enter, _char('y')]) {
      _Outcome discarded = await _run(<TermEvent>[
        _tab,
        _tab,
        ..._edit('/tmp/changed', previous: '/tmp/example-exports'),
        _char('q'),
        confirm,
      ]);
      expect(discarded.result, isNull);
    }
  });

  test('removal needs confirmation and only removes configuration', () async {
    for (TermEvent cancel in <TermEvent>[_char('n'), _escape]) {
      _Outcome outcome = await _run(<TermEvent>[
        _char('r'),
        cancel,
        _char('s'),
      ]);
      expect(outcome.result!.action, ProjectDestinationEditAction.save);
      expect(outcome.result!.arguments, _savedArguments);
    }
    for (TermEvent confirm in <TermEvent>[_enter, _char('y')]) {
      _Outcome removed = await _run(<TermEvent>[_char('r'), confirm]);
      expect(removed.result!.action, ProjectDestinationEditAction.remove);
      expect(removed.result!.arguments, <String>[
        'destination',
        'exports',
        '--remove',
      ]);
      expect(removed.terminal.output.toLowerCase(), contains('files'));
    }
  });

  test(
    'deliver returns the clean saved destination only when available',
    () async {
      _Outcome available = await _run(<TermEvent>[
        _char('d'),
      ], canDeliver: true);
      expect(available.result!.action, ProjectDestinationEditAction.deliver);
      expect(available.result!.destination, _exports);
      expect(available.result!.arguments, isEmpty);
      _Outcome unavailable = await _run(<TermEvent>[_char('d'), _char('q')]);
      expect(unavailable.result, isNull);
      expect(unavailable.terminal.output, contains('Build something first'));
      _Outcome unsaved = await _run(
        <TermEvent>[_char('d'), _char('q')],
        newDestination: true,
        canDeliver: true,
      );
      expect(unsaved.result, isNull);
      _Outcome dirty = await _run(<TermEvent>[
        _tab,
        _tab,
        ..._edit('/tmp/changed', previous: '/tmp/example-exports'),
        _char('d'),
        _char('s'),
      ], canDeliver: true);
      expect(dirty.result!.action, ProjectDestinationEditAction.save);
      expect(dirty.result!.arguments, contains('/tmp/changed'));
    },
  );

  test(
    'mouse Save requires a matching left-button press and release',
    () async {
      for (List<TermEvent> gesture in <List<TermEvent>>[
        <TermEvent>[const TermEvent(TermEventKind.mouseDown, row: 12, col: 20)],
        <TermEvent>[const TermEvent(TermEventKind.mouseUp, row: 12, col: 20)],
        <TermEvent>[
          const TermEvent(TermEventKind.mouseDown, row: 12, col: 20, button: 2),
          const TermEvent(TermEventKind.mouseUp, row: 12, col: 20, button: 2),
        ],
        <TermEvent>[
          const TermEvent(TermEventKind.mouseDown, row: 12, col: 20),
          const TermEvent(TermEventKind.mouseUp, row: 12, col: 3),
        ],
        <TermEvent>[
          const TermEvent(TermEventKind.mouseDown, row: 12, col: 20),
          const TermEvent(TermEventKind.mouseUp, row: 11, col: 20),
        ],
      ]) {
        _Outcome rejected = await _run(
          <TermEvent>[...gesture, _escape],
          columns: 48,
          lines: 14,
        );
        expect(rejected.result, isNull);
        expect(rejected.terminal.restores, 1);
      }
      _Outcome saved = await _run(
        <TermEvent>[
          const TermEvent(TermEventKind.mouseDown, row: 12, col: 20),
          const TermEvent(TermEventKind.mouseUp, row: 12, col: 20),
        ],
        columns: 48,
        lines: 14,
      );
      expect(saved.result!.action, ProjectDestinationEditAction.save);
      expect(saved.result!.arguments, _savedArguments);
    },
  );

  test(
    'clicking a text field edits it in place and preserves the fixed name',
    () async {
      _Outcome outcome = await _run(
        <TermEvent>[
          const TermEvent(TermEventKind.mouseDown, row: 6, col: 20),
          const TermEvent(TermEventKind.mouseUp, row: 6, col: 20),
          ..._text('/queue'),
          _enter,
          _char('s'),
        ],
        columns: 48,
        lines: 14,
      );
      expect(outcome.result!.arguments, <String>[
        'destination',
        'exports',
        '--path',
        '/tmp/example-exports/queue',
        '--platform',
        'plugin',
        '--mc',
        '26.3',
      ]);
      expect(outcome.terminal.output, contains('exports (fixed)'));
    },
  );

  test('Ice destinations mark Save and accept a click on it', () async {
    final theme = MonitorTheme.detect(
      env: {'COLORTERM': 'truecolor', 'LANG': 'en_US.UTF-8'},
      isTty: true,
    );
    final saved = await _run(
      [
        const TermEvent(TermEventKind.mouseDown, row: 34, col: 25),
        const TermEvent(TermEventKind.mouseUp, row: 34, col: 27),
        _escape,
      ],
      columns: 120,
      lines: 36,
      theme: theme,
    );
    expect(saved.result?.arguments, _savedArguments);
    expect(saved.terminal.frames.first, contains(theme.primaryButton));
    expect(saved.terminal.frames.first, contains(theme.selectionBar));
  });

  test('all editable fields fit together at 48 columns and 14 rows', () async {
    for (bool newDestination in <bool>[false, true]) {
      _Outcome outcome = await _run(
        <TermEvent>[_escape],
        newDestination: newDestination,
        canDeliver: true,
        columns: 48,
        lines: 14,
      );
      List<String> lines = Ansi.strip(
        outcome.terminal.frames.first,
      ).split('\r\n');
      expect(lines, hasLength(14));
      expect(lines.every((String line) => line.length <= 48), isTrue);
      for (String label in <String>[
        'Name',
        'Kind',
        'Path',
        'Platform',
        'Minecraft',
        'Auto deliver',
      ]) {
        expect(
          lines.sublist(3, 9).any((String line) => line.contains(label)),
          isTrue,
          reason: '$label must remain visible with the other fields',
        );
      }
      for (String label in <String>[
        'Back',
        'New',
        'Save',
        'Remove',
        'Deliver',
      ]) {
        expect(lines[11], contains(label));
      }
      expect(outcome.result, isNull);
    }
  });

  test('the auto switch saves only when it changes', () async {
    _Outcome off = await _run(<TermEvent>[
      const TermEvent(TermEventKind.end),
      _enter,
      _char('s'),
    ]);
    expect(off.result!.arguments, <String>[
      ..._savedArguments,
      '--auto',
      'off',
    ]);
    expect(off.terminal.output, contains('Auto deliver'));
    _Outcome kept = await _run(
      <TermEvent>[_char('s')],
      destinations: <Map<String, Object?>>[
        <String, Object?>{..._exports, 'auto': false},
      ],
    );
    expect(kept.result!.arguments, _savedArguments);
    expect(kept.terminal.output, contains('Off'));
  });

  test(
    'a remote destination without a connection says how to add one',
    () async {
      _Outcome outcome = await _run(<TermEvent>[
        ..._edit('panel'),
        _tab,
        _right,
        _right,
        _right,
        _char('s'),
        _char('q'),
        _char('y'),
      ], newDestination: true);
      expect(outcome.result, isNull);
      expect(outcome.terminal.output, contains('No Remote connection'));
      expect(outcome.terminal.output, contains('remote connect'));
    },
  );

  test('a remote destination picks its server from the panel', () async {
    List<String?> asked = <String?>[];
    _Outcome outcome = await _run(
      <TermEvent>[
        ..._edit('panel'),
        _tab,
        _right,
        _right,
        _right,
        _tab,
        _enter,
        _tab,
        _tab,
        ..._edit('26.3'),
        _tab,
        _right,
        _tab,
        _enter,
        _char('s'),
      ],
      newDestination: true,
      connections: const <ProjectRemoteConnection>[
        ProjectRemoteConnection(id: 'main', name: 'Main panel'),
      ],
      pickServer: (String? connection) async {
        asked.add(connection);
        return const ProjectRemotePick(
          connection: 'main',
          server: ProjectRemoteServer(identifier: 'a1b2c3d4', name: 'Survival'),
        );
      },
    );
    expect(asked, <String?>['main']);
    expect(outcome.result!.arguments, <String>[
      'destination',
      'panel',
      '--server',
      'a1b2c3d4',
      '--connection',
      'main',
      '--dir',
      'mods',
      '--restart',
      '--platform',
      'plugin',
      '--mc',
      '26.3',
    ]);
    expect(outcome.terminal.output, contains('Survival (a1b2c3d4)'));
  });

  test('every remote field fits at 48 columns and 14 rows', () async {
    _Outcome outcome = await _run(
      <TermEvent>[_escape],
      destinations: <Map<String, Object?>>[
        <String, Object?>{
          'name': 'panel',
          'kind': 'remote',
          'platform': 'fabric',
          'minecraft': '26.3',
          'connection': 'main',
          'server': 'a1b2c3d4',
          'serverName': 'Survival',
          'directory': 'mods',
          'restart': true,
        },
      ],
      connections: const <ProjectRemoteConnection>[
        ProjectRemoteConnection(id: 'main', name: 'Main panel'),
      ],
      columns: 48,
      lines: 14,
    );
    List<String> lines = Ansi.strip(
      outcome.terminal.frames.first,
    ).split('\r\n');
    expect(lines, hasLength(14));
    for (String label in <String>[
      'Server',
      'Platform',
      'Minecraft',
      'Folder',
      'Restart',
      'Auto deliver',
      'Save',
    ]) {
      expect(
        lines.any((String line) => line.contains(label)),
        isTrue,
        reason: label,
      );
    }
  });

  test('a damaged Remote profile leaves Locations usable', () async {
    _Terminal terminal = _Terminal(columns: 80, lines: 24)..input.add(_escape);
    ProjectDashboardPrompts prompts = ProjectDashboardPrompts(
      (
        List<String> arguments, {
        required void Function(String) output,
        required void Function(String) error,
      }) async => 0,
      remote: _DamagedRemote(),
      terminal: terminal,
    );
    List<String>? result = await prompts
        .request(
          ProjectDashboardAction.locations,
          ProjectDashboardSelection(
            row: null,
            run: null,
            runs: const <Map<String, Object?>>[],
            catalog: const <Map<String, Object?>>[],
            limits: ProjectBuildLimits(jobs: 1, memoryMiB: 1024, workers: 1),
            destinations: const <Map<String, Object?>>[_exports],
          ),
        )
        .timeout(const Duration(seconds: 5));
    expect(result, isNull);
    expect(
      terminal.output,
      contains('Remote connections unavailable: profile file is damaged'),
    );
  });
}

class _DamagedRemote implements ProjectRemote {
  @override
  List<ProjectRemoteConnection> connections() =>
      throw const FormatException('profile file is damaged');

  @override
  String? activeConnection() =>
      throw const FormatException('profile file is damaged');

  @override
  Future<List<ProjectRemoteServer>> servers(String connection) =>
      throw UnimplementedError();

  @override
  Future<ProjectRemoteServer> resolveServer(
    String connection,
    String selector,
  ) => throw UnimplementedError();

  @override
  Future<PterodactylUploadResult> upload({
    required String connection,
    required String server,
    required List<File> jars,
    required String directory,
    required bool restart,
  }) => throw UnimplementedError();
}

const TermEvent _tab = TermEvent(TermEventKind.tab);
const TermEvent _enter = TermEvent(TermEventKind.enter);
const TermEvent _escape = TermEvent(TermEventKind.escape);
const TermEvent _left = TermEvent(TermEventKind.arrowLeft);
const TermEvent _right = TermEvent(TermEventKind.arrowRight);

TermEvent _char(String value) => TermEvent(TermEventKind.char, char: value);

List<TermEvent> _text(String value) => <TermEvent>[
  for (int rune in value.runes) _char(String.fromCharCode(rune)),
];

List<TermEvent> _edit(String value, {String previous = ''}) => <TermEvent>[
  _enter,
  const TermEvent(TermEventKind.end),
  for (int index = 0; index < previous.length; index++)
    const TermEvent(TermEventKind.backspace),
  ..._text(value),
  _enter,
];

const Map<String, Object?> _exports = <String, Object?>{
  'name': 'exports',
  'kind': 'directory',
  'path': '/tmp/example-exports',
  'platform': 'plugin',
  'minecraft': '26.3',
};

const List<String> _savedArguments = <String>[
  'destination',
  'exports',
  '--path',
  '/tmp/example-exports',
  '--platform',
  'plugin',
  '--mc',
  '26.3',
];

Future<_Outcome> _run(
  List<TermEvent> events, {
  List<Map<String, Object?>> destinations = const <Map<String, Object?>>[
    _exports,
  ],
  bool newDestination = false,
  bool canDeliver = false,
  int columns = 80,
  int lines = 24,
  MonitorTheme? theme,
  ProjectDirectoryPicker? directoryPicker,
  List<ProjectRemoteConnection> connections = const <ProjectRemoteConnection>[],
  ProjectServerPicker? pickServer,
  List<Machine> machines = const <Machine>[],
  Duration gap = Duration.zero,
}) async {
  _Terminal terminal = _Terminal(columns: columns, lines: lines, gap: gap)
    ..input.addAll(events);
  Future<ProjectDestinationEdit?> running = ProjectDestinationEditor(
    destinations: destinations,
    newDestination: newDestination,
    canDeliver: canDeliver,
    terminal: terminal,
    theme: theme ?? MonitorTheme.plainAscii(),
    directoryPicker: directoryPicker,
    connections: connections,
    activeConnection: connections.firstOrNull?.id,
    pickServer: pickServer,
    machines: machines,
  ).run();
  try {
    return _Outcome(
      await running.timeout(const Duration(seconds: 5)),
      terminal,
    );
  } finally {
    terminal.input.add(const TermEvent(TermEventKind.ctrlC));
    await running;
  }
}

class _Outcome {
  const _Outcome(this.result, this.terminal);

  final ProjectDestinationEdit? result;
  final _Terminal terminal;
}

class _Terminal implements ProjectTerminal {
  _Terminal({
    required this.columns,
    required this.lines,
    this.gap = Duration.zero,
  });

  /// The time that passes between two events.
  final Duration gap;
  final Stopwatch _sinceEvent = Stopwatch()..start();
  final Queue<TermEvent> input = Queue<TermEvent>();
  final List<String> frames = <String>[];
  int activations = 0;
  int restores = 0;

  String get output => frames.map(Ansi.strip).join();

  @override
  bool get hasTerminal => true;
  @override
  final int columns;
  @override
  final int lines;
  @override
  void activate() => activations++;
  @override
  TermEvent? readEventTimeout(Duration timeout) {
    if (input.isEmpty || _sinceEvent.elapsed < gap) return null;
    _sinceEvent.reset();
    return input.removeFirst();
  }

  @override
  void write(String text) => frames.add(text);
  @override
  void restore() => restores++;
}
