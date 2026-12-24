import 'package:multiplexor/services/projects/project_job_clock.dart';
import 'package:test/test.dart';

void main() {
  test('queue time is split by reason and summed as one phase', () {
    Duration now = Duration.zero;
    final Map<String, Object?> job = <String, Object?>{};
    final ProjectJobClock clock = ProjectJobClock(job, elapsed: () => now);
    clock.wait('dependency');
    now = const Duration(seconds: 4);
    // The scheduler repeats a reason on every pass.
    clock.wait('dependency');
    now = const Duration(seconds: 6);
    clock.wait('memory pressure');
    now = const Duration(milliseconds: 7500);
    clock.wait('dependency');
    now = const Duration(seconds: 8);
    clock.endWait();
    now = const Duration(seconds: 60);
    clock.endWait();
    expect(job['waitSeconds'], <String, Object?>{
      'dependency': 6.5,
      'memory pressure': 1.5,
    });
    expect(job['phaseSeconds'], <String, Object?>{'queue': 8.0});
  });

  test('a failed phase still records its time', () async {
    Duration now = Duration.zero;
    final Map<String, Object?> job = <String, Object?>{};
    final ProjectJobClock clock = ProjectJobClock(job, elapsed: () => now);
    expect(
      await clock.phase('sync', () async {
        now = const Duration(milliseconds: 240);
        return 'synced';
      }),
      'synced',
    );
    await expectLater(
      clock.phase('gradle', () async {
        now += const Duration(seconds: 90);
        throw StateError('exit 1');
      }),
      throwsStateError,
    );
    expect(job['phaseSeconds'], <String, Object?>{'sync': 0.2, 'gradle': 90.0});
    expect(job.containsKey('waitSeconds'), isFalse);
  });
}
