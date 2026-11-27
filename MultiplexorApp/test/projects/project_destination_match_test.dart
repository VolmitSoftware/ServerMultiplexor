import 'package:multiplexor/services/projects/project_model.dart';
import 'package:test/test.dart';

void main() {
  Map<String, Object?> runtime(List<String> platforms, List<String> versions) =>
      <String, Object?>{
        'role': 'runtime',
        'platforms': platforms,
        'minecraftVersions': versions,
      };

  List<Map<String, Object?>> catalog = <Map<String, Object?>>[
    <String, Object?>{
      'id': 'iris',
      'name': 'Iris',
      'targets': <Object?>[
        <String, Object?>{
          'id': 'bukkit',
          'artifacts': <Object?>[
            runtime(<String>['plugin'], <String>['26.1.2', '26.2', '26.3']),
          ],
        },
        <String, Object?>{
          'id': 'api',
          'artifacts': <Object?>[
            <String, Object?>{
              'role': 'api',
              'platforms': <String>['plugin'],
              'minecraftVersions': <String>['26.3'],
            },
          ],
        },
        for (String loader in <String>['fabric', 'forge', 'neoforge'])
          for (String version in <String>['1.21.1', '26.3'])
            <String, Object?>{
              'id': '$loader-$version',
              'artifacts': <Object?>[
                runtime(<String>[loader], <String>[version]),
              ],
            },
      ],
    },
    <String, Object?>{
      'id': 'adapt',
      'name': 'Adapt',
      'targets': <Object?>[
        <String, Object?>{
          'id': 'bukkit',
          'artifacts': <Object?>[
            runtime(<String>['plugin'], <String>['26.1.2-26.3']),
          ],
        },
      ],
    },
  ];
  List<String> iris = <String>[
    'iris:bukkit',
    'iris:api',
    for (String loader in <String>['fabric', 'forge', 'neoforge'])
      for (String version in <String>['1.21.1', '26.3'])
        'iris:$loader-$version',
  ];
  Map<String, Object?> dropins = <String, Object?>{
    'name': 'dropins',
    'kind': 'dropins',
    'platform': 'plugin',
    'minecraft': '26.3',
  };
  Map<String, Object?> desktop = <String, Object?>{
    'name': 'desktop',
    'kind': 'directory',
    'path': '/tmp/builds',
  };

  test('a plugin 26.3 destination picks only the matching runtime target', () {
    expect(
      projectTargetsForDestinations(catalog, iris, <Map<String, Object?>>[
        dropins,
      ]),
      <String>['iris:bukkit'],
    );
  });

  test('a destination that takes every jar stops the narrowing', () {
    expect(
      projectTargetsForDestinations(catalog, iris, <Map<String, Object?>>[
        dropins,
        desktop,
      ]),
      isEmpty,
    );
  });

  test('version ranges and several destinations widen the selection', () {
    Map<String, Object?> fabric = <String, Object?>{
      'name': 'fabric',
      'kind': 'remote',
      'platform': 'fabric',
      'minecraft': '26.3',
    };
    expect(
      projectTargetsForDestinations(
        catalog,
        <String>[...iris, 'adapt:bukkit'],
        <Map<String, Object?>>[dropins, fabric],
      ),
      <String>['iris:bukkit', 'iris:fabric-26.3', 'adapt:bukkit'],
    );
  });

  test('destinations without a platform or version narrow nothing', () {
    expect(projectDestinationFilters(desktop), isFalse);
    expect(projectDestinationFilters(dropins), isTrue);
    expect(
      projectTargetsForDestinations(catalog, iris, <Map<String, Object?>>[
        desktop,
      ]),
      isEmpty,
    );
  });

  test('artifact matching honours role, platform and version ranges', () {
    expect(
      projectArtifactMatches(
        dropins,
        runtime(<String>['plugin'], <String>['26.1.2-26.3']),
      ),
      isTrue,
    );
    expect(
      projectArtifactMatches(
        dropins,
        runtime(<String>['plugin'], <String>['26.1.2', '26.2']),
      ),
      isFalse,
    );
    expect(
      projectArtifactMatches(dropins, <String, Object?>{
        'role': 'api',
        'platforms': <String>['plugin'],
      }),
      isFalse,
    );
    expect(
      projectArtifactMatches(desktop, runtime(<String>['forge'], <String>[])),
      isTrue,
    );
  });

  test('resource packs match only folder destinations', () {
    Map<String, Object?> pack = <String, Object?>{
      'role': 'runtime',
      'type': 'resourcepack',
      'platforms': <String>[],
      'minecraftVersions': <String>['26.1-26.3'],
    };
    expect(projectArtifactMatches(desktop, pack), isTrue);
    expect(
      projectArtifactMatches(<String, Object?>{
        ...desktop,
        'minecraft': '26.3',
      }, pack),
      isTrue,
    );
    expect(
      projectArtifactMatches(<String, Object?>{
        ...desktop,
        'minecraft': '1.21.1',
      }, pack),
      isFalse,
    );
    for (Map<String, Object?> server in <Map<String, Object?>>[
      dropins,
      <String, Object?>{'name': 'server', 'kind': 'instance'},
      <String, Object?>{
        'name': 'panel',
        'kind': 'remote',
        'platform': 'plugin',
      },
    ]) {
      expect(projectArtifactMatches(server, pack), isFalse);
    }
    expect(
      projectArtifactMatches(desktop, <String, Object?>{
        ...pack,
        'type': 'shader',
      }),
      isFalse,
    );
    expect(
      projectArtifactMatches(<String, Object?>{
        'name': 'server',
        'kind': 'instance',
      }, runtime(<String>['plugin'], <String>[])),
      isTrue,
    );
  });

  test('declared artifacts default to jars and check resource packs', () {
    ProjectArtifact jar = ProjectArtifact.fromJson(<String, Object?>{
      'path': 'build/app.jar',
      'platforms': <String>['plugin'],
    });
    expect(jar.type, 'jar');
    expect(jar.toJson().containsKey('type'), isFalse);
    ProjectArtifact pack = ProjectArtifact.fromJson(<String, Object?>{
      'path': 'pack/build/packs/Adapt Pack v3.0.0 [26.x].zip',
      'role': 'runtime',
      'type': 'resourcepack',
      'minecraftVersions': <String>['26.1-26.3'],
    });
    expect(pack.toJson()['type'], 'resourcepack');
    expect(ProjectArtifact.fromJson(pack.toJson()).type, 'resourcepack');
    for (Map<String, Object?> bad in <Map<String, Object?>>[
      <String, Object?>{'path': 'build/pack.jar', 'type': 'resourcepack'},
      <String, Object?>{
        'path': 'build/pack.zip',
        'type': 'resourcepack',
        'platforms': <String>['plugin'],
      },
      <String, Object?>{'path': 'build/pack.zip', 'type': 'shader'},
    ]) {
      expect(
        () => ProjectArtifact.fromJson(bad),
        throwsFormatException,
        reason: '$bad',
      );
    }
  });

  test('unreadable versions never match and never throw', () {
    expect(projectMinecraftCompatible('26.3', <String>['1.21.x']), isFalse);
    expect(
      projectMinecraftCompatible('26.3', <String>['26.x', '26.1-26.3']),
      isTrue,
    );
    expect(projectMinecraftCompatible('latest', <String>['26.3']), isFalse);
    expect(
      projectMinecraftCompatible('26.3', <String>['99999999999999999999']),
      isFalse,
    );
    expect(
      projectArtifactMatches(
        <String, Object?>{'minecraft': '26.3'},
        <String, Object?>{'role': 'runtime', 'minecraftVersions': 'bad'},
      ),
      isFalse,
    );
    List<Map<String, Object?>> damaged = <Map<String, Object?>>[
      <String, Object?>{
        'id': 'bad',
        'targets': <Object?>[
          <String, Object?>{
            'id': 'bukkit',
            'artifacts': <Object?>[
              runtime(<String>['plugin'], <String>['1.21.x']),
            ],
          },
        ],
      },
      ...catalog,
    ];
    expect(
      projectTargetsForDestinations(
        damaged,
        <String>['bad:bukkit', 'iris:bukkit'],
        <Map<String, Object?>>[dropins],
      ),
      <String>['iris:bukkit'],
    );
  });

  test('declared artifacts must name exact versions or ranges', () {
    ProjectArtifact artifact(List<String> versions) =>
        ProjectArtifact.fromJson(<String, Object?>{
          'path': 'build/app.jar',
          'platforms': <String>['plugin'],
          'minecraftVersions': versions,
        });
    expect(
      artifact(<String>['26.1.2', '26.1-26.3']).minecraftVersions,
      <String>['26.1.2', '26.1-26.3'],
    );
    for (String bad in <String>['1.21.x', '26.1-', '26.3-26.1', '1-2-3', '']) {
      expect(
        () => artifact(<String>[bad]),
        throwsA(
          isA<FormatException>().having(
            (FormatException error) => error.message,
            'message',
            contains('build/app.jar'),
          ),
        ),
        reason: bad,
      );
    }
  });
}
