import 'dart:async';
import 'dart:collection';

import 'package:multiplexor/services/app_header.dart';
import 'package:multiplexor/services/projects/project_build_limits.dart';
import 'package:multiplexor/services/projects/project_dashboard.dart';
import 'package:multiplexor/services/projects/project_dashboard_prompts.dart';
import 'package:multiplexor/services/projects/project_dashboard_selection.dart';
import 'package:multiplexor/services/projects/project_terminal.dart';
import 'package:multiplexor/utils/terminal/ansi.dart';
import 'package:multiplexor/utils/terminal/space.dart';
import 'package:multiplexor/utils/terminal/term_events.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/test.dart';

void main() {
  test('the Space menu picks the shared scene', () async {
    final _Terminal terminal = _Terminal();
    final SpaceBackground space = SpaceBackground()..scene = SpaceScene.off;
    final List<ProjectDashboardSelection> selections =
        <ProjectDashboardSelection>[];
    final Future<AppTab?> running = _start(
      _screen(
        terminal,
        space: space,
        theme: _rich,
        prompt: (action, selection) async {
          selections.add(selection);
          return null;
        },
      ),
      terminal,
    );
    await _until(() => Ansi.strip(terminal.output).contains('Space ▾'));
    // The menu opens on the current scene, so the next one is a row down.
    for (final SpaceScene scene in SpaceScene.values) {
      final ProjectDashboardSelection result =
          await _capture(terminal, selections, <TermEvent>[
            ..._click(1, 93),
            TermEvent(
              scene == SpaceScene.values.first
                  ? TermEventKind.home
                  : TermEventKind.arrowDown,
            ),
            const TermEvent(TermEventKind.enter),
          ]);
      expect(space.scene, scene);
      expect(result.space, same(space));
      expect(result.checkedTargets, isEmpty);
    }
    expect(Ansi.strip(terminal.output), contains('✓ Off'));
    terminal.input.add(const TermEvent(TermEventKind.escape));
    await running;
  });

  test('the Space menu clears the backdrop of the Projects page', () async {
    final _Terminal terminal = _Terminal();
    final SpaceBackground space = SpaceBackground()..scene = SpaceScene.off;
    final List<ProjectDashboardSelection> selections =
        <ProjectDashboardSelection>[];
    final Future<AppTab?> running = _start(
      _screen(
        terminal,
        space: space,
        theme: _rich,
        prompt: (action, selection) async {
          selections.add(selection);
          return null;
        },
      ),
      terminal,
    );
    await _until(() => Ansi.strip(terminal.output).contains('Space ▾'));
    expect(terminal.output, contains(_rich.canvas));
    // Off is the last scene; Animated below it does nothing without one.
    await _capture(terminal, selections, <TermEvent>[
      ..._click(1, 93),
      const TermEvent(TermEventKind.arrowDown),
      const TermEvent(TermEventKind.enter),
    ]);
    expect(space.transparent, isTrue);
    String header() => terminal.output
        .split('\x1b[?2026h')
        .lastWhere((String frame) => Ansi.strip(frame).contains('Space ▾'));
    await _until(() => !header().contains(_rich.canvas));
    terminal.input.add(const TermEvent(TermEventKind.escape));
    await running;
  });

  group('tabs', () {
    Future<AppTab?> leave(
      List<TermEvent> events, {
      bool tabs = true,
      String? click,
    }) async {
      final _Terminal terminal = _Terminal();
      final Future<AppTab?> running = _screen(terminal, tabs: tabs).run();
      await _until(() => terminal.output.contains('Iris'));
      terminal.input.addAll(events);
      if (click != null) {
        final int row = terminal.screen.indexWhere(
          (String line) => line.contains(click),
        );
        terminal.input.addAll(
          _click(row + 1, terminal.screen[row].indexOf(click) + 1),
        );
      }
      await _until(() => terminal.input.isEmpty);
      terminal.input.add(const TermEvent(TermEventKind.escape));
      return running;
    }

    test('keys and clicks name the view to show next', () async {
      const TermEvent one = TermEvent(TermEventKind.char, char: '1');
      const TermEvent two = TermEvent(TermEventKind.char, char: '2');
      const TermEvent tab = TermEvent(TermEventKind.tab);
      const TermEvent back = TermEvent(TermEventKind.tab, shift: true);
      expect(await leave(const <TermEvent>[one]), AppTab.local);
      expect(await leave(const <TermEvent>[two]), AppTab.remote);
      expect(await leave(const <TermEvent>[tab]), AppTab.local);
      expect(await leave(const <TermEvent>[back]), AppTab.remote);
      expect(await leave(const <TermEvent>[], click: 'Local'), AppTab.local);
      expect(await leave(const <TermEvent>[], click: 'Remote'), AppTab.remote);
    });

    test('the Projects tab stays and leaving names no view', () async {
      const TermEvent three = TermEvent(TermEventKind.char, char: '3');
      expect(await leave(const <TermEvent>[three]), isNull);
      expect(await leave(const <TermEvent>[], click: 'Projects'), isNull);
      expect(
        await leave(const <TermEvent>[
          TermEvent(TermEventKind.char, char: 'q'),
        ]),
        isNull,
      );
    });

    test('without the other views their keys do nothing', () async {
      expect(
        await leave(const <TermEvent>[
          TermEvent(TermEventKind.char, char: '1'),
          TermEvent(TermEventKind.tab),
        ], tabs: false),
        isNull,
      );
    });

    test('they work over the full log too', () async {
      final _Terminal terminal = _Terminal();
      final Future<AppTab?> running = _screen(
        terminal,
        tabs: true,
        fullLogReader: (String path) async => <String>['whole $path'],
        prompt: (action, selection) async => const <String>['log'],
      ).run();
      terminal.input.addAll(const <TermEvent>[
        TermEvent(TermEventKind.arrowRight),
        TermEvent(TermEventKind.arrowDown),
        TermEvent(TermEventKind.char, char: 'l'),
      ]);
      await _until(() => terminal.output.contains('whole /bukkit.log'));
      terminal.input.add(const TermEvent(TermEventKind.char, char: '2'));
      expect(await running, AppTab.remote);
    });
  });

  group('the actions menu', () {
    late _Terminal terminal;
    late List<ProjectDashboardAction> actions;
    late Future<AppTab?> running;
    setUp(() {
      terminal = _Terminal()..columns = 80;
      actions = <ProjectDashboardAction>[];
      running = _start(
        _screen(
          terminal,
          prompt: (action, selection) async {
            actions.add(action);
            return null;
          },
        ),
        terminal,
      );
    });

    Future<void> leave() async {
      terminal.input.add(const TermEvent(TermEventKind.escape));
      expect(await running, isNull);
    }

    test(
      'opens from m, More and Enter on a target, and Esc closes it',
      () async {
        for (final List<TermEvent> open in <List<TermEvent>>[
          const <TermEvent>[TermEvent(TermEventKind.char, char: 'm')],
          _click(terminal.rowOf('More'), terminal.colOf('More')),
          const <TermEvent>[
            TermEvent(TermEventKind.arrowRight),
            TermEvent(TermEventKind.arrowDown),
            TermEvent(TermEventKind.enter),
          ],
        ]) {
          terminal.clear();
          terminal.input.addAll(open);
          await _until(() => terminal.output.contains('Build options'));
          terminal.clear();
          terminal.input.add(const TermEvent(TermEventKind.escape));
          await _until(() => terminal.output.contains('PROJECTS'));
        }
        expect(actions, isEmpty);
        expect(terminal.restores, 0);
        await leave();
      },
    );

    test('a right click opens it at the row and a choice acts on it', () async {
      terminal.input.add(const TermEvent(TermEventKind.arrowRight));
      await _until(() => terminal.rowOf('[ ] fabric') > 0);
      final int row = terminal.rowOf('[ ] fabric');
      terminal.input.addAll(<TermEvent>[
        TermEvent(TermEventKind.mouseDown, row: row, col: 20, button: 2),
        TermEvent(TermEventKind.mouseUp, row: row, col: 20, button: 2),
      ]);
      await _until(() => terminal.output.contains('Build Iris fabric'));
      final int build = terminal.screen.indexWhere(
        (String line) => line.contains('Build Iris fabric'),
      );
      expect(terminal.screen[build].indexOf('Build Iris fabric'), 23);
      expect(actions, isEmpty);
      terminal.input.addAll(_click(build + 1, 36));
      await _until(() => actions.isNotEmpty);
      expect(actions, <ProjectDashboardAction>[ProjectDashboardAction.build]);
      await leave();
    });

    test('a right click on another row moves it there', () async {
      terminal.input.add(const TermEvent(TermEventKind.arrowRight));
      await _until(() => terminal.rowOf('[ ] fabric') > 0);
      final int first = terminal.rowOf('[ ] bukkit');
      terminal.input.add(
        TermEvent(TermEventKind.mouseDown, row: first, col: 70, button: 2),
      );
      await _until(() => terminal.output.contains('Build Iris bukkit'));
      terminal.input.add(
        TermEvent(TermEventKind.mouseDown, row: first + 1, col: 4, button: 2),
      );
      await _until(() => terminal.output.contains('Build Iris fabric'));
      terminal.input.add(const TermEvent(TermEventKind.escape));
      await leave();
      expect(actions, isEmpty);
    });

    test('its switches are the chips', () async {
      await _until(() => terminal.output.contains('u o Reuse'));
      terminal.input.addAll(const <TermEvent>[
        TermEvent(TermEventKind.char, char: 'm'),
        TermEvent(TermEventKind.char, char: 'u'),
      ]);
      await _until(() => terminal.screen.join().contains('u * Reuse'));
      final String title = terminal.screen.firstWhere(
        (String line) => line.contains('PROJECTS / '),
      );
      terminal.input.addAll(
        _click(terminal.screen.indexOf(title) + 1, title.indexOf('Tests') + 1),
      );
      await _until(() => terminal.screen.join().contains('T o Tests'));
      expect(actions, isEmpty);
      await leave();
    });
  });

  test('pointer moves draw only when they reach something else', () async {
    final _Terminal terminal = _Terminal()..columns = 80;
    final Future<AppTab?> running = _start(
      _screen(
        terminal,
        theme: _rich,
        space: SpaceBackground()..scene = SpaceScene.off,
        loadStatus: () => <String, Object?>{'runs': <Object?>[]},
      ),
      terminal,
    );
    TermEvent at(int row, int col) =>
        TermEvent(TermEventKind.mouseMove, row: row, col: col, button: 3);
    Future<int> drawn(List<TermEvent> events) async {
      await Future<void>.delayed(const Duration(milliseconds: 40));
      final int before = terminal.writes;
      terminal.input.addAll(events);
      await _until(() => terminal.input.isEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      return terminal.writes - before;
    }

    await _until(() => terminal.output.contains('Iris'));
    final int row = terminal.rowOf('Build');
    final int build = terminal.colOf('Build');
    expect(await drawn(<TermEvent>[at(row, build)]), 1);
    expect(terminal.output, contains(_rich.selectionBar));
    expect(await drawn(<TermEvent>[at(row, build + 1), at(row, build + 2)]), 0);
    expect(await drawn(<TermEvent>[at(row, terminal.colOf('More'))]), 1);
    // A key takes the highlight away.
    expect(await drawn(const <TermEvent>[TermEvent(TermEventKind.end)]), 1);
    expect(await drawn(<TermEvent>[at(terminal.lines - 4, 79)]), 0);
    terminal.input.add(const TermEvent(TermEventKind.escape));
    await running;
  });

  test(
    'navigation and detach work while a command is being submitted',
    () async {
      _Terminal terminal = _Terminal();
      Completer<int> command = Completer<int>();
      List<List<String>> calls = <List<String>>[];
      List<String> reads = <String>[];
      Future<void> running = _screen(
        terminal,
        command:
            (
              List<String> args, {
              required void Function(String) output,
              required void Function(String) error,
            }) {
              calls.add(args);
              return command.future;
            },
        prompt:
            (
              ProjectDashboardAction action,
              ProjectDashboardSelection selection,
            ) async => <String>[
              'build',
              selection.row!.project,
              '--target',
              selection.row!.target,
            ],
        logReader: (String path, int count) async {
          reads.add(path);
          return <String>['Output $path'];
        },
      ).run();
      await _until(() => terminal.output.contains('Iris'));
      terminal.input.add(const TermEvent(TermEventKind.arrowRight));
      terminal.input.add(const TermEvent(TermEventKind.arrowDown));
      terminal.input.add(const TermEvent(TermEventKind.char, char: 'b'));
      await _until(() => calls.isNotEmpty);
      terminal.input.add(const TermEvent(TermEventKind.arrowDown));
      await _until(() => reads.contains('/fabric.log'));
      terminal.input.add(const TermEvent(TermEventKind.char, char: 'q'));
      await running;
      expect(calls, <List<String>>[
        <String>['build', 'iris', '--target', 'bukkit'],
      ]);
      expect(terminal.output, contains('Output /fabric.log'));
      expect(terminal.output, contains('\r\n'));
      expect(RegExp(r'(?<!\r)\n').hasMatch(terminal.output), isFalse);
      expect(command.isCompleted, isFalse);
      command.complete(0);
      expect(terminal.restores, greaterThan(0));
    },
  );

  test('state capture failures preserve rows and recover in place', () async {
    _Terminal terminal = _Terminal();
    bool fail = false;
    Future<void> running = _screen(
      terminal,
      loadStatus: () {
        if (fail) throw StateError('manifest temporarily unavailable');
        return _status;
      },
    ).run();
    await _until(() => terminal.output.contains('Iris'));
    fail = true;
    await _until(() => terminal.output.contains('STALE:'));
    fail = false;
    await _until(() => terminal.output.contains('Project state refreshed.'));
    terminal.input.add(const TermEvent(TermEventKind.escape));
    await running;
    expect(terminal.restores, 1);
  });

  test('cancel is dispatched only when the prompt confirms it', () async {
    _Terminal terminal = _Terminal();
    List<List<String>> calls = <List<String>>[];
    int prompts = 0;
    Future<void> running = _screen(
      terminal,
      command:
          (
            List<String> args, {
            required void Function(String) output,
            required void Function(String) error,
          }) async {
            calls.add(args);
            return 0;
          },
      prompt:
          (
            ProjectDashboardAction action,
            ProjectDashboardSelection selection,
          ) async {
            expect(action, ProjectDashboardAction.cancel);
            prompts++;
            return prompts == 1
                ? null
                : <String>['cancel', selection.run!['id']! as String];
          },
    ).run();
    terminal.input.add(const TermEvent(TermEventKind.char, char: 'c'));
    await _until(() => prompts == 1);
    expect(calls, isEmpty);
    terminal.input.add(const TermEvent(TermEventKind.char, char: 'c'));
    await _until(() => calls.length == 1);
    terminal.input.add(const TermEvent(TermEventKind.ctrlC));
    await running;
    expect(calls.single, <String>['cancel', 'run-1']);
  });

  test('mouse selects targets without activating the log pane', () async {
    _Terminal terminal = _Terminal()..columns = 140;
    List<String> selections = <String>[];
    Future<void> running = _screen(
      terminal,
      prompt:
          (
            ProjectDashboardAction action,
            ProjectDashboardSelection selection,
          ) async {
            selections.add(selection.row!.key);
            return null;
          },
    ).run();
    terminal.input.add(const TermEvent(TermEventKind.arrowRight));
    terminal.input.add(
      const TermEvent(TermEventKind.mouseDown, row: 11, col: 110),
    );
    terminal.input.add(
      const TermEvent(TermEventKind.mouseDown, row: 11, col: 15),
    );
    terminal.input.add(const TermEvent(TermEventKind.char, char: 'b'));
    await _until(() => selections.isNotEmpty);
    terminal.input.add(const TermEvent(TermEventKind.escape));
    await running;
    expect(selections, <String>['iris:fabric']);
  });

  test(
    'Back button exits on release and restores narrow and wide terminals',
    () async {
      for (int width in <int>[48, 80]) {
        _Terminal terminal = _Terminal()..columns = width;
        Future<void> running = _start(_screen(terminal), terminal);
        await _until(() => terminal.output.contains('Back'));
        final int row = terminal.rowOf('Back');
        final int col = terminal.colOf('Back');
        terminal.input.add(
          TermEvent(TermEventKind.mouseDown, row: row, col: col),
        );
        await _until(() => terminal.input.isEmpty);
        expect(terminal.restores, 0);
        terminal.input.add(
          TermEvent(TermEventKind.mouseUp, row: row, col: col),
        );
        await running.timeout(const Duration(seconds: 3));
        expect(terminal.restores, 1);
      }
    },
  );

  test(
    'action buttons open their prompts after matching left release',
    () async {
      _Terminal terminal = _Terminal()..columns = 80;
      List<ProjectDashboardAction> actions = <ProjectDashboardAction>[];
      Future<void> running = _start(
        _screen(
          terminal,
          prompt:
              (
                ProjectDashboardAction action,
                ProjectDashboardSelection selection,
              ) async {
                actions.add(action);
                return null;
              },
        ),
        terminal,
      );
      await _until(() => terminal.output.contains('More'));
      final [TermEvent down, TermEvent up] = _click(
        terminal.rowOf('b  Build'),
        terminal.colOf('b  Build'),
      );
      terminal.input.add(down);
      await _until(() => terminal.input.isEmpty);
      expect(actions, isEmpty);
      terminal.input.add(up);
      await _until(() => actions.length == 1);
      expect(actions.last, ProjectDashboardAction.build);
      for (final (key, action) in [
        ('p', ProjectDashboardAction.limits),
        ('o', ProjectDashboardAction.locations),
        ('i', ProjectDashboardAction.setup),
      ]) {
        final count = actions.length;
        terminal.input.add(TermEvent(TermEventKind.char, char: key));
        await _until(() => actions.length == count + 1);
        expect(actions.last, action);
      }
      terminal.input.add(const TermEvent(TermEventKind.escape));
      await running;
    },
  );

  test(
    'More is visible and conversion opens by shortcut at 48 columns',
    () async {
      _Terminal terminal = _Terminal()
        ..columns = 48
        ..lines = 14;
      List<ProjectDashboardAction> actions = <ProjectDashboardAction>[];
      Future<void> running = _start(
        _screen(
          terminal,
          prompt:
              (
                ProjectDashboardAction action,
                ProjectDashboardSelection selection,
              ) async {
                actions.add(action);
                return null;
              },
        ),
        terminal,
      );
      await _until(() => terminal.output.contains('More'));
      terminal.input.add(const TermEvent(TermEventKind.char, char: 'i'));
      await _until(() => actions.isNotEmpty);
      expect(actions.single, ProjectDashboardAction.setup);
      terminal.input.add(const TermEvent(TermEventKind.escape));
      await running;
    },
  );

  test(
    'dragging away and unmatched releases do not activate action buttons',
    () async {
      _Terminal terminal = _Terminal()..columns = 80;
      List<ProjectDashboardAction> actions = <ProjectDashboardAction>[];
      Future<void> running = _start(
        _screen(
          terminal,
          prompt:
              (
                ProjectDashboardAction action,
                ProjectDashboardSelection selection,
              ) async {
                actions.add(action);
                return null;
              },
        ),
        terminal,
      );
      await _until(() => terminal.output.contains('More'));
      int row = terminal.lines - 1;
      for (List<TermEvent> gesture in <List<TermEvent>>[
        <TermEvent>[TermEvent(TermEventKind.mouseUp, row: row, col: 15)],
        <TermEvent>[
          TermEvent(TermEventKind.mouseDown, row: row, col: 15),
          TermEvent(TermEventKind.mouseUp, row: row - 1, col: 15),
        ],
        <TermEvent>[
          TermEvent(TermEventKind.mouseDown, row: row, col: 15),
          TermEvent(TermEventKind.mouseUp, row: row, col: 27),
        ],
        <TermEvent>[
          TermEvent(TermEventKind.mouseDown, row: row, col: 15, button: 2),
          TermEvent(TermEventKind.mouseUp, row: row, col: 15, button: 2),
        ],
        <TermEvent>[
          TermEvent(TermEventKind.mouseDown, row: row, col: 3),
          TermEvent(TermEventKind.mouseUp, row: row, col: 80),
        ],
      ]) {
        terminal.input.addAll(gesture);
        terminal.input.add(const TermEvent(TermEventKind.char, char: 'B'));
        int count = actions.length;
        await _until(() => actions.length > count);
        expect(actions.length, count + 1);
        expect(actions.last, ProjectDashboardAction.buildMenu);
      }
      terminal.input.add(const TermEvent(TermEventKind.escape));
      await running;
    },
  );

  test(
    'project and target checkboxes support partial and mixed-project builds',
    () async {
      _Terminal terminal = _Terminal();
      List<ProjectDashboardSelection> selections =
          <ProjectDashboardSelection>[];
      Future<void> running = _start(
        _screen(
          terminal,
          loadCatalog: () => <Map<String, Object?>>[..._catalog, _wormholes],
          prompt:
              (
                ProjectDashboardAction action,
                ProjectDashboardSelection selection,
              ) async {
                selections.add(selection);
                return null;
              },
        ),
        terminal,
      );
      ProjectDashboardSelection wholeProject = await _capture(
        terminal,
        selections,
        <TermEvent>[const TermEvent(TermEventKind.char, char: ' ')],
      );
      expect(wholeProject.node!.key, 'iris:');
      expect(wholeProject.row, isNull);
      expect(wholeProject.checkedTargets, <String>[
        'iris:bukkit',
        'iris:fabric',
      ]);

      ProjectDashboardSelection partial =
          await _capture(terminal, selections, <TermEvent>[
            const TermEvent(TermEventKind.arrowRight),
            const TermEvent(TermEventKind.arrowDown),
            const TermEvent(TermEventKind.char, char: 'v'),
          ]);
      expect(partial.node!.key, 'iris:bukkit');
      expect(partial.checkedTargets, <String>['iris:fabric']);

      terminal.input.addAll(<TermEvent>[
        const TermEvent(TermEventKind.end),
        const TermEvent(TermEventKind.arrowLeft),
        const TermEvent(TermEventKind.char, char: ' '),
        const TermEvent(TermEventKind.char, char: 'b'),
      ]);
      await _until(() => selections.length == 3);
      expect(selections.last.node!.key, 'wormholes:');
      expect(selections.last.checkedTargets, <String>[
        'iris:fabric',
        'wormholes:bukkit',
        'wormholes:forge',
      ]);
      expect(selections.last.limits.toJson(), <String, Object?>{
        'schema': 1,
        'jobs': 3,
        'memoryMiB': 12288,
        'workers': 6,
        'cacheGiB': 40,
      });
      terminal.input.add(const TermEvent(TermEventKind.escape));
      await running;
    },
  );

  test(
    'arrows traverse parents and collapse without losing checked children',
    () async {
      _Terminal terminal = _Terminal();
      List<ProjectDashboardSelection> selections =
          <ProjectDashboardSelection>[];
      Future<void> running = _start(
        _screen(
          terminal,
          loadCatalog: () => <Map<String, Object?>>[..._catalog, _wormholes],
          prompt:
              (
                ProjectDashboardAction action,
                ProjectDashboardSelection selection,
              ) async {
                selections.add(selection);
                return null;
              },
        ),
        terminal,
      );
      ProjectDashboardSelection collapsed =
          await _capture(terminal, selections, <TermEvent>[
            const TermEvent(TermEventKind.char, char: ' '),
            const TermEvent(TermEventKind.arrowLeft),
          ]);
      expect(collapsed.node!.key, 'iris:');
      expect(collapsed.node!.expanded, isFalse);
      expect(collapsed.checkedTargets, <String>['iris:bukkit', 'iris:fabric']);
      ProjectDashboardSelection nextProject = await _capture(
        terminal,
        selections,
        <TermEvent>[const TermEvent(TermEventKind.arrowDown)],
      );
      expect(nextProject.node!.key, 'wormholes:');
      ProjectDashboardSelection expanded =
          await _capture(terminal, selections, <TermEvent>[
            const TermEvent(TermEventKind.home),
            const TermEvent(TermEventKind.arrowRight),
          ]);
      expect(expanded.node!.key, 'iris:');
      expect(expanded.node!.expanded, isTrue);
      ProjectDashboardSelection child = await _capture(
        terminal,
        selections,
        <TermEvent>[const TermEvent(TermEventKind.arrowRight)],
      );
      expect(child.row!.key, 'iris:bukkit');
      ProjectDashboardSelection parent = await _capture(
        terminal,
        selections,
        <TermEvent>[const TermEvent(TermEventKind.arrowLeft)],
      );
      expect(parent.node!.key, 'iris:');
      expect(parent.node!.expanded, isTrue);
      terminal.input.add(const TermEvent(TermEventKind.escape));
      await running;
    },
  );

  test(
    'all includes collapsed and offscreen targets and clear removes them',
    () async {
      _Terminal terminal = _Terminal()
        ..columns = 48
        ..lines = 14;
      List<Map<String, Object?>> catalog = <Map<String, Object?>>[
        ..._catalog,
        _wormholes,
        for (int index = 0; index < 12; index++)
          <String, Object?>{
            'id': 'project-$index',
            'name': 'Project $index',
            'targets': <Object?>[
              <String, Object?>{'id': 'jar'},
            ],
          },
      ];
      List<ProjectDashboardSelection> selections =
          <ProjectDashboardSelection>[];
      Future<void> running = _start(
        _screen(
          terminal,
          loadCatalog: () => catalog,
          prompt:
              (
                ProjectDashboardAction action,
                ProjectDashboardSelection selection,
              ) async {
                selections.add(selection);
                return null;
              },
        ),
        terminal,
      );
      ProjectDashboardSelection all =
          await _capture(terminal, selections, <TermEvent>[
            const TermEvent(TermEventKind.arrowLeft),
            const TermEvent(TermEventKind.char, char: 'a'),
          ]);
      expect(all.checkedTargets, <String>[
        'iris:bukkit',
        'iris:fabric',
        'wormholes:bukkit',
        'wormholes:forge',
        for (int index = 0; index < 12; index++) 'project-$index:jar',
      ]);
      ProjectDashboardSelection repeated = await _capture(
        terminal,
        selections,
        <TermEvent>[const TermEvent(TermEventKind.char, char: 'a')],
      );
      expect(repeated.checkedTargets, all.checkedTargets);
      ProjectDashboardSelection cleared = await _capture(
        terminal,
        selections,
        <TermEvent>[const TermEvent(TermEventKind.char, char: 'x')],
      );
      expect(cleared.checkedTargets, isEmpty);
      terminal.input.add(const TermEvent(TermEventKind.escape));
      await running;
    },
  );

  test(
    'checks follow target identities across reorder and prune removed targets',
    () async {
      _Terminal terminal = _Terminal();
      List<Map<String, Object?>> catalog = <Map<String, Object?>>[
        ..._catalog,
        _wormholes,
      ];
      List<ProjectDashboardSelection> selections =
          <ProjectDashboardSelection>[];
      Future<void> running = _start(
        _screen(
          terminal,
          loadCatalog: () => catalog,
          prompt:
              (
                ProjectDashboardAction action,
                ProjectDashboardSelection selection,
              ) async {
                selections.add(selection);
                return null;
              },
        ),
        terminal,
      );
      await _capture(terminal, selections, <TermEvent>[
        const TermEvent(TermEventKind.char, char: 'a'),
        const TermEvent(TermEventKind.arrowRight),
        const TermEvent(TermEventKind.arrowDown),
      ]);
      catalog = <Map<String, Object?>>[
        _wormholes,
        <String, Object?>{
          'id': 'iris',
          'name': 'Iris',
          'targets': <Object?>[
            <String, Object?>{'id': 'fabric'},
            <String, Object?>{'id': 'bukkit'},
            <String, Object?>{'id': 'neoforge'},
          ],
        },
      ];
      ProjectDashboardSelection reordered = await _capture(
        terminal,
        selections,
        <TermEvent>[const TermEvent(TermEventKind.char, char: 'R')],
      );
      expect(reordered.row!.key, 'iris:bukkit');
      expect(reordered.checkedTargets, <String>[
        'wormholes:bukkit',
        'wormholes:forge',
        'iris:fabric',
        'iris:bukkit',
      ]);
      catalog = <Map<String, Object?>>[
        _wormholes,
        <String, Object?>{
          'id': 'iris',
          'name': 'Iris',
          'targets': <Object?>[
            <String, Object?>{'id': 'bukkit'},
          ],
        },
      ];
      ProjectDashboardSelection removed = await _capture(
        terminal,
        selections,
        <TermEvent>[const TermEvent(TermEventKind.char, char: 'R')],
      );
      expect(removed.checkedTargets, <String>[
        'wormholes:bukkit',
        'wormholes:forge',
        'iris:bukkit',
      ]);
      expect(removed.node!.key, 'iris:bukkit');
      catalog = <Map<String, Object?>>[];
      ProjectDashboardSelection history =
          await _capture(terminal, selections, <TermEvent>[
            const TermEvent(TermEventKind.char, char: 'R'),
            const TermEvent(TermEventKind.char, char: 'a'),
            const TermEvent(TermEventKind.char, char: ' '),
          ]);
      expect(history.checkedTargets, isEmpty);
      expect(history.row!.registered, isFalse);
      terminal.input.add(const TermEvent(TermEventKind.escape));
      await running;
    },
  );

  test('checks survive stale status and switching run history', () async {
    _Terminal terminal = _Terminal();
    bool failStatus = false;
    List<ProjectDashboardSelection> selections = <ProjectDashboardSelection>[];
    Future<void> running = _start(
      _screen(
        terminal,
        loadStatus: () {
          if (failStatus) throw StateError('Temporarily unreadable');
          return <String, Object?>{
            'runs': <Object?>[
              ..._status['runs']! as List<Object?>,
              <String, Object?>{
                'id': 'run-old',
                'status': 'succeeded',
                'jobs': <Object?>[],
              },
            ],
          };
        },
        prompt:
            (
              ProjectDashboardAction action,
              ProjectDashboardSelection selection,
            ) async {
              selections.add(selection);
              return action == ProjectDashboardAction.history
                  ? <String>['view', 'run-old']
                  : null;
            },
      ),
      terminal,
    );
    await _capture(terminal, selections, <TermEvent>[
      const TermEvent(TermEventKind.char, char: ' '),
    ]);
    failStatus = true;
    ProjectDashboardSelection stale = await _capture(
      terminal,
      selections,
      <TermEvent>[const TermEvent(TermEventKind.char, char: 'R')],
    );
    expect(terminal.output, contains('STALE:'));
    expect(stale.checkedTargets, <String>['iris:bukkit', 'iris:fabric']);
    failStatus = false;
    ProjectDashboardSelection older = await _capture(
      terminal,
      selections,
      <TermEvent>[const TermEvent(TermEventKind.char, char: 'h')],
    );
    expect(older.run!['id'], 'run-old');
    expect(older.checkedTargets, <String>['iris:bukkit', 'iris:fabric']);
    final latest = await _capture(terminal, selections, [
      const TermEvent(TermEventKind.escape),
    ]);
    expect(latest.run!['id'], 'run-1');
    expect(latest.checkedTargets, older.checkedTargets);
    terminal.input.add(const TermEvent(TermEventKind.escape));
    await running;
  });

  test(
    'empty catalogs and history targets do not create checked builds',
    () async {
      for (Map<String, Object?> status in <Map<String, Object?>>[
        <String, Object?>{'runs': <Object?>[]},
        _status,
      ]) {
        _Terminal terminal = _Terminal();
        List<ProjectDashboardSelection> selections =
            <ProjectDashboardSelection>[];
        Future<void> running = _start(
          _screen(
            terminal,
            loadCatalog: () => <Map<String, Object?>>[],
            loadStatus: () => status,
            prompt:
                (
                  ProjectDashboardAction action,
                  ProjectDashboardSelection selection,
                ) async {
                  selections.add(selection);
                  return null;
                },
          ),
          terminal,
        );
        ProjectDashboardSelection selection =
            await _capture(terminal, selections, <TermEvent>[
              const TermEvent(TermEventKind.char, char: 'a'),
              const TermEvent(TermEventKind.char, char: ' '),
              const TermEvent(TermEventKind.char, char: 'v'),
            ]);
        expect(selection.checkedTargets, isEmpty);
        expect(selection.registered, isFalse);
        terminal.input.add(const TermEvent(TermEventKind.escape));
        await running;
      }
    },
  );

  test(
    'library-only projects stay out of builds while their run history remains read-only',
    () async {
      _Terminal terminal = _Terminal();
      List<ProjectDashboardSelection> selections =
          <ProjectDashboardSelection>[];
      List<Map<String, Object?>> catalog = <Map<String, Object?>>[
        <String, Object?>{
          'id': 'volmlib',
          'name': 'VolmLib',
          'targets': <Object?>[
            for (String target in <String>['shared', 'native'])
              <String, Object?>{
                'id': target,
                'artifacts': <Object?>[
                  <String, Object?>{'role': 'library'},
                ],
              },
          ],
        },
        <String, Object?>{
          'id': 'mixed',
          'name': 'Mixed',
          'targets': <Object?>[
            <String, Object?>{
              'id': 'bukkit',
              'artifacts': <Object?>[
                <String, Object?>{'role': 'runtime'},
              ],
            },
            <String, Object?>{
              'id': 'api',
              'artifacts': <Object?>[
                <String, Object?>{'role': 'library'},
              ],
            },
          ],
        },
      ];
      Map<String, Object?> status = <String, Object?>{'runs': <Object?>[]};
      Future<void> running = _start(
        _screen(
          terminal,
          loadCatalog: () => catalog,
          loadStatus: () => status,
          prompt:
              (
                ProjectDashboardAction action,
                ProjectDashboardSelection selection,
              ) async {
                selections.add(selection);
                return null;
              },
        ),
        terminal,
      );
      ProjectDashboardSelection selectable =
          await _capture(terminal, selections, <TermEvent>[
            const TermEvent(TermEventKind.char, char: 'a'),
            const TermEvent(TermEventKind.end),
          ]);
      expect(selectable.node!.key, 'mixed:');
      expect(selectable.registered, isTrue);
      expect(
        selectable.catalog.map((Map<String, Object?> p) => p['id']),
        <String>['mixed'],
      );
      expect(selectable.checkedTargets, <String>['mixed:bukkit', 'mixed:api']);
      expect(terminal.output, isNot(contains('VolmLib')));

      for (String state in <String>['running', 'succeeded']) {
        status = <String, Object?>{
          'runs': <Object?>[
            <String, Object?>{
              'id': 'run-library',
              'status': state,
              'jobs': <Object?>[
                <String, Object?>{
                  'key': 'volmlib:shared',
                  'project': 'volmlib',
                  'target': 'shared',
                  'status': state,
                },
              ],
            },
          ],
        };
        ProjectDashboardSelection history =
            await _capture(terminal, selections, <TermEvent>[
              const TermEvent(TermEventKind.char, char: 'R'),
              const TermEvent(TermEventKind.end),
              const TermEvent(TermEventKind.char, char: 'a'),
              const TermEvent(TermEventKind.char, char: ' '),
              const TermEvent(TermEventKind.char, char: 'v'),
            ]);
        expect(history.row!.key, 'volmlib:shared');
        expect(history.projectName, 'VolmLib');
        expect(history.row!.status, state);
        expect(history.row!.registered, isFalse);
        expect(history.registered, isFalse);
        expect(history.checkedTargets, <String>['mixed:bukkit', 'mixed:api']);
        expect(
          history.catalog.map((Map<String, Object?> p) => p['id']),
          <String>['mixed'],
        );
        ProjectDashboardSelection unchecked =
            await _capture(terminal, selections, <TermEvent>[
              const TermEvent(TermEventKind.char, char: 'x'),
              const TermEvent(TermEventKind.char, char: ' '),
              const TermEvent(TermEventKind.char, char: 'v'),
            ]);
        expect(unchecked.checkedTargets, isEmpty);
      }
      terminal.input.add(const TermEvent(TermEventKind.escape));
      await running;
    },
  );

  test('checkbox mouse clicks require matching left-button release', () async {
    _Terminal terminal = _Terminal()..columns = 140;
    List<ProjectDashboardSelection> selections = <ProjectDashboardSelection>[];
    Future<void> running = _start(
      _screen(
        terminal,
        prompt:
            (
              ProjectDashboardAction action,
              ProjectDashboardSelection selection,
            ) async {
              selections.add(selection);
              return null;
            },
      ),
      terminal,
    );
    terminal.input.add(const TermEvent(TermEventKind.arrowRight));
    for (List<TermEvent> gesture in <List<TermEvent>>[
      <TermEvent>[const TermEvent(TermEventKind.mouseUp, row: 10, col: 11)],
      <TermEvent>[
        const TermEvent(TermEventKind.mouseDown, row: 10, col: 11),
        const TermEvent(TermEventKind.mouseUp, row: 11, col: 11),
      ],
      <TermEvent>[
        const TermEvent(TermEventKind.mouseDown, row: 10, col: 11),
        const TermEvent(TermEventKind.mouseUp, row: 10, col: 17),
      ],
      <TermEvent>[
        const TermEvent(TermEventKind.mouseDown, row: 10, col: 11, button: 2),
        const TermEvent(TermEventKind.mouseUp, row: 10, col: 11, button: 2),
      ],
    ]) {
      ProjectDashboardSelection selection = await _capture(
        terminal,
        selections,
        gesture,
      );
      expect(selection.checkedTargets, isEmpty);
    }
    ProjectDashboardSelection target =
        await _capture(terminal, selections, <TermEvent>[
          const TermEvent(TermEventKind.mouseDown, row: 10, col: 11),
          const TermEvent(TermEventKind.mouseUp, row: 10, col: 11),
        ]);
    expect(target.checkedTargets, <String>['iris:bukkit']);
    expect(target.row!.key, 'iris:bukkit');
    ProjectDashboardSelection parent =
        await _capture(terminal, selections, <TermEvent>[
          const TermEvent(TermEventKind.mouseDown, row: 9, col: 8),
          const TermEvent(TermEventKind.mouseUp, row: 9, col: 8),
        ]);
    expect(parent.checkedTargets, <String>['iris:bukkit', 'iris:fabric']);
    ProjectDashboardSelection cleared =
        await _capture(terminal, selections, <TermEvent>[
          const TermEvent(TermEventKind.mouseDown, row: 8, col: 8),
          const TermEvent(TermEventKind.mouseUp, row: 8, col: 8),
        ]);
    expect(cleared.checkedTargets, isEmpty);
    ProjectDashboardSelection all =
        await _capture(terminal, selections, <TermEvent>[
          const TermEvent(TermEventKind.mouseDown, row: 8, col: 8),
          const TermEvent(TermEventKind.mouseUp, row: 8, col: 8),
        ]);
    expect(all.checkedTargets, <String>['iris:bukkit', 'iris:fabric']);
    terminal.input.add(const TermEvent(TermEventKind.escape));
    await running;
  });

  test(
    'the opposite corners of the Ice toggle expand and collapse without checking targets',
    () async {
      final terminal = _Terminal()
        ..columns = 120
        ..lines = 36;
      final selections = <ProjectDashboardSelection>[];
      final running = _start(
        _screen(
          terminal,
          theme: MonitorTheme.detect(
            env: {'COLORTERM': 'truecolor', 'LANG': 'en_US.UTF-8'},
            isTty: true,
          ),
          loadStatus: () => {'runs': <Object?>[]},
          prompt: (action, selection) async {
            selections.add(selection);
            return null;
          },
        ),
        terminal,
      );
      await _until(() => terminal.rowOf('╭───╮') > 0);
      final int top = terminal.rowOf('╭───╮');
      for (final expanded in [true, false]) {
        final result = await _capture(terminal, selections, [
          TermEvent(TermEventKind.mouseDown, row: top, col: 4),
          TermEvent(TermEventKind.mouseUp, row: top + 2, col: 8),
        ]);
        expect(result.node!.expanded, expanded);
        expect(result.checkedTargets, isEmpty);
      }
      terminal.input.add(const TermEvent(TermEventKind.escape));
      await running;
    },
  );

  test(
    'clicking a disclosure changes the tree without checking targets',
    () async {
      _Terminal terminal = _Terminal()..columns = 140;
      List<ProjectDashboardSelection> selections =
          <ProjectDashboardSelection>[];
      Future<void> running = _start(
        _screen(
          terminal,
          loadCatalog: () => <Map<String, Object?>>[..._catalog, _wormholes],
          prompt:
              (
                ProjectDashboardAction action,
                ProjectDashboardSelection selection,
              ) async {
                selections.add(selection);
                return null;
              },
        ),
        terminal,
      );
      terminal.input.add(const TermEvent(TermEventKind.arrowRight));
      ProjectDashboardSelection collapsed =
          await _capture(terminal, selections, <TermEvent>[
            const TermEvent(TermEventKind.mouseDown, row: 9, col: 5),
            const TermEvent(TermEventKind.mouseUp, row: 9, col: 5),
          ]);
      expect(collapsed.node!.expanded, isFalse);
      expect(collapsed.checkedTargets, isEmpty);
      ProjectDashboardSelection next = await _capture(
        terminal,
        selections,
        <TermEvent>[const TermEvent(TermEventKind.arrowDown)],
      );
      expect(next.node!.key, 'wormholes:');
      terminal.input.add(const TermEvent(TermEventKind.escape));
      await running;
    },
  );

  test(
    'limits shortcut refreshes saved limits and preserves checked targets',
    () async {
      _Terminal terminal = _Terminal();
      ProjectBuildLimits limits = ProjectBuildLimits(
        jobs: 2,
        memoryMiB: 8192,
        workers: 4,
      );
      List<ProjectDashboardSelection> selections =
          <ProjectDashboardSelection>[];
      List<ProjectDashboardAction> actions = <ProjectDashboardAction>[];
      List<List<String>> calls = <List<String>>[];
      Future<void> running = _start(
        _screen(
          terminal,
          loadLimits: () => limits,
          prompt:
              (
                ProjectDashboardAction action,
                ProjectDashboardSelection selection,
              ) async {
                actions.add(action);
                selections.add(selection);
                return action == ProjectDashboardAction.limits
                    ? <String>[
                        'limits',
                        '--jobs',
                        '5',
                        '--memory',
                        '24576',
                        '--workers',
                        '10',
                      ]
                    : null;
              },
          command:
              (
                List<String> args, {
                required void Function(String) output,
                required void Function(String) error,
              }) async {
                calls.add(args);
                limits = ProjectBuildLimits(
                  jobs: 5,
                  memoryMiB: 24576,
                  workers: 10,
                );
                return 0;
              },
        ),
        terminal,
      );
      terminal.input.addAll(<TermEvent>[
        const TermEvent(TermEventKind.char, char: ' '),
        const TermEvent(TermEventKind.char, char: 'p'),
      ]);
      await _until(() => calls.isNotEmpty);
      expect(actions.single, ProjectDashboardAction.limits);
      expect(selections.single.limits.jobs, 2);
      await _until(
        () => terminal.output.contains('5 jobs  24576 MiB  10 workers'),
      );
      terminal.input.add(const TermEvent(TermEventKind.char, char: 'b'));
      await _until(() => selections.length == 2);
      expect(actions.last, ProjectDashboardAction.build);
      expect(selections.last.checkedTargets, <String>[
        'iris:bukkit',
        'iris:fabric',
      ]);
      expect(selections.last.limits.toJson(), limits.toJson());
      expect(calls.single, <String>[
        'limits',
        '--jobs',
        '5',
        '--memory',
        '24576',
        '--workers',
        '10',
      ]);
      terminal.input.add(const TermEvent(TermEventKind.escape));
      await running;
    },
  );

  test(
    'projects start collapsed and singleton projects act as leaves',
    () async {
      _Terminal terminal = _Terminal();
      List<ProjectDashboardSelection> selections =
          <ProjectDashboardSelection>[];
      List<ProjectDashboardAction> actions = <ProjectDashboardAction>[];
      Future<void> running = _start(
        _screen(
          terminal,
          loadCatalog: () => <Map<String, Object?>>[_grouped, _singleton],
          loadStatus: () => <String, Object?>{'runs': <Object?>[]},
          prompt:
              (
                ProjectDashboardAction action,
                ProjectDashboardSelection selection,
              ) async {
                actions.add(action);
                selections.add(selection);
                return null;
              },
        ),
        terminal,
      );
      ProjectDashboardSelection project = await _capture(
        terminal,
        selections,
        <TermEvent>[],
      );
      expect(project.node!.key, 'iris:');
      expect(project.node!.isBranch, isTrue);
      expect(project.node!.expanded, isFalse);
      ProjectDashboardSelection singleton =
          await _capture(terminal, selections, <TermEvent>[
            const TermEvent(TermEventKind.arrowDown),
            const TermEvent(TermEventKind.char, char: ' '),
            const TermEvent(TermEventKind.arrowRight),
            const TermEvent(TermEventKind.arrowLeft),
          ]);
      expect(singleton.node!.key, 'tools:jar');
      expect(singleton.node!.isBranch, isFalse);
      expect(singleton.node!.depth, 0);
      expect(singleton.node!.parentKey, isNull);
      expect(singleton.checkedTargets, <String>['tools:jar']);
      int previous = selections.length;
      terminal.input.add(const TermEvent(TermEventKind.enter));
      await _until(() => terminal.output.contains('Build options'));
      expect(selections, hasLength(previous));
      terminal.input.add(const TermEvent(TermEventKind.char, char: 'B'));
      await _until(() => selections.length == previous + 1);
      expect(actions.last, ProjectDashboardAction.buildMenu);
      expect(selections.last.row!.key, 'tools:jar');
      terminal.input.add(const TermEvent(TermEventKind.escape));
      await running;
    },
  );

  test('nested branches navigate and check only their descendants', () async {
    _Terminal terminal = _Terminal();
    List<ProjectDashboardSelection> selections = <ProjectDashboardSelection>[];
    List<ProjectDashboardAction> actions = <ProjectDashboardAction>[];
    Future<void> running = _start(
      _screen(
        terminal,
        loadCatalog: () => <Map<String, Object?>>[_grouped, _singleton],
        loadStatus: () => <String, Object?>{'runs': <Object?>[]},
        prompt:
            (
              ProjectDashboardAction action,
              ProjectDashboardSelection selection,
            ) async {
              actions.add(action);
              selections.add(selection);
              return null;
            },
      ),
      terminal,
    );
    ProjectDashboardSelection group =
        await _capture(terminal, selections, <TermEvent>[
          const TermEvent(TermEventKind.enter),
          const TermEvent(TermEventKind.arrowRight),
          const TermEvent(TermEventKind.arrowDown),
          const TermEvent(TermEventKind.arrowDown),
          const TermEvent(TermEventKind.char, char: ' '),
        ]);
    expect(selections, hasLength(1));
    expect(group.node!.key, 'iris:@fabric');
    expect(group.node!.group, 'fabric');
    expect(group.node!.parentKey, 'iris:');
    expect(group.node!.expanded, isFalse);
    expect(group.checkedTargets, <String>[
      'iris:fabric-26.2',
      'iris:fabric-26.3',
    ]);
    ProjectDashboardSelection child =
        await _capture(terminal, selections, <TermEvent>[
          const TermEvent(TermEventKind.enter),
          const TermEvent(TermEventKind.arrowRight),
          const TermEvent(TermEventKind.char, char: ' '),
        ]);
    expect(selections, hasLength(2));
    expect(child.row!.key, 'iris:fabric-26.2');
    expect(child.node!.parentKey, 'iris:@fabric');
    expect(child.node!.ancestors, <String>['iris:', 'iris:@fabric']);
    expect(child.checkedTargets, <String>['iris:fabric-26.3']);
    ProjectDashboardSelection parent = await _capture(
      terminal,
      selections,
      <TermEvent>[const TermEvent(TermEventKind.arrowLeft)],
    );
    expect(parent.node!.key, 'iris:@fabric');
    expect(parent.node!.expanded, isTrue);
    expect(parent.node!.checkbox(parent.checkedTargets.toSet()), '[-]');
    ProjectDashboardSelection collapsed = await _capture(
      terminal,
      selections,
      <TermEvent>[const TermEvent(TermEventKind.arrowLeft)],
    );
    expect(collapsed.node!.expanded, isFalse);
    expect(collapsed.checkedTargets, child.checkedTargets);
    ProjectDashboardSelection root = await _capture(
      terminal,
      selections,
      <TermEvent>[const TermEvent(TermEventKind.arrowLeft)],
    );
    expect(root.node!.key, 'iris:');
    terminal.input.addAll(<TermEvent>[
      const TermEvent(TermEventKind.end),
      const TermEvent(TermEventKind.char, char: ' '),
      const TermEvent(TermEventKind.char, char: 'b'),
    ]);
    await _until(() => selections.length == 6);
    expect(actions.last, ProjectDashboardAction.build);
    expect(selections.last.checkedTargets, <String>[
      'iris:fabric-26.3',
      'tools:jar',
    ]);
    terminal.input.add(const TermEvent(TermEventKind.escape));
    await running;
  });

  test('expand and collapse all preserve checks and visible focus', () async {
    _Terminal terminal = _Terminal();
    List<ProjectDashboardSelection> selections = <ProjectDashboardSelection>[];
    Future<void> running = _start(
      _screen(
        terminal,
        loadCatalog: () => <Map<String, Object?>>[_grouped],
        loadStatus: () => <String, Object?>{'runs': <Object?>[]},
        prompt:
            (
              ProjectDashboardAction action,
              ProjectDashboardSelection selection,
            ) async {
              selections.add(selection);
              return null;
            },
      ),
      terminal,
    );
    ProjectDashboardSelection leaf =
        await _capture(terminal, selections, <TermEvent>[
          const TermEvent(TermEventKind.char, char: 'e'),
          const TermEvent(TermEventKind.end),
          const TermEvent(TermEventKind.char, char: ' '),
        ]);
    expect(leaf.row!.key, 'iris:neoforge-26.3');
    ProjectDashboardSelection collapsed = await _capture(
      terminal,
      selections,
      <TermEvent>[const TermEvent(TermEventKind.char, char: 'z')],
    );
    expect(collapsed.node!.key, 'iris:');
    expect(collapsed.node!.expanded, isFalse);
    expect(collapsed.checkedTargets, leaf.checkedTargets);
    ProjectDashboardSelection expanded =
        await _capture(terminal, selections, <TermEvent>[
          const TermEvent(TermEventKind.char, char: 'e'),
          const TermEvent(TermEventKind.end),
        ]);
    expect(expanded.row!.key, leaf.row!.key);
    expect(expanded.checkedTargets, leaf.checkedTargets);
    terminal.input.add(const TermEvent(TermEventKind.escape));
    await running;
  });

  test('checks survive a loader group shrinking to one target', () async {
    _Terminal terminal = _Terminal();
    Map<String, Object?> project = <String, Object?>{
      'id': 'iris',
      'name': 'Iris',
      'targets': <Object?>[
        <String, Object?>{'id': 'bukkit'},
        <String, Object?>{'id': 'fabric-26.2'},
        <String, Object?>{'id': 'fabric-26.3'},
      ],
    };
    List<ProjectDashboardSelection> selections = <ProjectDashboardSelection>[];
    Future<void> running = _start(
      _screen(
        terminal,
        loadCatalog: () => <Map<String, Object?>>[project],
        loadStatus: () => <String, Object?>{'runs': <Object?>[]},
        prompt:
            (
              ProjectDashboardAction action,
              ProjectDashboardSelection selection,
            ) async {
              selections.add(selection);
              return null;
            },
      ),
      terminal,
    );
    ProjectDashboardSelection initial =
        await _capture(terminal, selections, <TermEvent>[
          const TermEvent(TermEventKind.char, char: 'e'),
          const TermEvent(TermEventKind.end),
          const TermEvent(TermEventKind.char, char: ' '),
        ]);
    expect(initial.row!.key, 'iris:fabric-26.3');
    expect(initial.node!.depth, 2);
    project = <String, Object?>{
      ...project,
      'targets': <Object?>[
        <String, Object?>{'id': 'fabric-26.3'},
        <String, Object?>{'id': 'bukkit'},
      ],
    };
    ProjectDashboardSelection singleton = await _capture(
      terminal,
      selections,
      <TermEvent>[const TermEvent(TermEventKind.char, char: 'R')],
    );
    expect(singleton.row!.key, initial.row!.key);
    expect(singleton.node!.depth, 1);
    expect(singleton.node!.parentKey, 'iris:');
    expect(singleton.checkedTargets, initial.checkedTargets);
    project = <String, Object?>{
      ...project,
      'targets': <Object?>[
        <String, Object?>{'id': 'fabric-26.3'},
      ],
    };
    ProjectDashboardSelection rootLeaf =
        await _capture(terminal, selections, <TermEvent>[
          const TermEvent(TermEventKind.char, char: 'R'),
          const TermEvent(TermEventKind.char, char: 'z'),
        ]);
    expect(rootLeaf.row!.key, initial.row!.key);
    expect(rootLeaf.node!.depth, 0);
    expect(rootLeaf.node!.isBranch, isFalse);
    expect(rootLeaf.checkedTargets, initial.checkedTargets);
    terminal.input.add(const TermEvent(TermEventKind.escape));
    await running;
  });

  test(
    'l opens the whole log over the project list and Esc closes it',
    () async {
      final _Terminal terminal = _Terminal();
      final List<ProjectDashboardSelection> selections =
          <ProjectDashboardSelection>[];
      final Future<void> running = _start(
        _screen(
          terminal,
          logReader: (String path, int count) async => <String>[
            'tail of $path',
          ],
          fullLogReader: (String path) async =>
              List<String>.generate(200, (int index) => 'line $index of $path'),
          prompt:
              (
                ProjectDashboardAction action,
                ProjectDashboardSelection selection,
              ) async {
                selections.add(selection);
                return action == ProjectDashboardAction.logs
                    ? const <String>['log']
                    : null;
              },
        ),
        terminal,
      );
      terminal.input.addAll(const <TermEvent>[
        TermEvent(TermEventKind.arrowRight),
        TermEvent(TermEventKind.arrowDown),
        TermEvent(TermEventKind.char, char: 'l'),
      ]);
      await _until(() => terminal.output.contains('line 199 of /bukkit.log'));
      expect(terminal.restores, 0, reason: 'the log needs no other terminal');
      expect(terminal.output, isNot(contains('line 0 of /bukkit.log')));
      terminal.input.add(const TermEvent(TermEventKind.home));
      await _until(() => terminal.output.contains('line 0 of /bukkit.log'));
      terminal.input.addAll(const <TermEvent>[
        TermEvent(TermEventKind.arrowDown),
        TermEvent(TermEventKind.char, char: ' '),
        TermEvent(TermEventKind.escape),
      ]);
      final ProjectDashboardSelection after = await _capture(
        terminal,
        selections,
        const <TermEvent>[],
      );
      expect(after.row!.key, 'iris:bukkit');
      expect(after.checkedTargets, isEmpty);
      terminal.input.add(const TermEvent(TermEventKind.escape));
      await running;
    },
  );

  test('the full log opens while a command is being submitted', () async {
    final _Terminal terminal = _Terminal();
    final Completer<int> command = Completer<int>();
    final Future<void> running = _start(
      _screen(
        terminal,
        command:
            (
              List<String> args, {
              required void Function(String) output,
              required void Function(String) error,
            }) => command.future,
        fullLogReader: (String path) async => <String>['whole $path'],
        prompt:
            (
              ProjectDashboardAction action,
              ProjectDashboardSelection selection,
            ) async => action == ProjectDashboardAction.logs
            ? const <String>['log']
            : const <String>['build', 'iris'],
      ),
      terminal,
    );
    terminal.input.addAll(const <TermEvent>[
      TermEvent(TermEventKind.arrowRight),
      TermEvent(TermEventKind.arrowDown),
      TermEvent(TermEventKind.char, char: 'b'),
      TermEvent(TermEventKind.char, char: 'l'),
    ]);
    await _until(() => terminal.output.contains('whole /bukkit.log'));
    command.complete(0);
    terminal.input.addAll(const <TermEvent>[
      TermEvent(TermEventKind.escape),
      TermEvent(TermEventKind.escape),
    ]);
    await running;
  });

  test('b leaves the terminal alone and B opens the build menu', () async {
    final _Terminal terminal = _Terminal();
    final List<ProjectDashboardAction> actions = <ProjectDashboardAction>[];
    final Future<void> running = _start(
      _screen(
        terminal,
        prompt:
            (
              ProjectDashboardAction action,
              ProjectDashboardSelection selection,
            ) async {
              actions.add(action);
              return null;
            },
      ),
      terminal,
    );
    terminal.input.add(const TermEvent(TermEventKind.char, char: 'b'));
    await _until(() => actions.length == 1);
    expect(terminal.restores, 0);
    terminal.input.add(const TermEvent(TermEventKind.char, char: 'B'));
    await _until(() => actions.length == 2);
    expect(terminal.restores, 1);
    expect(actions, <ProjectDashboardAction>[
      ProjectDashboardAction.build,
      ProjectDashboardAction.buildMenu,
    ]);
    terminal.input.add(const TermEvent(TermEventKind.escape));
    await running;
  });

  test('scrolling the bottom log keeps the selected target', () async {
    final terminal = _Terminal()..columns = 140;
    final selections = <ProjectDashboardSelection>[];
    final running = _start(
      _screen(
        terminal,
        logReader: (path, count) async =>
            List.generate(40, (i) => 'log entry $i'),
        prompt: (action, selection) async {
          selections.add(selection);
          return null;
        },
      ),
      terminal,
    );
    terminal.input.addAll(const [
      TermEvent(TermEventKind.arrowRight),
      TermEvent(TermEventKind.arrowDown),
    ]);
    await _until(() => terminal.output.contains('log entry 39'));
    terminal.input.add(
      const TermEvent(TermEventKind.wheelUp, row: 19, col: 88),
    );
    await _until(() => terminal.output.contains('1 up  [l Full log] [t Hide]'));
    final selected = await _capture(terminal, selections, const [
      TermEvent(TermEventKind.pageUp),
      TermEvent(TermEventKind.pageDown),
      TermEvent(TermEventKind.wheelDown, row: 19, col: 88),
    ]);
    expect(selected.row!.key, 'iris:bukkit');
    final next = await _capture(terminal, selections, const [
      TermEvent(TermEventKind.wheelDown, row: 9, col: 88),
    ]);
    expect(next.row!.key, 'iris:fabric');
    terminal.input.add(const TermEvent(TermEventKind.escape));
    await running;
  });

  test(
    'output is visible by default and hiding it stops reads while retaining checks',
    () async {
      _Terminal terminal = _Terminal();
      List<String> reads = <String>[];
      List<ProjectDashboardSelection> selections =
          <ProjectDashboardSelection>[];
      Future<void> running = _start(
        _screen(
          terminal,
          logReader: (String path, int count) async {
            reads.add(path);
            return <String>['Output $path'];
          },
          prompt:
              (
                ProjectDashboardAction action,
                ProjectDashboardSelection selection,
              ) async {
                selections.add(selection);
                return null;
              },
        ),
        terminal,
      );
      await _capture(terminal, selections, <TermEvent>[
        const TermEvent(TermEventKind.arrowRight),
        const TermEvent(TermEventKind.arrowRight),
        const TermEvent(TermEventKind.char, char: ' '),
      ]);
      await _until(() => terminal.output.contains('Output /bukkit.log'));
      expect(reads, contains('/bukkit.log'));
      await _capture(terminal, selections, <TermEvent>[
        const TermEvent(TermEventKind.char, char: 't'),
      ]);
      reads.clear();
      ProjectDashboardSelection hidden =
          await _capture(terminal, selections, <TermEvent>[
            const TermEvent(TermEventKind.arrowDown),
            const TermEvent(TermEventKind.char, char: 'R'),
          ]);
      expect(hidden.row!.key, 'iris:fabric');
      expect(hidden.checkedTargets, <String>['iris:bukkit']);
      expect(reads, isEmpty);
      terminal.input.add(const TermEvent(TermEventKind.char, char: 't'));
      await _until(() => terminal.output.contains('Output /fabric.log'));
      expect(reads, contains('/fabric.log'));
      ProjectDashboardSelection visible = await _capture(
        terminal,
        selections,
        <TermEvent>[],
      );
      expect(visible.checkedTargets, hidden.checkedTargets);
      terminal.input.add(const TermEvent(TermEventKind.escape));
      await running;
    },
  );

  test(
    'nested mouse spans distinguish disclosure, checks, and row selection',
    () async {
      _Terminal terminal = _Terminal()..columns = 120;
      List<ProjectDashboardSelection> selections =
          <ProjectDashboardSelection>[];
      Future<void> running = _start(
        _screen(
          terminal,
          loadCatalog: () => <Map<String, Object?>>[_grouped],
          loadStatus: () => <String, Object?>{'runs': <Object?>[]},
          prompt:
              (
                ProjectDashboardAction action,
                ProjectDashboardSelection selection,
              ) async {
                selections.add(selection);
                return null;
              },
        ),
        terminal,
      );
      await _capture(terminal, selections, <TermEvent>[
        const TermEvent(TermEventKind.arrowRight),
      ]);
      int previous = selections.length;
      terminal.input.addAll(<TermEvent>[
        const TermEvent(TermEventKind.mouseDown, row: 8, col: 9),
      ]);
      await _until(() => terminal.input.isEmpty);
      ProjectDashboardSelection pressed = await _capture(
        terminal,
        selections,
        <TermEvent>[],
      );
      expect(pressed.node!.key, 'iris:@fabric');
      expect(pressed.node!.expanded, isFalse);
      expect(selections.length, previous + 1);
      ProjectDashboardSelection expanded =
          await _capture(terminal, selections, <TermEvent>[
            const TermEvent(TermEventKind.mouseDown, row: 8, col: 9),
            const TermEvent(TermEventKind.mouseUp, row: 8, col: 9),
          ]);
      expect(expanded.node!.expanded, isTrue);
      expect(expanded.checkedTargets, isEmpty);
      for (List<TermEvent> gesture in <List<TermEvent>>[
        <TermEvent>[const TermEvent(TermEventKind.mouseUp, row: 9, col: 14)],
        <TermEvent>[
          const TermEvent(TermEventKind.mouseDown, row: 9, col: 14),
          const TermEvent(TermEventKind.mouseUp, row: 10, col: 14),
        ],
        <TermEvent>[
          const TermEvent(TermEventKind.mouseDown, row: 9, col: 14),
          const TermEvent(TermEventKind.mouseUp, row: 9, col: 11),
        ],
        <TermEvent>[
          const TermEvent(TermEventKind.mouseDown, row: 8, col: 9),
          const TermEvent(TermEventKind.mouseUp, row: 8, col: 11),
        ],
      ]) {
        ProjectDashboardSelection untouched = await _capture(
          terminal,
          selections,
          gesture,
        );
        expect(untouched.checkedTargets, isEmpty);
      }
      ProjectDashboardSelection leaf =
          await _capture(terminal, selections, <TermEvent>[
            const TermEvent(TermEventKind.mouseDown, row: 9, col: 14),
            const TermEvent(TermEventKind.mouseUp, row: 9, col: 14),
          ]);
      expect(leaf.row!.key, 'iris:fabric-26.2');
      expect(leaf.checkedTargets, <String>['iris:fabric-26.2']);
      ProjectDashboardSelection group =
          await _capture(terminal, selections, <TermEvent>[
            const TermEvent(TermEventKind.mouseDown, row: 8, col: 11),
            const TermEvent(TermEventKind.mouseUp, row: 8, col: 11),
          ]);
      expect(group.checkedTargets, <String>[
        'iris:fabric-26.2',
        'iris:fabric-26.3',
      ]);
      previous = selections.length;
      terminal.input.addAll(<TermEvent>[
        for (int index = 0; index < 2; index++) ...<TermEvent>[
          const TermEvent(TermEventKind.mouseDown, row: 9, col: 26),
          const TermEvent(TermEventKind.mouseUp, row: 9, col: 26),
        ],
      ]);
      await _until(() => terminal.input.isEmpty);
      expect(selections.length, previous);
      ProjectDashboardSelection selected = await _capture(
        terminal,
        selections,
        <TermEvent>[],
      );
      expect(selected.row!.key, 'iris:fabric-26.2');
      expect(selected.checkedTargets, group.checkedTargets);
      terminal.input.add(const TermEvent(TermEventKind.escape));
      await running;
    },
  );

  test('checks, cursor, open branches and build switches come back', () async {
    _Terminal terminal = _Terminal();
    Map<String, Object?> saved = <String, Object?>{};
    List<ProjectDashboardSelection> selections = <ProjectDashboardSelection>[];
    Future<void> first = _screen(
      terminal,
      loadStatus: () => <String, Object?>{'runs': <Object?>[]},
      saveState: (Map<String, Object?> state) => saved = state,
      prompt:
          (
            ProjectDashboardAction action,
            ProjectDashboardSelection selection,
          ) async {
            selection.options!.packaging = 'local';
            return null;
          },
    ).run();
    terminal.input.addAll(<TermEvent>[
      const TermEvent(TermEventKind.arrowRight),
      const TermEvent(TermEventKind.arrowDown),
      const TermEvent(TermEventKind.arrowDown),
      const TermEvent(TermEventKind.char, char: ' '),
      const TermEvent(TermEventKind.char, char: 'b'),
      const TermEvent(TermEventKind.char, char: 'q'),
    ]);
    await first;
    expect(saved['checked'], <String>['iris:fabric']);
    expect(saved['selected'], 'iris:fabric');
    expect(saved['expanded'], <String>['iris:']);
    expect(saved['packaging'], 'local');
    _Terminal again = _Terminal();
    Future<void> second = _start(
      _screen(
        again,
        loadStatus: () => <String, Object?>{'runs': <Object?>[]},
        loadState: () => saved,
        prompt:
            (
              ProjectDashboardAction action,
              ProjectDashboardSelection selection,
            ) async {
              selections.add(selection);
              return null;
            },
      ),
      again,
    );
    ProjectDashboardSelection restored = await _capture(
      again,
      selections,
      <TermEvent>[],
    );
    expect(restored.row!.key, 'iris:fabric');
    expect(restored.checkedTargets, <String>['iris:fabric']);
    expect(restored.options!.packaging, 'local');
    again.input.add(const TermEvent(TermEventKind.escape));
    await second;
  });

  test('search, help and Esc stay on the project workspace', () async {
    final terminal = _Terminal();
    final running = _start(
      _screen(terminal, loadStatus: () => {'runs': <Object?>[]}),
      terminal,
    );
    await _until(() => terminal.output.contains('Iris'));
    terminal.input.add(const TermEvent(TermEventKind.char, char: '?'));
    await _until(() => terminal.output.contains('Shortcuts'));
    terminal.input.addAll([
      for (final c in 'iris source'.split(''))
        TermEvent(TermEventKind.char, char: c),
    ]);
    await _until(() => RegExp(r'Iris source +g\b').hasMatch(terminal.output));
    terminal.input.addAll([
      const TermEvent(TermEventKind.escape),
      const TermEvent(TermEventKind.ctrlK),
      for (final c in 'expand'.split(''))
        TermEvent(TermEventKind.char, char: c),
      const TermEvent(TermEventKind.enter),
    ]);
    await _until(() => terminal.output.contains('bukkit'));
    expect(terminal.output, contains('Commands'));
    expect(terminal.restores, 0);
    expect(terminal.output, isNot(contains('BUILD LOG')));
    terminal.input.add(const TermEvent(TermEventKind.escape));
    await running;
  });

  test('the command search opens the branch of the target it finds', () async {
    final _Terminal terminal = _Terminal();
    final List<ProjectDashboardSelection> selections =
        <ProjectDashboardSelection>[];
    final Future<void> running = _start(
      _screen(
        terminal,
        loadStatus: () => <String, Object?>{'runs': <Object?>[]},
        prompt: (action, selection) async {
          selections.add(selection);
          return null;
        },
      ),
      terminal,
    );
    await _until(() => terminal.output.contains('Iris'));
    final ProjectDashboardSelection found =
        await _capture(terminal, selections, <TermEvent>[
          const TermEvent(TermEventKind.char, char: 'z'),
          const TermEvent(TermEventKind.ctrlK),
          for (final String c in 'iris / fabric'.split(''))
            TermEvent(TermEventKind.char, char: c),
          const TermEvent(TermEventKind.enter),
        ]);
    expect(found.row!.key, 'iris:fabric');
    terminal.input.add(const TermEvent(TermEventKind.escape));
    await running;
  });

  test('u switches reuse, shows it and saves it', () async {
    _Terminal terminal = _Terminal();
    Map<String, Object?> saved = <String, Object?>{};
    Future<void> running = _start(
      _screen(
        terminal,
        loadStatus: () => <String, Object?>{'runs': <Object?>[]},
        saveState: (Map<String, Object?> state) => saved = state,
      ),
      terminal,
    );
    await _until(() => terminal.output.contains('u o Reuse'));
    terminal.input.add(const TermEvent(TermEventKind.char, char: 'u'));
    await _until(() => terminal.output.contains('u * Reuse'));
    terminal.input.add(const TermEvent(TermEventKind.escape));
    await running;
    expect(saved['reuseUnchanged'], isTrue);
  });

  test('T leaves tests out until the screen is closed', () async {
    _Terminal terminal = _Terminal();
    Map<String, Object?> saved = <String, Object?>{};
    Future<void> running = _start(
      _screen(
        terminal,
        loadStatus: () => <String, Object?>{'runs': <Object?>[]},
        saveState: (Map<String, Object?> state) => saved = state,
      ),
      terminal,
    );
    await _until(() => terminal.output.contains('T * Tests'));
    terminal.input.add(const TermEvent(TermEventKind.char, char: 'T'));
    await _until(() => terminal.output.contains('T o Tests'));
    terminal.input.add(const TermEvent(TermEventKind.escape));
    await running;
    expect(saved.keys, isNot(contains('skipTests')));
  });

  test('the footer reads command results as sentences, not JSON', () async {
    _Terminal terminal = _Terminal();
    Future<void> running = _start(
      _screen(
        terminal,
        command:
            (
              List<String> args, {
              required void Function(String) output,
              required void Function(String) error,
            }) async {
              output('{\n  "id": "run-9",\n  "status": "queued"\n}');
              return 0;
            },
        prompt:
            (
              ProjectDashboardAction action,
              ProjectDashboardSelection selection,
            ) async => <String>['build', 'iris', '--target', 'bukkit'],
      ),
      terminal,
    );
    terminal.input.add(const TermEvent(TermEventKind.char, char: 'b'));
    await _until(() => terminal.output.contains('Queued Iris bukkit'));
    expect(terminal.output, isNot(contains('"status"')));
    terminal.input.add(const TermEvent(TermEventKind.escape));
    await running;
  });

  test('prompts can answer with a footer notice', () async {
    _Terminal terminal = _Terminal();
    Future<void> running = _start(
      _screen(
        terminal,
        prompt:
            (
              ProjectDashboardAction action,
              ProjectDashboardSelection selection,
            ) async => <String>['notice', 'No failed targets to rebuild.'],
      ),
      terminal,
    );
    terminal.input.add(const TermEvent(TermEventKind.char, char: 'r'));
    await _until(
      () => terminal.output.contains('No failed targets to rebuild.'),
    );
    terminal.input.add(const TermEvent(TermEventKind.escape));
    await running;
  });

  test('a failed target shows what went wrong above its log', () async {
    _Terminal terminal = _Terminal()..columns = 140;
    Future<void> running = _start(
      _screen(
        terminal,
        loadStatus: () => <String, Object?>{
          'runs': <Object?>[
            <String, Object?>{
              'id': 'run-1',
              'status': 'failed',
              'createdAt': '2026-01-01T00:00:00Z',
              'jobs': <Object?>[
                <String, Object?>{
                  'key': 'iris:bukkit',
                  'project': 'iris',
                  'target': 'bukkit',
                  'status': 'failed',
                  'logPath': '/bukkit.log',
                  'error': "Execution failed for task ':compileJava'.",
                },
              ],
            },
          ],
        },
      ),
      terminal,
    );
    terminal.input.addAll(const <TermEvent>[
      TermEvent(TermEventKind.arrowRight),
      TermEvent(TermEventKind.arrowDown),
    ]);
    await _until(() => terminal.output.contains('What went wrong:'));
    await _until(
      () =>
          terminal.output.contains("Execution failed for task ':compileJava'."),
    );
    await _until(() => terminal.output.contains('Build output'));
    terminal.input.add(const TermEvent(TermEventKind.escape));
    await running;
  });

  test('rows keep each target\'s newest result from older runs', () async {
    _Terminal terminal = _Terminal()..columns = 140;
    List<ProjectDashboardSelection> selections = <ProjectDashboardSelection>[];
    Future<void> running = _start(
      _screen(
        terminal,
        loadStatus: () => <String, Object?>{
          'runs': <Object?>[
            <String, Object?>{
              'id': 'run-new',
              'status': 'succeeded',
              'createdAt': '2026-01-02T00:00:00Z',
              'jobs': <Object?>[
                <String, Object?>{
                  'key': 'iris:bukkit',
                  'project': 'iris',
                  'target': 'bukkit',
                  'status': 'succeeded',
                },
              ],
            },
            <String, Object?>{
              'id': 'run-old',
              'status': 'failed',
              'createdAt': '2026-01-01T00:00:00Z',
              'jobs': <Object?>[
                <String, Object?>{
                  'key': 'iris:fabric',
                  'project': 'iris',
                  'target': 'fabric',
                  'status': 'failed',
                },
              ],
            },
          ],
        },
        prompt:
            (
              ProjectDashboardAction action,
              ProjectDashboardSelection selection,
            ) async {
              selections.add(selection);
              return null;
            },
      ),
      terminal,
    );
    ProjectDashboardSelection selection = await _capture(
      terminal,
      selections,
      <TermEvent>[],
    );
    expect(
      selection.rows.map((row) => '${row.key}=${row.status}=${row.runId}'),
      <String>['iris:bukkit=succeeded=run-new', 'iris:fabric=failed=run-old'],
    );
    expect(selection.pinned, isFalse);
    expect(
      terminal.output,
      isNot(contains('FINISHED  1 built; 1 not delivered / iris')),
    );
    terminal.input.add(const TermEvent(TermEventKind.escape));
    await running;
  });

  test('a finished run reports its outcome and delivery warnings', () async {
    _Terminal terminal = _Terminal()..columns = 160;
    Map<String, Object?> job = <String, Object?>{
      'key': 'iris:bukkit',
      'project': 'iris',
      'target': 'bukkit',
      'status': 'running',
    };
    Map<String, Object?> run = <String, Object?>{
      'id': 'run-1',
      'status': 'running',
      'createdAt': '2026-01-01T00:00:00Z',
      'projects': <Object?>[
        <String, Object?>{'id': 'iris', 'name': 'Iris'},
      ],
      'jobs': <Object?>[job],
    };
    Future<void> running = _start(
      _screen(
        terminal,
        loadStatus: () => <String, Object?>{
          'runs': <Object?>[Map<String, Object?>.from(run)],
        },
      ),
      terminal,
    );
    await _until(() => terminal.output.contains('RUNNING'));
    job['status'] = 'succeeded';
    job['deliveryWarning'] =
        'Delivery to dropins failed: Instance must be stopped';
    run['status'] = 'succeeded';
    await _until(
      () => terminal.output.contains(
        'Build finished: 1 built; 1 delivery failed. '
        'Delivery to dropins failed: Instance must be stopped',
      ),
    );
    terminal.input.add(const TermEvent(TermEventKind.escape));
    await running;
  });

  test('a checkbox released after its row vanished is ignored', () async {
    _Terminal terminal = _Terminal()..columns = 140;
    List<Map<String, Object?>> catalog = <Map<String, Object?>>[
      ..._catalog,
      _wormholes,
    ];
    Future<void> running = _start(
      _screen(terminal, loadCatalog: () => catalog),
      terminal,
    );
    await _until(() => terminal.output.contains('Wormholes'));
    terminal.input.add(
      const TermEvent(TermEventKind.mouseDown, row: 6, col: 8),
    );
    await _until(() => terminal.input.isEmpty);
    catalog = <Map<String, Object?>>[..._catalog];
    await Future<void>.delayed(const Duration(milliseconds: 30));
    terminal.input.add(const TermEvent(TermEventKind.mouseUp, row: 6, col: 8));
    await _until(() => terminal.input.isEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    terminal.input.add(const TermEvent(TermEventKind.escape));
    await running;
  });

  test('a resize during a frame write triggers a fresh layout', () async {
    final terminal = _ResizeOnWrite();
    final running = _start(
      _screen(
        terminal,
        loadStatus: () => {'runs': <Object?>[]},
        theme: MonitorTheme.detect(
          env: {'COLORTERM': 'truecolor', 'LANG': 'en_US.UTF-8'},
          isTty: true,
        ),
      ),
      terminal,
    );
    await _until(() => terminal.output.split('\x1b[H\x1b[2J').length >= 3);
    final last = terminal.output
        .split('\x1b[H\x1b[2J')
        .last
        .split('\x1b[?2026l')
        .first;
    expect(last.split('\r\n'), hasLength(36));
    expect(last, contains('PROJECTS / 2 TARGETS'));
    expect(last, isNot(contains('BUILD LOG')));
    terminal.input.add(const TermEvent(TermEventKind.escape));
    await running;
  });

  test('an unchanged screen is not redrawn', () async {
    _Terminal terminal = _Terminal();
    Map<String, Object?> status = <String, Object?>{
      'runs': <Object?>[
        <String, Object?>{
          'id': 'run-1',
          'status': 'succeeded',
          'createdAt': '2026-01-01T00:00:00Z',
          'jobs': <Object?>[],
        },
      ],
    };
    Future<void> running = _start(
      _screen(terminal, loadCatalog: () => _catalog, loadStatus: () => status),
      terminal,
    );
    await _until(() => terminal.output.contains('Iris'));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    int writes = terminal.writes;
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(terminal.writes, writes);
    terminal.input.add(const TermEvent(TermEventKind.arrowDown));
    await _until(() => terminal.writes > writes);
    terminal.input.add(const TermEvent(TermEventKind.escape));
    await running;
  });

  test(
    'a finished target\'s log is read once, a running one keeps updating',
    () async {
      _Terminal terminal = _Terminal();
      Map<String, int> reads = <String, int>{};
      Future<void> running = _start(
        _screen(
          terminal,
          loadStatus: () => <String, Object?>{
            'runs': <Object?>[
              <String, Object?>{
                'id': 'run-1',
                'status': 'running',
                'createdAt': '2026-01-01T00:00:00Z',
                'jobs': <Object?>[
                  <String, Object?>{
                    'key': 'iris:bukkit',
                    'project': 'iris',
                    'target': 'bukkit',
                    'status': 'succeeded',
                    'logPath': '/bukkit.log',
                  },
                  <String, Object?>{
                    'key': 'iris:fabric',
                    'project': 'iris',
                    'target': 'fabric',
                    'status': 'running',
                    'logPath': '/fabric.log',
                  },
                ],
              },
            ],
          },
          logReader: (String path, int count) async {
            reads[path] = (reads[path] ?? 0) + 1;
            return <String>['output of $path'];
          },
        ),
        terminal,
      );
      terminal.input.addAll(const <TermEvent>[
        TermEvent(TermEventKind.arrowRight),
        TermEvent(TermEventKind.arrowDown),
      ]);
      await _until(() => terminal.output.contains('output of /bukkit.log'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(reads['/bukkit.log'], 1);
      terminal.input.add(const TermEvent(TermEventKind.arrowDown));
      await _until(() => (reads['/fabric.log'] ?? 0) > 3);
      terminal.input.add(const TermEvent(TermEventKind.escape));
      await running;
    },
  );

  test('leaving during an in-process scan says why the prompt waits', () async {
    _Terminal terminal = _Terminal();
    Completer<int> scan = Completer<int>();
    Future<void> running = _screen(
      terminal,
      command:
          (
            List<String> args, {
            required void Function(String) output,
            required void Function(String) error,
          }) => scan.future,
      prompt:
          (
            ProjectDashboardAction action,
            ProjectDashboardSelection selection,
          ) async => <String>['scan', '/sources'],
    ).run();
    terminal.input.add(const TermEvent(TermEventKind.char, char: 's'));
    await _until(() => terminal.output.contains('Submitting scan'));
    terminal.input.add(const TermEvent(TermEventKind.char, char: 'q'));
    await running;
    expect(
      terminal.output,
      contains('Finishing the scan; this exits when it is done.'),
    );
    scan.complete(0);
  });
}

final MonitorTheme _rich = MonitorTheme.detect(
  env: <String, String>{'COLORTERM': 'truecolor', 'LANG': 'en_US.UTF-8'},
  isTty: true,
);

List<TermEvent> _click(int row, int col) => <TermEvent>[
  TermEvent(TermEventKind.mouseDown, row: row, col: col),
  TermEvent(TermEventKind.mouseUp, row: row, col: col),
];

ProjectDashboard _screen(
  _Terminal terminal, {
  bool tabs = false,
  SpaceBackground? space,
  MonitorTheme? theme,
  ProjectDashboardCommand? command,
  ProjectDashboardPrompt? prompt,
  Map<String, Object?> Function()? loadStatus,
  List<Map<String, Object?>> Function()? loadCatalog,
  ProjectBuildLimits Function()? loadLimits,
  Future<List<String>> Function(String, int)? logReader,
  Future<List<String>> Function(String)? fullLogReader,
  Map<String, Object?> Function()? loadState,
  void Function(Map<String, Object?>)? saveState,
}) => ProjectDashboard.withCallbacks(
  space: space,
  tabs: tabs,
  loadCatalog: loadCatalog ?? () => _catalog,
  loadLimits:
      loadLimits ??
      () => ProjectBuildLimits(jobs: 3, memoryMiB: 12288, workers: 6),
  loadStatus: loadStatus ?? () => _status,
  command:
      command ??
      (
        List<String> args, {
        required void Function(String) output,
        required void Function(String) error,
      }) async => 0,
  prompt:
      prompt ??
      (
        ProjectDashboardAction action,
        ProjectDashboardSelection selection,
      ) async => null,
  terminal: terminal,
  theme: theme ?? MonitorTheme.plainAscii(),
  logReader:
      logReader ?? (String path, int count) async => <String>['Build output'],
  fullLogReader: fullLogReader,
  refreshInterval: const Duration(milliseconds: 2),
  yieldInterval: const Duration(milliseconds: 1),
  loadState: loadState,
  saveState: saveState,
);

final List<Map<String, Object?>> _catalog = <Map<String, Object?>>[
  <String, Object?>{
    'id': 'iris',
    'name': 'Iris',
    'targets': <Object?>[
      <String, Object?>{'id': 'bukkit'},
      <String, Object?>{'id': 'fabric'},
    ],
  },
];

final Map<String, Object?> _status = <String, Object?>{
  'runs': <Object?>[
    <String, Object?>{
      'id': 'run-1',
      'status': 'running',
      'jobs': <Object?>[
        for (String target in <String>['bukkit', 'fabric'])
          <String, Object?>{
            'key': 'iris:$target',
            'project': 'iris',
            'target': target,
            'status': 'running',
            'logPath': '/$target.log',
          },
      ],
    },
  ],
};

final RegExp _patched = RegExp(r'\x1b\[(\d+);1H(.*?)\x1b\[K', dotAll: true);

/// [screen] after a full frame or a line patch was written to it.
List<String> _applied(List<String> screen, String text) {
  const String clear = '\x1b[H\x1b[2J';
  final int full = text.indexOf(clear);
  if (full >= 0) {
    return Ansi.strip(text.substring(full + clear.length)).split('\r\n');
  }
  final List<String> rows = <String>[...screen];
  for (final RegExpMatch line in _patched.allMatches(text)) {
    final int row = int.parse(line[1]!) - 1;
    if (row < rows.length) rows[row] = Ansi.strip(line[2]!);
  }
  return rows;
}

class _ResizeOnWrite extends _Terminal {
  @override
  void write(String text) {
    super.write(text);
    if (writes == 1) {
      columns = 140;
      lines = 36;
    }
  }
}

class _Terminal implements ProjectTerminal {
  final Queue<TermEvent> input = Queue<TermEvent>();
  final StringBuffer _output = StringBuffer();
  int restores = 0;
  int writes = 0;
  String get output => _output.toString();

  /// The rows on screen now, without styling.
  List<String> get screen => _screen;
  List<String> _screen = <String>[];

  /// The screen row, from 1, whose text has [text].
  int rowOf(String text) =>
      _screen.indexWhere((String line) => line.contains(text)) + 1;

  /// The column, from 1, where [text] first starts.
  int colOf(String text) => _screen[rowOf(text) - 1].indexOf(text) + 1;

  void clear() => _output.clear();

  @override
  bool get hasTerminal => true;
  @override
  int columns = 100;
  @override
  int lines = 24;
  @override
  void activate() {}
  @override
  TermEvent? readEventTimeout(Duration timeout) =>
      input.isEmpty ? null : input.removeFirst();
  @override
  void write(String text) {
    writes++;
    _output.write(text);
    _screen = _applied(_screen, text);
  }

  @override
  void restore() => restores++;
}

Future<void> _until(bool Function() condition) async {
  DateTime end = DateTime.now().add(const Duration(seconds: 3));
  while (!condition()) {
    if (DateTime.now().isAfter(end)) {
      fail('Dashboard did not reach expected state');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

final Map<String, Object?> _wormholes = <String, Object?>{
  'id': 'wormholes',
  'name': 'Wormholes',
  'targets': <Object?>[
    <String, Object?>{'id': 'bukkit'},
    <String, Object?>{'id': 'forge'},
  ],
};

final Map<String, Object?> _grouped = <String, Object?>{
  'id': 'iris',
  'name': 'Iris',
  'targets': <Object?>[
    for (String target in <String>[
      'bukkit',
      'api',
      'fabric-26.2',
      'fabric-26.3',
      'forge-1.21.1',
      'forge-26.3',
      'neoforge-26.2',
      'neoforge-26.3',
    ])
      <String, Object?>{'id': target},
  ],
};

final Map<String, Object?> _singleton = <String, Object?>{
  'id': 'tools',
  'name': 'Tools',
  'targets': <Object?>[
    <String, Object?>{'id': 'jar'},
  ],
};

Future<AppTab?> _start(ProjectDashboard screen, _Terminal terminal) {
  final Future<AppTab?> running = screen.run();
  addTearDown(() async {
    terminal.input.add(const TermEvent(TermEventKind.escape));
    await running;
  });
  return running;
}

Future<ProjectDashboardSelection> _capture(
  _Terminal terminal,
  List<ProjectDashboardSelection> selections,
  List<TermEvent> events,
) async {
  int previous = selections.length;
  terminal.input.addAll(<TermEvent>[
    ...events,
    const TermEvent(TermEventKind.char, char: 'b'),
  ]);
  await _until(() => selections.length > previous && terminal.input.isEmpty);
  return selections.last;
}
