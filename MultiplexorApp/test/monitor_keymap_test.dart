import 'package:multiplexor/services/monitor/monitor_keymap.dart';
import 'package:multiplexor/utils/terminal/term_events.dart';
import 'package:test/test.dart';

/// A printable-character event for [char], the shape the parser emits for
/// every ordinary keystroke.
TermEvent typed(String char) => TermEvent(TermEventKind.char, char: char);

void main() {
  group('monitorActionForEvent', () {
    test('maps both ways of moving up to the up action', () {
      expect(
        monitorActionForEvent(const TermEvent(TermEventKind.arrowUp)),
        MonitorAction.up,
      );
      expect(
        monitorActionForEvent(const TermEvent(TermEventKind.wheelUp)),
        MonitorAction.up,
      );
    });

    test('maps both ways of moving down to the down action', () {
      expect(
        monitorActionForEvent(const TermEvent(TermEventKind.arrowDown)),
        MonitorAction.down,
      );
      expect(
        monitorActionForEvent(const TermEvent(TermEventKind.wheelDown)),
        MonitorAction.down,
      );
    });

    test('maps enter to open and escape to back', () {
      expect(
        monitorActionForEvent(const TermEvent(TermEventKind.enter)),
        MonitorAction.open,
      );
      expect(
        monitorActionForEvent(const TermEvent(TermEventKind.escape)),
        MonitorAction.back,
      );
    });

    test('Tab steps through the views and the digits name one', () {
      MonitorAction tab({bool shift = false}) =>
          monitorActionForEvent(TermEvent(TermEventKind.tab, shift: shift));
      expect(tab(), MonitorAction.nextTab);
      expect(tab(shift: true), MonitorAction.previousTab);
      expect(monitorActionForEvent(typed('1')), MonitorAction.localTab);
      expect(monitorActionForEvent(typed('2')), MonitorAction.remoteTab);
      expect(monitorActionForEvent(typed('3')), MonitorAction.projects);
      expect(monitorActionForEvent(typed('p')), MonitorAction.projects);
      expect(monitorActionForEvent(typed('m')), MonitorAction.menu);
    });

    test('maps the uppercase quick actions to their instance commands', () {
      expect(monitorActionForEvent(typed('S')), MonitorAction.stop);
      expect(monitorActionForEvent(typed('X')), MonitorAction.kill);
      expect(monitorActionForEvent(typed('R')), MonitorAction.restart);
      expect(monitorActionForEvent(typed('O')), MonitorAction.attach);
    });

    test('Ctrl+L repaints, Ctrl+F finds and Ctrl+O zooms the console', () {
      TermEvent control(String char) =>
          TermEvent(TermEventKind.control, char: char);
      expect(monitorActionForEvent(control('l')), MonitorAction.repaint);
      expect(monitorActionForEvent(control('f')), MonitorAction.find);
      expect(monitorActionForEvent(control('o')), MonitorAction.zoom);
      expect(monitorActionForEvent(control('x')), MonitorAction.none);
    });

    test('arrows, Home, End and page keys move without a letter', () {
      MonitorAction of(TermEventKind kind, {bool shift = false}) =>
          monitorActionForEvent(TermEvent(kind, shift: shift));
      expect(of(TermEventKind.arrowUp, shift: true), MonitorAction.extendUp);
      expect(
        of(TermEventKind.arrowDown, shift: true),
        MonitorAction.extendDown,
      );
      expect(of(TermEventKind.arrowRight), MonitorAction.focusConsole);
      expect(of(TermEventKind.home), MonitorAction.first);
      expect(of(TermEventKind.end), MonitorAction.last);
      expect(of(TermEventKind.pageUp), MonitorAction.pageUp);
      expect(of(TermEventKind.pageDown), MonitorAction.pageDown);
    });

    test('opens all consoles with either case of G', () {
      expect(monitorActionForEvent(typed('g')), MonitorAction.consolesGrid);
      expect(monitorActionForEvent(typed('G')), MonitorAction.consolesGrid);
    });

    test('maps the lowercase navigation keys to their screen commands', () {
      expect(monitorActionForEvent(typed('d')), MonitorAction.detail);
      expect(monitorActionForEvent(typed('g')), MonitorAction.consolesGrid);
      expect(monitorActionForEvent(typed('n')), MonitorAction.newInstance);
      expect(monitorActionForEvent(typed('+')), MonitorAction.newInstance);
      expect(monitorActionForEvent(typed('p')), MonitorAction.projects);
      expect(monitorActionForEvent(typed('!')), MonitorAction.attention);
      expect(monitorActionForEvent(typed('b')), MonitorAction.bulkMenu);
      expect(monitorActionForEvent(typed('c')), MonitorAction.switchConsumer);
      expect(monitorActionForEvent(typed('r')), MonitorAction.cycleRange);
      expect(monitorActionForEvent(typed('q')), MonitorAction.quit);
    });

    test(
      'maps checkbox keys while preserving the contextual build shortcut',
      () {
        expect(
          monitorActionForEvent(typed(' ')),
          MonitorAction.toggleSelection,
        );
        expect(monitorActionForEvent(typed('a')), MonitorAction.selectAll);
        expect(monitorActionForEvent(typed('v')), MonitorAction.checkNext);
        expect(
          monitorActionForEvent(typed('i')),
          MonitorAction.invertSelection,
        );
        expect(monitorActionForEvent(typed('x')), MonitorAction.clearSelection);
        expect(monitorActionForEvent(typed('b')), MonitorAction.bulkMenu);
        expect(monitorActionForEvent(typed('A')), MonitorAction.none);
        expect(monitorActionForEvent(typed('X')), MonitorAction.kill);
      },
    );

    test('Space sets primary only in the grouped local view', () {
      expect(
        monitorActionForEvent(typed(' '), groupedLocal: true),
        MonitorAction.setPrimary,
      );
      expect(monitorActionForEvent(typed(' ')), MonitorAction.toggleSelection);
      expect(
        monitorActionForEvent(typed('v'), groupedLocal: true),
        MonitorAction.checkNext,
      );
    });

    test(
      'maps both delete keys to deleting the checked or focused servers',
      () {
        expect(
          monitorActionForEvent(const TermEvent(TermEventKind.backspace)),
          MonitorAction.delete,
        );
        expect(
          monitorActionForEvent(const TermEvent(TermEventKind.delete)),
          MonitorAction.delete,
        );
      },
    );

    test('maps w to the workspace card behind the WORKSPACES header', () {
      expect(monitorActionForEvent(typed('w')), MonitorAction.workspaceCard);
    });

    test('maps ctrl+c to quit so the loop can exit cleanly in raw mode', () {
      expect(
        monitorActionForEvent(const TermEvent(TermEventKind.ctrlC)),
        MonitorAction.quit,
      );
    });

    test('does not confuse the two cases of a bound letter', () {
      expect(monitorActionForEvent(typed('r')), MonitorAction.cycleRange);
      expect(monitorActionForEvent(typed('D')), MonitorAction.detail);
      expect(monitorActionForEvent(typed('N')), MonitorAction.none);
      expect(monitorActionForEvent(typed('B')), MonitorAction.none);
      expect(monitorActionForEvent(typed('C')), MonitorAction.none);
      expect(monitorActionForEvent(typed('Q')), MonitorAction.none);
      expect(monitorActionForEvent(typed('W')), MonitorAction.none);
      expect(monitorActionForEvent(typed('s')), MonitorAction.start);
      expect(monitorActionForEvent(typed('x')), MonitorAction.clearSelection);
      expect(monitorActionForEvent(typed('o')), MonitorAction.sort);
    });

    test('maps unbound characters to none', () {
      expect(monitorActionForEvent(typed('y')), MonitorAction.none);
      expect(monitorActionForEvent(typed('4')), MonitorAction.none);
      expect(monitorActionForEvent(typed('')), MonitorAction.none);
    });

    test('maps every unbound event kind to none', () {
      // Derived (not hardcoded) from TermEventKind.values minus the kinds
      // bound above, so a future addition to the enum is automatically
      // covered here instead of silently falling through untested.
      const Set<TermEventKind> bound = <TermEventKind>{
        TermEventKind.arrowUp,
        TermEventKind.wheelUp,
        TermEventKind.arrowDown,
        TermEventKind.wheelDown,
        TermEventKind.enter,
        TermEventKind.escape,
        TermEventKind.ctrlC,
        TermEventKind.tab,
        TermEventKind.char,
        TermEventKind.backspace,
        TermEventKind.delete,
        TermEventKind.arrowRight,
        TermEventKind.home,
        TermEventKind.end,
        TermEventKind.pageUp,
        TermEventKind.pageDown,
        TermEventKind.ctrlK,
      };
      final Iterable<TermEventKind> unbound = TermEventKind.values.where(
        (TermEventKind kind) => !bound.contains(kind),
      );
      for (final TermEventKind kind in unbound) {
        expect(
          monitorActionForEvent(TermEvent(kind)),
          MonitorAction.none,
          reason: '${kind.name} must not be bound',
        );
      }
    });
  });

  group('nextRange', () {
    test('cycles the five ranges back around to the first', () {
      expect(nextRange(const Duration(minutes: 15)), const Duration(hours: 1));
      expect(nextRange(const Duration(hours: 1)), const Duration(hours: 6));
      expect(nextRange(const Duration(hours: 6)), const Duration(hours: 24));
      expect(nextRange(const Duration(hours: 24)), const Duration(days: 7));
      expect(nextRange(const Duration(days: 7)), const Duration(minutes: 15));
    });

    test('falls back to the shortest range for an unlisted duration', () {
      expect(
        nextRange(const Duration(minutes: 7)),
        const Duration(minutes: 15),
      );
      expect(nextRange(Duration.zero), const Duration(minutes: 15));
      expect(nextRange(const Duration(days: 30)), const Duration(minutes: 15));
    });

    test('returns to its starting point after a full cycle', () {
      Duration range = const Duration(minutes: 15);
      for (int step = 0; step < monitorRanges.length; step++) {
        range = nextRange(range);
      }
      expect(range, const Duration(minutes: 15));
    });
  });

  group('monitorRanges', () {
    test('lists the five cycled windows in ascending order', () {
      expect(monitorRanges, <Duration>[
        Duration(minutes: 15),
        Duration(hours: 1),
        Duration(hours: 6),
        Duration(hours: 24),
        Duration(days: 7),
      ]);
    });
  });
}
