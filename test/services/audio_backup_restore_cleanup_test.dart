import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:quick_notes/models/note.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/services/backup/attachment_uri_resolver.dart';
import 'package:quick_notes/services/backup/backup_engine.dart';
import 'package:quick_notes/services/backup/backup_format.dart';
import 'package:quick_notes/services/backup/backup_integrity.dart';
import 'package:quick_notes/services/backup/restore_engine.dart';
import 'package:quick_notes/services/backup/zip_decoder.dart';
import 'package:quick_notes/services/backup/zip_encoder.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/session_manager.dart';
import 'package:quick_notes/services/storage_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempRoot;
  late Directory docsDir;
  late Directory backupsDir;
  late Directory audioDir;
  late Directory imagesDir;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    tempRoot = Directory.systemTemp.createTempSync('qn_audio_2c2_');
    docsDir = Directory(p.join(tempRoot.path, 'docs'))..createSync();
    backupsDir = Directory(p.join(tempRoot.path, 'backups'))..createSync();
    audioDir = Directory(p.join(docsDir.path, 'audio'))..createSync();
    imagesDir = Directory(p.join(docsDir.path, 'images'))..createSync();

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall call) async {
        switch (call.method) {
          case 'getApplicationDocumentsDirectory':
          case 'getTemporaryDirectory':
            return docsDir.path;
          default:
            return null;
        }
      },
    );

    SharedPreferences.setMockInitialValues({});
    await DatabaseService.instance.resetForTesting();
    SessionManager().resetForTesting();
    AttachmentUriResolver.resetCacheForTest();
    AttachmentUriResolver.setCustomDocumentsDir(docsDir.path);
  });

  tearDown(() async {
    AttachmentUriResolver.resetCacheForTest();
    await DatabaseService.instance.resetForTesting();
    SessionManager().resetForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      null,
    );
    if (tempRoot.existsSync()) {
      tempRoot.deleteSync(recursive: true);
    }
  });

  Future<void> seedUser(String userId) async {
    await SessionManager().saveSession(
      userId: userId,
      sessionType: SessionType.offline,
    );
    await SessionManager().setOnboardingCompleted();
    await DatabaseService.instance.database;
  }

  Future<void> insertNote(Note note) async {
    final db = await DatabaseService.instance.database;
    await db.insert('notes', note.toMap());
  }

  group('Phase 2C.2A — AttachmentUriResolver audio/', () {
    test('recognizes audio extensions and resolves persistent audio/ first', () {
      expect(AttachmentUriResolver.isAudioAttachmentPath('voice_1.m4a'), isTrue);
      expect(AttachmentUriResolver.isAudioAttachmentPath('attachment://clip.mp3'),
          isTrue);
      expect(AttachmentUriResolver.isAudioAttachmentPath('photo.png'), isFalse);

      final audioCandidates = AttachmentUriResolver.candidatePathsForAttachment(
        docsDir.path,
        'attachment://voice_abc.m4a',
      );
      expect(
        p.normalize(audioCandidates.first),
        equals(p.normalize(p.join(audioDir.path, 'voice_abc.m4a'))),
      );

      final imageCandidates = AttachmentUriResolver.candidatePathsForAttachment(
        docsDir.path,
        'attachment://photo.png',
      );
      expect(
        p.normalize(imageCandidates.first),
        equals(p.normalize(p.join(imagesDir.path, 'photo.png'))),
      );
    });

    test('missing audio file resolves deterministically without throwing', () {
      final resolved = AttachmentUriResolver.resolveLocalPathSync(
        'attachment://missing_voice.m4a',
        docsDirPath: docsDir.path,
      );
      expect(
        p.normalize(resolved),
        equals(p.normalize(p.join(audioDir.path, 'missing_voice.m4a'))),
      );
    });

    test('rejects unsafe traversal segments from standard candidates', () {
      final candidates = AttachmentUriResolver.candidatePathsForAttachment(
        docsDir.path,
        '../outside.m4a',
      );
      expect(
        candidates.any((c) => p.normalize(c).contains('outside.m4a') &&
            !p.isWithin(p.normalize(docsDir.path), p.normalize(c))),
        isFalse,
      );
    });
  });

  group('Phase 2C.2B & 2C.2C — BackupEngine & RestoreEngine audio/', () {
    test('backup includes referenced audio, deduplicates, excludes unreferenced; restore extracts to audio/',
        () async {
      const uid = 'usr_audio_2c2_backup';
      await seedUser(uid);

      final audio1 = File(p.join(audioDir.path, 'voice_one.m4a'))
        ..writeAsBytesSync([1, 2, 3, 4, 5, 6], flush: true);
      final audio2 = File(p.join(audioDir.path, 'voice_two.m4a'))
        ..writeAsBytesSync([10, 20, 30, 40], flush: true);
      final unreferenced = File(p.join(audioDir.path, 'voice_orphan.m4a'))
        ..writeAsBytesSync([99, 98, 97], flush: true);

      final now = DateTime.now().toUtc();
      await insertNote(
        Note(
          id: 'n_audio_1',
          userId: uid,
          title: 'Audio Note',
          content: 'With two clips',
          tags: const [],
          colorValue: 0xFFFFFFFF,
          attachments: [
            {'type': 'voice', 'path': audio1.path, 'duration': 4},
            {'type': 'voice', 'path': audio1.path, 'duration': 4}, // duplicate
            {'type': 'voice', 'path': audio2.path, 'duration': 9},
          ],
          createdAt: now,
          updatedAt: now,
        ),
      );

      final engine = BackupEngine(
        sessionManager: SessionManager(),
        dbService: DatabaseService.instance,
      );
      final backupResult = await engine.createBackup(
        customBackupDir: backupsDir,
        customDocumentsDir: docsDir,
        mode: BackupMode.manual,
      );

      expect(backupResult.success, isTrue, reason: backupResult.error);
      final zipBytes = File(backupResult.filePath!).readAsBytesSync();
      final decoded = ZipDecoder.decode(zipBytes);
      final entryNames = decoded.map((e) => e.name).toSet();
      expect(entryNames.contains('attachments/voice_one.m4a'), isTrue);
      expect(entryNames.contains('attachments/voice_two.m4a'), isTrue);
      expect(entryNames.contains('attachments/voice_orphan.m4a'), isFalse);

      // Delete originals to simulate fresh restore target.
      audio1.deleteSync();
      audio2.deleteSync();
      unreferenced.deleteSync();

      final restoreEngine = RestoreEngine(
        dbService: DatabaseService.instance,
        sessionManager: SessionManager(),
      );
      final restoreResult = await restoreEngine.restoreFromBackup(
        backupFilePath: backupResult.filePath!,
        customDocumentsDir: docsDir,
      );

      expect(restoreResult.success, isTrue,
          reason: restoreResult.error?.message);
      final restored1 = File(p.join(audioDir.path, 'voice_one.m4a'));
      final restored2 = File(p.join(audioDir.path, 'voice_two.m4a'));
      expect(restored1.existsSync(), isTrue);
      expect(restored2.existsSync(), isTrue);
      expect(restored1.readAsBytesSync(), equals([1, 2, 3, 4, 5, 6]));
      expect(restored2.readAsBytesSync(), equals([10, 20, 30, 40]));
      // Ensure audio was NOT duplicated into images/ or root
      expect(File(p.join(imagesDir.path, 'voice_one.m4a')).existsSync(), isFalse);
      expect(File(p.join(docsDir.path, 'voice_one.m4a')).existsSync(), isFalse);
    });

    test('manual backup fails fast when referenced audio file is missing',
        () async {
      const uid = 'usr_audio_2c2_missing';
      await seedUser(uid);
      final now = DateTime.now().toUtc();
      await insertNote(
        Note(
          id: 'n_missing_audio',
          userId: uid,
          title: 'Missing Clip',
          content: 'Missing',
          tags: const [],
          colorValue: 0xFFFFFFFF,
          attachments: [
            {
              'type': 'voice',
              'path': p.join(audioDir.path, 'gone.m4a'),
              'duration': 3,
            },
          ],
          createdAt: now,
          updatedAt: now,
        ),
      );

      final engine = BackupEngine(
        sessionManager: SessionManager(),
        dbService: DatabaseService.instance,
      );
      final result = await engine.createBackup(
        customBackupDir: backupsDir,
        customDocumentsDir: docsDir,
        mode: BackupMode.manual,
      );

      expect(result.success, isFalse);
      expect(result.skippedAttachments, contains('gone.m4a'));
    });

    test('failed restore rollback restores original audio bytes and rejects unsafe archive path',
        () async {
      const uid = 'usr_audio_2c2_rollback';
      await seedUser(uid);

      final originalAudio = File(p.join(audioDir.path, 'keep_me.m4a'))
        ..writeAsBytesSync([5, 4, 3, 2, 1], flush: true);
      final now = DateTime.now().toUtc();
      await insertNote(
        Note(
          id: 'n_keep',
          userId: uid,
          title: 'Keep Note',
          content: 'Original',
          tags: const [],
          colorValue: 0xFFFFFFFF,
          attachments: [
            {'type': 'voice', 'path': originalAudio.path, 'duration': 2},
          ],
          createdAt: now,
          updatedAt: now,
        ),
      );

      final backupEngine = BackupEngine(
        sessionManager: SessionManager(),
        dbService: DatabaseService.instance,
      );
      final goodBackup = await backupEngine.createBackup(
        customBackupDir: backupsDir,
        customDocumentsDir: docsDir,
      );
      expect(goodBackup.success, isTrue);

      final rollbackEngine = RestoreEngine(
        dbService: DatabaseService.instance,
        sessionManager: SessionManager(),
        forcePostCommitVerificationFailure: () => true,
      );
      final failedRestore = await rollbackEngine.restoreFromBackup(
        backupFilePath: goodBackup.filePath!,
        customDocumentsDir: docsDir,
      );

      expect(failedRestore.success, isFalse);
      expect(failedRestore.rolledBack, isTrue);
      expect(originalAudio.existsSync(), isTrue);
      expect(originalAudio.readAsBytesSync(), equals([5, 4, 3, 2, 1]));

      // Ensure unsafe archive path is rejected cleanly.
      final entries = ZipDecoder.decode(File(goodBackup.filePath!).readAsBytesSync());
      final badEntries = <ZipInputEntry>[
        for (final e in entries) ZipInputEntry(name: e.name, bytes: e.data),
        ZipInputEntry(
          name: '${BackupFormat.attachmentsDirectory}/../evil.m4a',
          bytes: [77, 88, 99],
        ),
      ];
      final badZip = ZipEncoder.encode(badEntries);
      final badFile = File(p.join(backupsDir.path, 'bad.qnb'))
        ..writeAsBytesSync(badZip, flush: true);
      final badRestore = await RestoreEngine(
        dbService: DatabaseService.instance,
        sessionManager: SessionManager(),
      ).restoreFromBackup(
        backupFilePath: badFile.path,
        customDocumentsDir: docsDir,
      );
      expect(badRestore.success, isFalse);
      expect(badRestore.error?.type, isNotNull);
      expect(File(p.join(docsDir.path, 'evil.m4a')).existsSync(), isFalse);
    });

    test('failed restore rollback preserves existing A, deletes newly extracted B and C, leaves unrelated U untouched',
        () async {
      const uid = 'usr_audio_2c3_bc_rollback';
      await seedUser(uid);

      // 1. Seed existing audio A (referenced) and unrelated audio U.
      final existingABytes = [1, 3, 5, 7, 9, 11];
      final existingA = File(p.join(audioDir.path, 'existing_a.m4a'))
        ..writeAsBytesSync(existingABytes, flush: true);
      final existingASha = BackupIntegrity.sha256Bytes(existingABytes);

      final unrelatedUBytes = [2, 4, 6, 8, 10];
      final unrelatedU = File(p.join(audioDir.path, 'unrelated_u.m4a'))
        ..writeAsBytesSync(unrelatedUBytes, flush: true);
      final unrelatedUSha = BackupIntegrity.sha256Bytes(unrelatedUBytes);

      final now = DateTime.now().toUtc();
      await insertNote(
        Note(
          id: 'n_existing_a',
          userId: uid,
          title: 'Existing A',
          content: 'Keep A',
          tags: const [],
          colorValue: 0xFFFFFFFF,
          attachments: [
            {'type': 'voice', 'path': existingA.path, 'duration': 2},
          ],
          createdAt: now,
          updatedAt: now,
        ),
      );

      // 2. Build a valid backup containing new audio B and C.
      final newB = File(p.join(audioDir.path, 'new_b.m4a'))
        ..writeAsBytesSync([21, 22, 23, 24, 25], flush: true);
      final newC = File(p.join(audioDir.path, 'new_c.m4a'))
        ..writeAsBytesSync([31, 32, 33, 34, 35, 36], flush: true);

      await insertNote(
        Note(
          id: 'n_new_bc',
          userId: uid,
          title: 'New B and C',
          content: 'Should be rolled back',
          tags: const [],
          colorValue: 0xFFFFFFFF,
          attachments: [
            {'type': 'voice', 'path': newB.path, 'duration': 3},
            {'type': 'voice', 'path': newC.path, 'duration': 4},
          ],
          createdAt: now,
          updatedAt: now,
        ),
      );

      final backupEngine = BackupEngine(
        sessionManager: SessionManager(),
        dbService: DatabaseService.instance,
      );
      final bcBackup = await backupEngine.createBackup(
        customBackupDir: backupsDir,
        customDocumentsDir: docsDir,
        mode: BackupMode.manual,
      );
      expect(bcBackup.success, isTrue, reason: bcBackup.error);

      // Reset disk & DB back to pre-restore state: only A and U on disk, only n_existing_a in DB.
      newB.deleteSync();
      newC.deleteSync();
      final db = await DatabaseService.instance.database;
      await db.delete('notes', where: 'id = ?', whereArgs: ['n_new_bc']);
      expect(newB.existsSync(), isFalse);
      expect(newC.existsSync(), isFalse);

      // 3. Restore backup containing B and C with forced post-commit failure -> rollback.
      final rollbackEngine = RestoreEngine(
        dbService: DatabaseService.instance,
        sessionManager: SessionManager(),
        forcePostCommitVerificationFailure: () => true,
      );
      final failedRestore = await rollbackEngine.restoreFromBackup(
        backupFilePath: bcBackup.filePath!,
        customDocumentsDir: docsDir,
      );

      // 4. Verify rollback outcome.
      expect(failedRestore.success, isFalse);
      expect(failedRestore.rolledBack, isTrue);
      expect(failedRestore.error, isNotNull);

      // Existing A preserved byte-for-byte.
      expect(existingA.existsSync(), isTrue);
      expect(
        BackupIntegrity.sha256Bytes(existingA.readAsBytesSync()),
        equals(existingASha),
      );

      // Newly extracted B and C removed (zero orphans).
      expect(newB.existsSync(), isFalse);
      expect(newC.existsSync(), isFalse);

      // Unrelated U untouched byte-for-byte.
      expect(unrelatedU.existsSync(), isTrue);
      expect(
        BackupIntegrity.sha256Bytes(unrelatedU.readAsBytesSync()),
        equals(unrelatedUSha),
      );
    });
  });

  group('Phase 2C.2D — Safe audio cleanup', () {
    test('deletes unreferenced audio, preserves shared audio, ignores outside paths and missing files',
        () async {
      final unref = File(p.join(audioDir.path, 'unref.m4a'))
        ..writeAsBytesSync([1, 2, 3], flush: true);
      final shared = File(p.join(audioDir.path, 'shared.m4a'))
        ..writeAsBytesSync([4, 5, 6], flush: true);
      final imgFile = File(p.join(imagesDir.path, 'keep.png'))
        ..writeAsBytesSync([7, 8, 9], flush: true);
      final rootAudio = File(p.join(docsDir.path, 'outside.m4a'))
        ..writeAsBytesSync([10, 11], flush: true);

      final deletedCount = await StorageService.cleanupUnreferencedAudioFiles(
        candidatePaths: [
          unref.path,
          shared.path,
          imgFile.path,
          rootAudio.path,
          p.join(audioDir.path, 'already_missing.m4a'),
        ],
        survivingReferencedPaths: [shared.path],
        customDocumentsDir: docsDir,
      );

      expect(deletedCount, equals(1));
      expect(unref.existsSync(), isFalse);
      expect(shared.existsSync(), isTrue);
      expect(imgFile.existsSync(), isTrue);
      expect(rootAudio.existsSync(), isTrue);
    });
  });
}
