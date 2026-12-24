import 'package:multiplexor/services/projects/project_model.dart';
import 'package:multiplexor/services/projects/project_schedule.dart';
import 'package:multiplexor/services/projects/project_store.dart';
import 'package:multiplexor/services/projects/project_worker.dart';
import 'package:test/test.dart';

void main() {
  test(
    'reuse across environments requires a matching successful build and outputs',
    () {
      final file = {'file': 'app.jar', 'sha256': 'abc', 'size': 123};
      final retained = {
        'fingerprint': 'terminal',
        'runId': 'latest',
        'artifacts': [file],
      };
      final earlier = <String, Object?>{
        'key': 'app:jar',
        'status': 'succeeded',
        'fingerprint': 'dashboard',
        'artifacts': [
          {...file},
        ],
      };
      String? reuse(String input, Map<String, Object?> job) => projectReuseRun(
        key: 'app:jar',
        fingerprint: input,
        retained: retained,
        history: [
          {
            'id': 'first',
            'jobs': [job],
          },
        ],
      );
      expect(reuse('terminal', earlier), 'latest');
      expect(reuse('dashboard', earlier), 'first');
      expect(reuse('edited', earlier), isNull);
      expect(reuse('dashboard', {...earlier, 'status': 'failed'}), isNull);
      expect(reuse('dashboard', {...earlier, 'key': 'other:jar'}), isNull);
      for (final field in ['sha256', 'file', 'size']) {
        expect(
          reuse('dashboard', {
            ...earlier,
            'artifacts': [
              {...file, field: 'changed'},
            ],
          }),
          isNull,
        );
      }
    },
  );

  test('an untested build never answers a request for a tested one', () {
    String? reuse({required bool allowUntested}) => projectReuseRun(
      key: 'app:jar',
      fingerprint: 'same',
      retained: const <String, Object?>{
        'fingerprint': 'same',
        'runId': 'quick',
        'untested': true,
        'artifacts': <Object?>[
          <String, Object?>{'file': 'app.jar', 'untested': true},
        ],
      },
      history: const <Map<String, Object?>>[],
      allowUntested: allowUntested,
    );
    expect(reuse(allowUntested: false), isNull);
    expect(reuse(allowUntested: true), 'quick');
  });

  test('a failed target can retry while unrelated jobs are still active', () {
    final failed = <String, Object?>{'key': 'iris:bukkit', 'status': 'failed'};
    final worker = ProjectWorker(ProjectStore('..'), {
      'id': 'queue-test',
      'targets': ['iris:bukkit', 'other:api', 'other:build'],
      'jobs': [
        failed,
        {'key': 'other:api', 'status': 'succeeded', 'finishedAt': 'done'},
        {'key': 'other:build', 'status': 'running'},
      ],
    });
    expect(worker.usesWorkspace('iris:bukkit', ''), isTrue);
    failed['finishedAt'] = 'done';
    expect(worker.usesWorkspace('iris:bukkit', ''), isFalse);
    expect(worker.usesWorkspace('other:build', ''), isTrue);
    expect(worker.usesWorkspace('other:api', ''), isTrue);
  });

  Map<String, Object?> job(String key, DateTime start, Duration duration) =>
      <String, Object?>{
        'key': key,
        'status': 'succeeded',
        'startedAt': start.toIso8601String(),
        'finishedAt': start.add(duration).toIso8601String(),
      };

  Map<String, Object?> target(String id, {List<String> dependsOn = const []}) =>
      <String, Object?>{
        'id': id,
        'tasks': <String>['build'],
        'dependsOn': dependsOn,
      };

  BuildProject project(String id, List<Map<String, Object?>> targets) =>
      BuildProject.fromJson(<String, Object?>{
        'schema': 1,
        'id': id,
        'name': id,
        'sourceRoot': '/sources',
        'relativePath': id,
        'targets': targets,
      });

  test(
    'estimates use the recent median and unknown targets assume the longest',
    () {
      DateTime start = DateTime.utc(2026, 10, 1);
      Map<String, Duration> estimates = projectDurationEstimates(
        <Map<String, Object?>>[
          <String, Object?>{
            'jobs': <Object?>[
              job('a:one', start, const Duration(minutes: 2)),
              job('b:one', start, const Duration(minutes: 7)),
              <String, Object?>{
                ...job('a:one', start, const Duration(minutes: 90)),
                'reusedFrom': 'older',
              },
            ],
          },
          <String, Object?>{
            'jobs': <Object?>[job('a:one', start, const Duration(minutes: 3))],
          },
          <String, Object?>{
            'jobs': <Object?>[
              job('a:one', start, const Duration(minutes: 40)),
              <String, Object?>{
                ...job('b:one', start, const Duration(minutes: 60)),
                'status': 'failed',
              },
            ],
          },
        ],
        <String>['a:one', 'b:one', 'new:one'],
      );
      expect(estimates['a:one'], const Duration(minutes: 3));
      expect(estimates['b:one'], const Duration(minutes: 7));
      expect(estimates['new:one'], const Duration(minutes: 7));
    },
  );

  test('untested builds do not shorten the estimates of tested ones', () {
    final DateTime start = DateTime.utc(2026, 10, 1);
    final List<Map<String, Object?>> runs = <Map<String, Object?>>[
      <String, Object?>{
        'jobs': <Object?>[
          <String, Object?>{
            ...job('a:one', start, const Duration(minutes: 1)),
            'untested': true,
          },
        ],
      },
      <String, Object?>{
        'jobs': <Object?>[job('a:one', start, const Duration(minutes: 9))],
      },
    ];
    expect(
      projectDurationEstimates(runs, <String>['a:one'])['a:one'],
      const Duration(minutes: 9),
    );
    expect(
      projectDurationEstimates(runs, <String>[
        'a:one',
      ], untested: true)['a:one'],
      const Duration(minutes: 1),
    );
  });

  group('what a target needed before', () {
    Map<String, Object?> built(
      int peak, {
      double? cores,
      int scale = 1,
      Map<String, Object?> extra = const <String, Object?>{},
    }) => <String, Object?>{
      'jobs': <Object?>[
        <String, Object?>{
          'key': 'a:one',
          'status': 'succeeded',
          'peakMemoryMiB': peak,
          'typicalCores': ?cores,
          'allocation': <String, Object?>{'heapScale': scale},
          ...extra,
        },
      ],
    };

    test('its largest recent use counts, with room to grow', () {
      final ProjectNeeds needs = projectNeeds(<Map<String, Object?>>[
        built(2000, cores: 1.2),
        built(8000, cores: 3.4),
        built(3000, cores: 2),
        built(1000),
        built(1000),
        built(90000, cores: 18),
      ])['a:one']!;
      expect(needs.memoryMiB, 10000);
      expect(needs.cores, 5);
      expect(needs.heapScale, 1);
    });

    test('new targets, cancelled and untested builds teach nothing', () {
      expect(
        projectNeeds(<Map<String, Object?>>[
          built(900, extra: <String, Object?>{'status': 'cancelled'}),
          built(900, extra: <String, Object?>{'untested': true}),
          <String, Object?>{
            'jobs': <Object?>[
              <String, Object?>{'key': 'a:one', 'status': 'succeeded'},
            ],
          },
        ]),
        isEmpty,
      );
      expect(const ProjectNeeds().cores, isNull);
      expect(const ProjectNeeds().memoryMiB, isNull);
    });

    test('larger heaps stay while the build uses them', () {
      int scale(Map<String, Object?> latest) => projectNeeds(
        <Map<String, Object?>>[latest, built(1000)],
      )['a:one']!.heapScale;
      expect(scale(built(9000, scale: 2)), 2);
      expect(scale(built(2000, scale: 2)), 1);
      expect(
        scale(
          built(
            9000,
            scale: 2,
            extra: <String, Object?>{'status': 'failed', 'heapExhausted': true},
          ),
        ),
        4,
      );
    });
  });

  test('critical paths include the targets waiting on a prerequisite', () {
    ProjectPlan plan = ProjectPlan(
      <String, BuildProject>{
        'lib': project('lib', <Map<String, Object?>>[target('api')]),
        'app': project('app', <Map<String, Object?>>[
          target('jar', dependsOn: <String>['lib:api']),
        ]),
        'other': project('other', <Map<String, Object?>>[target('jar')]),
      },
      <String>['app:jar', 'other:jar'],
    );
    Map<String, Duration> paths = projectCriticalPaths(plan, <String, Duration>{
      'lib:api': const Duration(minutes: 1),
      'app:jar': const Duration(minutes: 10),
      'other:jar': const Duration(minutes: 5),
    });
    expect(paths['lib:api'], const Duration(minutes: 11));
    expect(paths['app:jar'], const Duration(minutes: 10));
    expect(paths['other:jar'], const Duration(minutes: 5));
  });
}
