import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'project_files.dart';

/// What a source's build files say about inputs the fingerprint cannot see.
class ProjectBuildScan {
  const ProjectBuildScan({required this.unpinned, required this.readsBranch});

  /// The first build file whose result can change while the sources stay the
  /// same, such as one that resolves a SNAPSHOT; null when there is none.
  final String? unpinned;

  /// Branch names are not in the fingerprint, only commits and tags are.
  final bool readsBranch;
}

final RegExp _unpinned = RegExp(
  <String>[
    'snapshot',
    r'\bchanging\b',
    '(?:is|set)Changing',
    r'latest\.(?:release|integration|milestone)',
    r'''[\d.:]\+\s*(?:['"@]|$)''',
    r'''['":=]\s*[\[(\]]\s*(?:\d[\w.\-]*)?\s*,\s*(?:\d[\w.\-]*)?\s*[\])\[]''',
    'mavenLocal',
    r'user\.home',
    'getenv|environmentVariable',
    r'''from\s*[:(=]?\s*['"]https?:''',
    r'openStream|openConnection|HttpClient|HttpURLConnection|undercouch',
    r'\.toURL\(\)|\bnew URL\(',
    r'\b(?:curl|wget|npm|npx|yarn|pnpm)\b',
  ].join('|'),
  caseSensitive: false,
  multiLine: true,
);

final RegExp _branch = RegExp(
  r'symbolic-ref|abbrev-ref|show-current|refs/(?:heads|remotes)|'
  r'\bbranch(?:es)?\b|remote\.origin|git-properties|grgit|jgit',
  caseSensitive: false,
);

// The game reads the version ranges in these, Gradle does not.
const Set<String> _loaderMetadata = <String>{
  'fabric.mod.json',
  'mods.toml',
  'neoforge.mods.toml',
};

ProjectBuildScan scanProjectBuild(ProjectSourceTree tree) {
  String? unpinned;
  bool readsBranch = false;
  for (MapEntry<String, ProjectSourceFile> entry in tree.definitions.entries) {
    Uint8List bytes = File(entry.value.path).readAsBytesSync();
    String text = latin1.decode(bytes);
    if ('${sha256.convert(bytes)}' != entry.value.sha256 ||
        !_loaderMetadata.contains(p.basename(entry.key)) &&
            _unpinned.hasMatch(text)) {
      unpinned ??= entry.key;
    }
    readsBranch = readsBranch || _branch.hasMatch(text);
  }
  return ProjectBuildScan(unpinned: unpinned, readsBranch: readsBranch);
}
