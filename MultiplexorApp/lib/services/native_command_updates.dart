part of 'native_command_service.dart';

extension _NativeUpdates on NativeCommandService {
  Directory get _reviews {
    final metadata = Directory(context.metadataDir);
    final reviews = Directory(p.join(metadata.path, 'update-reviews'));
    for (final path in [metadata, reviews]) {
      if (FileSystemEntity.typeSync(path.path, followLinks: false) ==
          FileSystemEntityType.notFound) {
        path.createSync();
      }
      _requireReviewEntity(path.path, FileSystemEntityType.directory);
    }
    return reviews;
  }

  void _requireReviewEntity(String path, FileSystemEntityType type) {
    if (FileSystemEntity.typeSync(path, followLinks: false) != type) {
      throw FileSystemException(
        'Expected a regular $type in the update review',
        path,
      );
    }
  }

  Future<int> _dispatchUpdates(List<String> args, _NativeIoBuffer io) async {
    final action = args.firstOrNull;
    final parsed = _parseFlexibleArgs(
      args.skip(1).toList(),
      booleanFlags: {'offline', 'json'},
    );
    final profile = _activeConsumer;
    if (action == 'preview' && parsed.positionals.length <= 1) {
      final target =
          parsed.positionals.firstOrNull ?? _currentInstance(profile);
      if (target != null &&
          !_instanceExists(
            profile,
            _validateSimpleName(target, label: 'instance'),
          )) {
        throw FormatException('Instance not found: $target');
      }
      if (target == null &&
          (parsed.option('jar') != null || parsed.option('mc') != null)) {
        throw const FormatException('A server update needs an instance.');
      }
      final result = await _previewUpdates(profile, target, parsed);
      if (parsed.flag('json')) {
        io.write(jsonEncode(result));
      } else {
        for (final line in result['summary'] as List) {
          io.write(line as String);
        }
        if (result['review'] != null) {
          io.write('Apply with updates apply ${result['review']} <component>');
        }
      }
      return 0;
    }
    if ((action != 'apply' || parsed.positionals.length != 2) &&
        (action != 'discard' || parsed.positionals.length != 1)) {
      throw const FormatException(
        'Use updates preview, updates apply <review-id> <component>, or updates discard <review-id>.',
      );
    }
    final id = parsed.positionals.first;
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(id)) {
      throw const FormatException('Invalid review ID');
    }
    final directory = Directory(p.join(_reviews.path, id));
    _requireReviewEntity(directory.path, FileSystemEntityType.directory);
    final manifestFile = File(p.join(directory.path, 'review.json'));
    _requireReviewEntity(manifestFile.path, FileSystemEntityType.file);
    final manifest = manifestFile.readAsBytesSync();
    if (sha256.convert(manifest).toString() != id) {
      throw StateError('Update review was modified');
    }
    final review = addonObject(jsonDecode(utf8.decode(manifest)));
    if (review['consumer'] != profile.shortName) {
      throw StateError('Select the reviewed consumer: ${review['consumer']}');
    }
    if (action == 'discard') {
      directory.deleteSync(recursive: true);
      io.write('[OK] Discarded review $id');
      return 0;
    }
    final component = parsed.positionals.last;
    final items = addonObject(review['components']);
    if (!items.containsKey(component)) {
      throw FormatException('Component absent from review: $component');
    }
    final item = addonObject(items[component]);
    final name = review['instance'] as String?;
    final artifactDir = Directory(p.join(directory.path, component));
    if (component != 'multiplexor') {
      _requireReviewEntity(artifactDir.path, FileSystemEntityType.directory);
    }
    switch (component) {
      case 'multiplexor':
        final service = _reviewUpdater();
        try {
          if (item['previous'] != service.currentVersion.text) {
            throw StateError('Multiplexor version changed. Preview again.');
          }
          final version = UpdateVersion.parse(addonString(item, 'version'));
          if (!version.isStable ||
              version.compareTo(service.currentVersion) <= 0 ||
              item['file'] !=
                  'multiplexor-v${version.text}-${service.platform?.archiveSuffix}') {
            throw const FormatException('Incompatible Multiplexor update');
          }
          await service.installReviewed(
            SelfUpdateRelease(
              version: version,
              downloadUrl: Uri.parse(addonString(item, 'url')),
              assetName: addonString(item, 'file'),
              sha256: addonString(item, 'sha256'),
              size: item['size'] as int,
            ),
            previousHash: addonString(item, 'previousSha256'),
          );
          if (service.exitRequired) {
            io.write('Exit Multiplexor to finish installation.');
          }
        } finally {
          service.client.close();
        }
      case 'content':
        await _withContentStore(
          profile,
          (store) => store.applyReview(item, artifactDir),
        );
      case 'addons' || 'server':
        if (name == null ||
            !_instanceExists(
              profile,
              _validateSimpleName(name, label: 'instance'),
            )) {
          throw StateError('Reviewed instance is missing');
        }
        final source = _serverSource(profile, name);
        Future<void> requireStopped() async {
          if (jsonEncode(_serverSource(profile, name)) !=
              jsonEncode(review['source'])) {
            throw StateError('Server metadata changed. Preview again.');
          }
          if (await _runtimeStateOf(profile, name) != RuntimeState.stopped) {
            throw StateError(
              'Open runtime console $name and enter list. Wait until nobody is online, enter stop, wait for shutdown, then apply this review.',
            );
          }
        }
        await requireStopped();
        if (component == 'addons') {
          final installer = _reviewAddonInstaller(profile, name, source);
          await installer.apply(
            AddonState.read(installer.instancePath).entries.keys.toSet(),
            report: io.write,
            beforeCommit: requireStopped,
            commit: (operation) =>
                _withDropinSyncLock(profile, name, operation),
            update: true,
            review: item,
            loadReview: artifactDir,
          );
        } else {
          if (await _installedServerHash(profile, name, source) !=
              item['previous']) {
            throw StateError('Server artifact changed. Preview again.');
          }
          if (!{'server.jar', 'installer.jar'}.contains(item['file']) ||
              item['type'] != (source['type'] ?? 'custom')) {
            throw const FormatException(
              'Incompatible reviewed server artifact',
            );
          }
          final jar = p.join(artifactDir.path, addonString(item, 'file'));
          _requireReviewEntity(jar, FileSystemEntityType.file);
          final candidate = await _prepareInstanceUpdate(profile, name, {
            'type': addonString(item, 'type'),
            if (item['mc'] != null) 'mc': addonString(item, 'mc'),
            'jar': jar,
            'expected-sha256': addonString(item, 'sha256'),
          }, io);
          try {
            await requireStopped();
            final backup = await _backupCreate(
              profile,
              name,
              io,
              label: 'before-update',
              includeLogs: false,
              reason: 'reviewed-update',
            );
            await _applyPreparedUpdate(profile, name, candidate, io);
            io.write('[INFO] Restore point: backup restore $name $backup');
          } finally {
            candidate.dispose();
          }
        }
      default:
        throw FormatException('Unknown update component: $component');
    }
    io.write('[OK] Applied reviewed $component update');
    return 0;
  }

  SelfUpdateService _reviewUpdater() {
    final executable = File(
      Platform.resolvedExecutable,
    ).resolveSymbolicLinksSync();
    return SelfUpdateService(
      currentVersion: UpdateVersion.parse(multiplexorVersion),
      executablePath: executable,
      releaseBuild: multiplexorReleaseBuild && isRunningCompiledExecutable(),
      platform: UpdatePlatform.current(),
      store: SelfUpdateStore(SelfUpdateStore.defaultDirectory(), executable),
      client: GithubUpdateClient(),
    );
  }

  AddonInstaller _reviewAddonInstaller(
    ConsumerProfile profile,
    String name,
    Map<String, String> source,
  ) {
    final type = source['type'] ?? 'custom';
    final path = _instanceDir(profile, name);
    return AddonInstaller(
      workspace: context.rootDir,
      instancePath: path,
      serverType: type,
      minecraft:
          inferServerMinecraftVersion(
            serverType: type,
            minecraft: source['mc'],
            jarPaths: [
              ?source['jar'],
              ?source['installer'],
              p.join(path, 'server.jar'),
            ],
          ) ??
          '',
      catalog: AddonCatalog.load(context.rootDir),
    );
  }

  Future<String?> _installedServerHash(
    ConsumerProfile profile,
    String name,
    Map<String, String> source,
  ) async {
    final file = File(
      p.join(
        _instanceDir(profile, name),
        source['launch'] == 'argsfile' ? 'installer.jar' : 'server.jar',
      ),
    );
    return file.existsSync()
        ? _sha256FileStreamed(file)
        : source['artifact_sha256'];
  }

  Future<Map<String, Object?>> _previewUpdates(
    ConsumerProfile profile,
    String? name,
    _FlexibleArgs parsed,
  ) async {
    final offline = parsed.flag('offline');
    final source = name == null ? null : _serverSource(profile, name);
    final summary = <String>[];
    final components = <String, Object?>{};
    final root = _reviews;
    for (final child
        in root.listSync(followLinks: false).whereType<Directory>()) {
      final owner = RegExp(
        r'^\.preview-(\d+)-',
      ).firstMatch(p.basename(child.path));
      if (owner != null && !await _pidRunning(int.parse(owner[1]!))) {
        try {
          child.deleteSync(recursive: true);
        } on PathNotFoundException {
          // Another preview already collected this interrupted download.
        }
      }
    }
    final stage = root.createTempSync('.preview-$pid-');
    Future<void> check(
      String key,
      Future<Map<String, Object?>?> Function() operation,
    ) async {
      try {
        final item = await operation();
        if (item != null) components[key] = item;
      } catch (error) {
        summary.add('$key: check unavailable ($error)');
      }
    }

    try {
      await check('multiplexor', () async {
        final service = _reviewUpdater();
        try {
          if (!service.releaseBuild || offline) {
            summary.add(
              service.releaseBuild
                  ? 'multiplexor: offline'
                  : 'multiplexor: source build',
            );
            return null;
          }
          final release = await service.check();
          if (release == null) {
            summary.add('multiplexor: up to date');
            return null;
          }
          summary.add(
            'multiplexor: ${service.currentVersion.text} → ${release.version.text}  ${release.sha256}',
          );
          return {
            'previous': service.currentVersion.text,
            'previousSha256': await _sha256FileStreamed(
              File(service.executablePath),
            ),
            'version': release.version.text,
            'file': release.assetName,
            'url': release.downloadUrl.toString(),
            'size': release.size,
            'sha256': release.sha256,
          };
        } finally {
          service.client.close();
        }
      });
      await check(
        'content',
        () => _withContentStore(profile, (store) async {
          if (store.read().isEmpty) {
            summary.add('content: none managed');
            return null;
          }
          if (offline) {
            summary.add('content: offline');
            return null;
          }
          final result = await store.previewUpdates(
            Directory(p.join(stage.path, 'content')),
          );
          return _describeChanges('content', result, 'name', summary)
              ? result
              : null;
        }),
      );
      if (name != null && source != null) {
        await check('addons', () async {
          final installer = _reviewAddonInstaller(profile, name, source);
          final state = AddonState.read(installer.instancePath);
          if (state.entries.isEmpty) {
            summary.add('addons ($name): none managed');
            return null;
          }
          if (offline &&
              installer.catalog
                  .expand(state.entries.keys.toSet())
                  .any(
                    (id) => installer.catalog.entries[id]!.sources.any(
                      (s) => s.type != 'file',
                    ),
                  )) {
            summary.add('addons ($name): remote sources unavailable offline');
            return null;
          }
          final dir = Directory(p.join(stage.path, 'addons'));
          await installer.apply(
            state.entries.keys.toSet(),
            update: true,
            saveReview: dir,
            report: (_) {},
            beforeCommit: () async {},
            commit: (_) => throw StateError('Unexpected commit during preview'),
          );
          final result = addonObject(
            jsonDecode(
              File(p.join(dir.path, 'addons.json')).readAsStringSync(),
            ),
          );
          return _describeChanges('addons', result, 'id', summary)
              ? result
              : null;
        });
        await check('server', () async {
          final type = source['type'] ?? 'custom';
          String? jar = parsed.option('jar');
          String? mc = parsed.option('mc');
          if (jar == null) {
            if (type == 'custom' || type == 'velocity') {
              summary.add(
                'server ($name): ${type == 'custom' ? 'supply --jar and --mc for a custom server' : 'managed by network'}',
              );
              return null;
            }
            if (!offline) mc ??= await _resolveLatestMcVersion(type);
            jar = mc == null
                ? _buildLatestJarPath(profile, type)
                : _findCachedJar(
                    profile,
                    type: type,
                    mc: mc,
                    allowLatestFallback: false,
                  );
            if (!offline && mc != null && type != 'spigot') {
              final downloads = Directory(p.join(stage.path, 'downloads'))
                ..createSync();
              jar = await _downloadServerJar(
                downloads.path,
                type,
                mc,
                _serverCreateBuildOptions({}, mc),
                _NativeIoBuffer(stream: false),
              );
            } else if (!offline && mc != null && jar == null) {
              summary.add(
                'server ($name): run build spigot --mc $mc, then preview the compiled JAR',
              );
              return null;
            }
            if (jar == null) {
              summary.add(
                'server ($name): no cached $type artifact for ${mc ?? 'offline review'}',
              );
              return null;
            }
          }
          final original = File(File(jar).resolveSymbolicLinksSync());
          if (!original.path.toLowerCase().endsWith('.jar')) {
            throw const FormatException('Expected a server jar');
          }
          mc = inferServerMinecraftVersion(
            serverType: type,
            minecraft: mc,
            jarPaths: [original.path],
          );
          if (mc == null) {
            throw const FormatException('Supply --mc for this server artifact');
          }
          final dir = Directory(p.join(stage.path, 'server'))..createSync();
          final file = await original.copy(
            p.join(
              dir.path,
              _looksLikeInstallerJar(original.path)
                  ? 'installer.jar'
                  : 'server.jar',
            ),
          );
          final hash = await _sha256FileStreamed(file);
          final previous = await _installedServerHash(profile, name, source);
          if (hash == previous && mc == source['mc']) {
            summary.add('server ($name): up to date ($type $mc)');
            return null;
          }
          summary.add(
            'server ($name): $type ${source['mc'] ?? 'unknown'} → $mc  $hash',
          );
          return {
            'previous': previous,
            'type': type,
            'mc': mc,
            'file': p.basename(file.path),
            'sha256': hash,
          };
        });
      }
      final needsStop =
          name != null &&
          (components.containsKey('addons') ||
              components.containsKey('server')) &&
          await _runtimeStateOf(profile, name) != RuntimeState.stopped;
      if (needsStop) {
        summary.add(
          'Open runtime console $name and enter list. When nobody is online, enter stop and wait for shutdown.',
        );
      }
      String? id;
      if (components.isNotEmpty) {
        for (final dir in stage.listSync().whereType<Directory>()) {
          if (!components.containsKey(p.basename(dir.path))) {
            dir.deleteSync(recursive: true);
          }
        }
        final manifest = utf8.encode(
          jsonEncode({
            'consumer': profile.shortName,
            'instance': name,
            'source': source,
            'created': DateTime.now().toUtc().toIso8601String(),
            'components': components,
          }),
        );
        id = sha256.convert(manifest).toString();
        File(
          p.join(stage.path, 'review.json'),
        ).writeAsBytesSync(manifest, flush: true);
        stage.renameSync(p.join(root.path, id));
      }
      return {
        'instance': name,
        'needsStop': needsStop,
        'review': id,
        'components': components.keys.toList(),
        'summary': summary,
      };
    } finally {
      if (stage.existsSync()) stage.deleteSync(recursive: true);
    }
  }

  bool _describeChanges(
    String component,
    Map<String, Object?> result,
    String key,
    List<String> summary,
  ) {
    final old = component == 'addons'
        ? addonObject(result['previous'])['entries']
        : result['previous'];
    final previous = {
      for (final entry in (old as List).map(addonObject)) entry[key]: entry,
    };
    final installed = addonObject(result['installed']);
    bool changed = false;
    for (final entry in (result['next'] as List).map(addonObject)) {
      final current = previous[entry[key]];
      if (entry['sha256'] == installed[entry[key]] &&
          entry['sha256'] == current?['sha256'] &&
          entry['file'] == current?['file'] &&
          entry['version'] == current?['version'] &&
          entry['version_id'] == current?['version_id'] &&
          entry['versionId'] == current?['versionId'] &&
          entry['source'] == current?['source'] &&
          entry['url'] == current?['url']) {
        continue;
      }
      summary.add(
        '$component: ${entry[key]} ${current?['version'] ?? current?['version_number'] ?? 'installed'} → ${entry['version'] ?? entry['version_number'] ?? entry['file']}  ${entry['sha256']}',
      );
      changed = true;
    }
    if (!changed) summary.add('$component: up to date');
    return changed;
  }
}
