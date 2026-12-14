import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:multiplexor/services/addons/addon_resolver.dart';
import 'package:multiplexor/services/content/content_store.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  test(
    'a reviewed content update validates bytes and prior state before replacing a jar',
    () async {
      final directory = Directory.systemTemp.createTempSync('content-review-');
      final resolver = AddonResolver(directory.path);
      addTearDown(() {
        resolver.close();
        directory.deleteSync(recursive: true);
      });
      final store = ContentStore(
        dropinsPath: p.join(directory.path, 'dropins'),
        manifestPath: p.join(directory.path, 'content-lock.yaml'),
        consumer: 'plugin',
        resolver: resolver,
      );
      final dropins = Directory(store.dropinsPath)..createSync();
      final installed = File(p.join(dropins.path, 'example.jar'))
        ..writeAsStringSync('first');
      final previous = {
        'source': 'url',
        'name': 'example',
        'file': 'example.jar',
        'url': 'https://example.invalid/test.jar',
        'sha256': sha256.convert(utf8.encode('first')).toString(),
      };
      File(store.manifestPath).writeAsStringSync(
        jsonEncode({
          'version': 1,
          'consumer': 'plugin',
          'entries': [previous],
        }),
      );
      final next = {
        ...previous,
        'sha256': sha256.convert(utf8.encode('reviewed')).toString(),
      };
      final review = {
        'previous': [previous],
        'installed': {'example': previous['sha256']},
        'next': [next],
      };
      final snapshot = File(p.join(directory.path, 'example.jar'))
        ..writeAsStringSync('changed');
      await expectLater(store.applyReview(review, directory), throwsStateError);
      expect(installed.readAsStringSync(), 'first');
      snapshot.writeAsStringSync('reviewed');
      installed.writeAsStringSync('locally changed');
      await expectLater(store.applyReview(review, directory), throwsStateError);
      expect(installed.readAsStringSync(), 'locally changed');
      installed.writeAsStringSync('first');
      await store.applyReview(review, directory);
      expect(installed.readAsStringSync(), 'reviewed');
      expect(store.read().single['sha256'], next['sha256']);
      await expectLater(store.applyReview(review, directory), throwsStateError);
    },
  );
}
