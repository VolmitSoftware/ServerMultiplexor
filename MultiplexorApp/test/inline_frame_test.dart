import 'package:multiplexor/utils/prompt/inline_frame.dart';
import 'package:test/test.dart';

void main() {
  group('frameClearMoves', () {
    test('walks up from the frame\'s last row and back to its first', () {
      final ({int up, int erase, int back}) moves = frameClearMoves(
        frameHeight: 6,
      );
      expect(moves.up, 5);
      expect(moves.erase, 6);
      expect(moves.back, 6);
    });

    test('erases as many rows as the frame is tall', () {
      for (final int height in <int>[3, 8, 34]) {
        final ({int up, int erase, int back}) moves = frameClearMoves(
          frameHeight: height,
        );
        // Up to the top row, erase downward from there, back to the top row.
        expect(moves.up + 1, height);
        expect(moves.erase, height);
        expect(moves.back, moves.erase);
      }
    });
  });

  group('clampFrameTop', () {
    test('leaves a frame that fits where it is', () {
      expect(
        clampFrameTop(desiredTop: 5, frameHeight: 16, terminalLines: 27),
        5,
      );
    });

    test('lifts a frame that would run past the last row', () {
      expect(
        clampFrameTop(desiredTop: 20, frameHeight: 16, terminalLines: 27),
        12,
      );
    });

    test('pins a frame taller than the screen to the first row', () {
      expect(
        clampFrameTop(desiredTop: 4, frameHeight: 30, terminalLines: 27),
        1,
      );
    });

    test('never returns a row above the screen', () {
      expect(
        clampFrameTop(desiredTop: -3, frameHeight: 4, terminalLines: 27),
        1,
      );
    });

    test('tolerates a terminal that reports no height', () {
      expect(clampFrameTop(desiredTop: 3, frameHeight: 4, terminalLines: 0), 1);
    });
  });

  group('staleBandTop', () {
    test('erases nothing while the frame stays put', () {
      expect(
        staleBandTop(
          top: 12,
          previousTop: 12,
          frameHeight: 16,
          displaced: false,
          cursorAtBottom: true,
        ),
        12,
      );
    });

    test('erases the rows a pushed-down frame vacated', () {
      expect(
        staleBandTop(
          top: 14,
          previousTop: 12,
          frameHeight: 16,
          displaced: true,
          cursorAtBottom: false,
        ),
        12,
      );
    });

    test('erases a frame height above a frame the terminal scrolled', () {
      expect(
        staleBandTop(
          top: 20,
          previousTop: 20,
          frameHeight: 6,
          displaced: true,
          cursorAtBottom: true,
        ),
        14,
      );
    });

    test('never erases above the first row', () {
      expect(
        staleBandTop(
          top: 12,
          previousTop: 12,
          frameHeight: 16,
          displaced: true,
          cursorAtBottom: true,
        ),
        1,
      );
    });

    test('erases nothing before the first repaint', () {
      expect(
        staleBandTop(
          top: 5,
          previousTop: null,
          frameHeight: 16,
          displaced: false,
          cursorAtBottom: false,
        ),
        5,
      );
    });
  });

  group('staleBandBottom', () {
    test('erases nothing below a frame that stayed put', () {
      expect(
        staleBandBottom(
          top: 12,
          previousTop: 12,
          frameHeight: 16,
          terminalLines: 27,
          displaced: true,
        ),
        27,
      );
    });

    test('erases the tail a frame moved up left behind', () {
      expect(
        staleBandBottom(
          top: 4,
          previousTop: 6,
          frameHeight: 8,
          terminalLines: 27,
          displaced: true,
        ),
        13,
      );
    });

    test('never erases past the last row', () {
      expect(
        staleBandBottom(
          top: 4,
          previousTop: 6,
          frameHeight: 8,
          terminalLines: 10,
          displaced: true,
        ),
        10,
      );
    });
  });
}
