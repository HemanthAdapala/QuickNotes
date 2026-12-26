import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:quick_notes/services/storage_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempRoot;
  late Directory cacheDir;
  late Directory docsDir;

  setUp(() {
    tempRoot = Directory.systemTemp.createTempSync('qn_audio_persist_test_');
    cacheDir = Directory(p.join(tempRoot.path, 'cache'))..createSync();
    docsDir = Directory(p.join(tempRoot.path, 'docs'))..createSync();

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall call) async {
        switch (call.method) {
          case 'getTemporaryDirectory':
            return cacheDir.path;
          case 'getApplicationDocumentsDirectory':
            return docsDir.path;
          default:
            return null;
        }
      },
    );
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      null,
    );
    if (tempRoot.existsSync()) {
      tempRoot.deleteSync(recursive: true);
    }
  });

  File createStagingFile(String name, List<int> bytes) {
    final file = File(p.join(cacheDir.path, name));
    file.writeAsBytesSync(bytes, flush: true);
    return file;
  }

  group('StorageService.persistAudioFile (Phase 2C.1)', () {
    test('1 & 2. creates audio directory and persists audio with .m4a extension',
        () async {
      final bytes = List<int>.generate(256, (i) => i % 251);
      final staging = createStagingFile('staging_one.m4a', bytes);
      final audioDir = Directory(p.join(docsDir.path, 'audio'));
      expect(audioDir.existsSync(), isFalse);

      final persistedPath = await StorageService.persistAudioFile(
        staging.path,
        customDocumentsDir: docsDir,
      );

      expect(audioDir.existsSync(), isTrue);
      expect(p.normalize(p.dirname(persistedPath)),
          equals(p.normalize(audioDir.path)));
      expect(p.extension(persistedPath), equals('.m4a'));
      expect(p.basename(persistedPath), startsWith('voice_'));
      expect(File(persistedPath).existsSync(), isTrue);
      // 8. Destination integrity
      expect(File(persistedPath).readAsBytesSync(), equals(bytes));
      // 9. Staging file cleaned up after successful persistence
      expect(staging.existsSync(), isFalse);
    });

    test('3. UUID filenames are unique across rapid consecutive recordings',
        () async {
      final stagingNames =
          List<String>.generate(20, (_) => StorageService.createAudioStagingFilename());
      expect(stagingNames.toSet().length, equals(20));

      final persistedPaths = <String>{};
      for (var i = 0; i < 10; i++) {
        final staging = createStagingFile(stagingNames[i], [1, 2, 3, i]);
        final persisted = await StorageService.persistAudioFile(
          staging.path,
          customDocumentsDir: docsDir,
        );
        persistedPaths.add(persisted);
      }
      expect(persistedPaths.length, equals(10));
    });

    test('4. filename collision safety never overwrites existing recording',
        () async {
      final firstBytes = [10, 20, 30, 40];
      final secondBytes = [50, 60, 70, 80, 90];

      final staging1 = createStagingFile('s1.m4a', firstBytes);
      final path1 = await StorageService.persistAudioFile(
        staging1.path,
        customDocumentsDir: docsDir,
        idGenerator: () => 'fixed-collision-id',
      );

      final staging2 = createStagingFile('s2.m4a', secondBytes);
      final path2 = await StorageService.persistAudioFile(
        staging2.path,
        customDocumentsDir: docsDir,
        idGenerator: () => 'fixed-collision-id',
      );

      expect(path2, isNot(equals(path1)));
      expect(File(path1).readAsBytesSync(), equals(firstBytes));
      expect(File(path2).readAsBytesSync(), equals(secondBytes));
    });

    test('5. missing source file throws FileSystemException', () async {
      final missingPath = p.join(cacheDir.path, 'does_not_exist.m4a');
      await expectLater(
        StorageService.persistAudioFile(
          missingPath,
          customDocumentsDir: docsDir,
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(Directory(p.join(docsDir.path, 'audio')).existsSync(), isFalse);
    });

    test('6 & 10. empty source file throws and preserves staging file',
        () async {
      final emptyStaging = createStagingFile('empty.m4a', const []);
      await expectLater(
        StorageService.persistAudioFile(
          emptyStaging.path,
          customDocumentsDir: docsDir,
        ),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.message.toLowerCase(),
            'message',
            contains('empty'),
          ),
        ),
      );
      expect(emptyStaging.existsSync(), isTrue);
      expect(Directory(p.join(docsDir.path, 'audio')).existsSync(), isFalse);
    });

    test('7 & 10. persistent write failure throws and preserves staging file',
        () async {
      final bytes = [1, 2, 3, 4, 5];
      final staging = createStagingFile('write_fail.m4a', bytes);

      // Create a regular file where `<docsDir>/audio` directory would be created.
      final blocker = File(p.join(docsDir.path, 'audio'))
        ..writeAsStringSync('blocker');
      expect(blocker.existsSync(), isTrue);

      await expectLater(
        StorageService.persistAudioFile(
          staging.path,
          customDocumentsDir: docsDir,
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(staging.existsSync(), isTrue);
      expect(staging.readAsBytesSync(), equals(bytes));
    });

    test('11. StorageService.clearCache() does not delete finalized recordings',
        () async {
      final tempNoise = createStagingFile('temp_cache_file.tmp', [9, 9, 9]);
      final voiceBytes = [42, 43, 44, 45, 46];
      final staging = createStagingFile('recorded.m4a', voiceBytes);

      final persistedPath = await StorageService.persistAudioFile(
        staging.path,
        customDocumentsDir: docsDir,
      );
      expect(File(persistedPath).existsSync(), isTrue);
      expect(tempNoise.existsSync(), isTrue);

      await StorageService.clearCache();

      expect(tempNoise.existsSync(), isFalse);
      expect(File(persistedPath).existsSync(), isTrue);
      expect(File(persistedPath).readAsBytesSync(), equals(voiceBytes));
    });

    test('12 & 13. attachment list receives path only on successful finalization',
        () async {
      final attachments = <Map<String, dynamic>>[];

      Future<void> tryFinalize(String sourcePath, int duration) async {
        try {
          final persistedPath = await StorageService.persistAudioFile(
            sourcePath,
            customDocumentsDir: docsDir,
          );
          attachments.add({
            'type': 'voice',
            'path': persistedPath,
            'duration': duration,
          });
        } catch (_) {
          // Matches NoteEditorScreen._stopRecording(): never attach on failure.
        }
      }

      // Failure case: empty recording
      final emptyStaging = createStagingFile('bad.m4a', const []);
      await tryFinalize(emptyStaging.path, 0);
      expect(attachments, isEmpty);

      // Failure case: missing file
      await tryFinalize(p.join(cacheDir.path, 'missing.m4a'), 3);
      expect(attachments, isEmpty);

      // Success case: valid recording
      final goodStaging = createStagingFile('good.m4a', [7, 8, 9, 10]);
      await tryFinalize(goodStaging.path, 5);
      expect(attachments.length, equals(1));
      expect(attachments.first['type'], equals('voice'));
      expect(attachments.first['duration'], equals(5));
      expect(File(attachments.first['path'] as String).existsSync(), isTrue);
    });
  });
}
