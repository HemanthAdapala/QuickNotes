import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:quick_notes/repositories/auto_backup_settings_repository.dart';
import 'package:quick_notes/services/backup/backup_manifest.dart';
import 'package:quick_notes/services/backup/backup_retention_manager.dart';
import 'package:quick_notes/services/backup/backup_storage_adapter.dart';
import 'package:quick_notes/services/backup/remote_backup_metadata.dart';

class FakeBackupStorageAdapter implements BackupStorageAdapter {
  final List<RemoteBackupMetadata> backups = [];
  final List<String> deletedFileIds = [];
  bool shouldThrowOnDelete = false;
  bool shouldThrowOnList = false;

  @override
  Future<RemoteBackupMetadata> uploadBackup({
    required File localBackupFile,
    required BackupManifest manifest,
  }) async {
    throw UnimplementedError();
  }

  @override
  Future<List<RemoteBackupMetadata>> listBackups() async {
    if (shouldThrowOnList) {
      throw Exception('Remote network failure while listing backups');
    }
    return List.of(backups);
  }

  @override
  Future<File> downloadBackup({
    required String remoteFileId,
    required File destinationLocalFile,
  }) async {
    throw UnimplementedError();
  }

  @override
  Future<void> deleteBackup(String remoteFileId) async {
    if (shouldThrowOnDelete) {
      throw Exception('Remote storage failed to delete file $remoteFileId');
    }
    deletedFileIds.add(remoteFileId);
    backups.removeWhere((b) => b.remoteFileId == remoteFileId);
  }
}

RemoteBackupMetadata createDummyMetadata({
  required String remoteFileId,
  required String fileName,
  required DateTime createdAt,
  int fileSizeBytes = 1024,
  String? backupType,
}) {
  return RemoteBackupMetadata(
    remoteFileId: remoteFileId,
    fileName: fileName,
    fileSizeBytes: fileSizeBytes,
    createdAt: createdAt,
    backupId: 'backup-$remoteFileId',
    formatVersion: 1,
    databaseSchemaVersion: 18,
    appVersion: '1.1.0+2',
    noteCount: 5,
    folderCount: 2,
    taskCount: 3,
    attachmentCount: 0,
    providerUserIdHash: 'hash-$remoteFileId',
    sha256Checksum: 'dummy-sha256-$remoteFileId',
    backupType: backupType,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AutoBackupSettingsRepository repository;
  late BackupRetentionManager retentionManager;
  late Directory tempTestDir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    repository = AutoBackupSettingsRepository(prefs: prefs);
    retentionManager = BackupRetentionManager(settingsRepository: repository);
    tempTestDir = Directory.systemTemp.createTempSync('retention_test_');
  });

  tearDown(() {
    try {
      if (tempTestDir.existsSync()) {
        tempTestDir.deleteSync(recursive: true);
      }
    } catch (_) {}
  });

  group('BackupRetentionManager — Local Retention', () {
    test('retains at most 3 local automatic backups and prunes the oldest', () async {
      final autoDir = Directory(p.join(tempTestDir.path, 'backups', 'auto'))..createSync(recursive: true);

      final format = DateFormat('yyyyMMdd_HHmmss');
      final baseDate = DateTime.utc(2026, 11, 1, 10, 0, 0);

      // Create 5 backup files spaced by 1 hour
      final files = <File>[];
      for (int i = 0; i < 5; i++) {
        final date = baseDate.add(Duration(hours: i));
        final filename = 'quick_notes_backup_${format.format(date)}.qnb';
        final file = File(p.join(autoDir.path, filename))..writeAsStringSync('dummy content $i');
        files.add(file);
      }

      expect(autoDir.listSync().length, equals(5));

      final prunedCount = await retentionManager.pruneLocalBackups(
        autoBackupDir: autoDir,
        maxRetained: 3,
      );

      expect(prunedCount, equals(2));

      // Oldest 2 files (i=0, i=1) should be deleted
      expect(files[0].existsSync(), isFalse);
      expect(files[1].existsSync(), isFalse);

      // Newest 3 files (i=2, i=3, i=4) must remain
      expect(files[2].existsSync(), isTrue);
      expect(files[3].existsSync(), isTrue);
      expect(files[4].existsSync(), isTrue);
    });

    test('ignores .tmp in-progress archives and never deletes them', () async {
      final autoDir = Directory(p.join(tempTestDir.path, 'backups', 'auto'))..createSync(recursive: true);
      final format = DateFormat('yyyyMMdd_HHmmss');
      final baseDate = DateTime.utc(2026, 11, 1, 10, 0, 0);

      // Create 3 valid .qnb files
      for (int i = 0; i < 3; i++) {
        final date = baseDate.add(Duration(hours: i));
        final filename = 'quick_notes_backup_${format.format(date)}.qnb';
        File(p.join(autoDir.path, filename)).writeAsStringSync('valid backup $i');
      }

      // Create an in-progress .tmp file that is chronologically older
      final oldTmp = File(p.join(autoDir.path, 'quick_notes_backup_20261101_080000.qnb.tmp'))
        ..writeAsStringSync('in progress bytes');

      final pruned = await retentionManager.pruneLocalBackups(
        autoBackupDir: autoDir,
        maxRetained: 3,
      );

      expect(pruned, equals(0));
      expect(oldTmp.existsSync(), isTrue, reason: 'In-progress .tmp files must never be pruned');
    });

    test('ignores non-.qnb files entirely', () async {
      final autoDir = Directory(p.join(tempTestDir.path, 'backups', 'auto'))..createSync(recursive: true);

      final otherTxt = File(p.join(autoDir.path, 'notes.txt'))..writeAsStringSync('text');
      final otherJson = File(p.join(autoDir.path, 'data.json'))..writeAsStringSync('{}');

      final pruned = await retentionManager.pruneLocalBackups(
        autoBackupDir: autoDir,
        maxRetained: 1,
      );

      expect(pruned, equals(0));
      expect(otherTxt.existsSync(), isTrue);
      expect(otherJson.existsSync(), isTrue);
    });

    test('does not prune parent manual backup directory', () async {
      final manualDir = Directory(p.join(tempTestDir.path, 'backups'))..createSync(recursive: true);
      final autoDir = Directory(p.join(manualDir.path, 'auto'))..createSync(recursive: true);

      final manualFile = File(p.join(manualDir.path, 'quick_notes_backup_20261101_010000.qnb'))
        ..writeAsStringSync('manual backup');

      final format = DateFormat('yyyyMMdd_HHmmss');
      final baseDate = DateTime.utc(2026, 11, 1, 10, 0, 0);
      for (int i = 0; i < 4; i++) {
        final date = baseDate.add(Duration(hours: i));
        final filename = 'quick_notes_backup_${format.format(date)}.qnb';
        File(p.join(autoDir.path, filename)).writeAsStringSync('auto $i');
      }

      await retentionManager.pruneLocalBackups(autoBackupDir: autoDir, maxRetained: 3);

      expect(manualFile.existsSync(), isTrue, reason: 'Manual backup in parent dir must remain untouched');
    });

    test('handles malformed timestamps by falling back to lastModified date without crashing', () async {
      final autoDir = Directory(p.join(tempTestDir.path, 'backups', 'auto'))..createSync(recursive: true);

      File(p.join(autoDir.path, 'quick_notes_backup_invalid_timestamp.qnb'))
        .writeAsStringSync('corrupt name');
      File(p.join(autoDir.path, 'custom_named_backup.qnb'))
        .writeAsStringSync('custom name');

      expect(() async {
        final pruned = await retentionManager.pruneLocalBackups(
          autoBackupDir: autoDir,
          maxRetained: 1,
        );
        expect(pruned, equals(1));
      }, returnsNormally);
    });

    test('returns 0 when autoBackupDir does not exist or has fewer than maxRetained', () async {
      final nonexistentDir = Directory(p.join(tempTestDir.path, 'does_not_exist'));
      expect(await retentionManager.pruneLocalBackups(autoBackupDir: nonexistentDir), equals(0));

      final emptyDir = Directory(p.join(tempTestDir.path, 'empty'))..createSync();
      expect(await retentionManager.pruneLocalBackups(autoBackupDir: emptyDir), equals(0));
    });
  });

  group('BackupRetentionManager — Google Drive Retention', () {
    const userId = 'user_google_123';
    late FakeBackupStorageAdapter fakeAdapter;

    setUp(() {
      fakeAdapter = FakeBackupStorageAdapter();
    });

    test('retains max 5 automated cloud backups and prunes only automated backups', () async {
      final baseDate = DateTime.utc(2026, 11, 1, 10, 0, 0);

      // Create 7 automated backups
      for (int i = 0; i < 7; i++) {
        final id = 'auto_drive_file_$i';
        final meta = createDummyMetadata(
          remoteFileId: id,
          fileName: 'quick_notes_backup_2026110${i}_100000.qnb',
          createdAt: baseDate.add(Duration(days: i)),
        );
        fakeAdapter.backups.add(meta);
        await retentionManager.recordAutomatedCloudBackup(
          userId: userId,
          remoteFileId: id,
        );
      }

      // Add 2 MANUAL backups that are NOT recorded in repository
      final manual1 = createDummyMetadata(
        remoteFileId: 'manual_drive_file_1',
        fileName: 'quick_notes_backup_20261001_100000.qnb',
        createdAt: baseDate.subtract(const Duration(days: 30)),
      );
      final manual2 = createDummyMetadata(
        remoteFileId: 'manual_drive_file_2',
        fileName: 'quick_notes_backup_20261015_100000.qnb',
        createdAt: baseDate.subtract(const Duration(days: 15)),
      );
      fakeAdapter.backups.addAll([manual1, manual2]);

      expect(fakeAdapter.backups.length, equals(9));

      final prunedCount = await retentionManager.pruneGoogleDriveBackups(
        userId: userId,
        storageAdapter: fakeAdapter,
        maxRetained: 5,
      );

      expect(prunedCount, equals(2));

      // Oldest 2 automated files (0 and 1) must be deleted
      expect(fakeAdapter.deletedFileIds, contains('auto_drive_file_0'));
      expect(fakeAdapter.deletedFileIds, contains('auto_drive_file_1'));

      // Newest 5 automated files (2, 3, 4, 5, 6) must remain
      for (int i = 2; i < 7; i++) {
        expect(fakeAdapter.deletedFileIds, isNot(contains('auto_drive_file_$i')));
      }

      // Manual backups must NEVER be deleted!
      expect(fakeAdapter.deletedFileIds, isNot(contains('manual_drive_file_1')));
      expect(fakeAdapter.deletedFileIds, isNot(contains('manual_drive_file_2')));

      // Deleted IDs must be removed from repository
      final remainingIds = await repository.getAutomatedCloudBackupIds(userId);
      expect(remainingIds, isNot(contains('auto_drive_file_0')));
      expect(remainingIds, isNot(contains('auto_drive_file_1')));
      expect(remainingIds.length, equals(5));
    });

    test('retention failure does not throw or fail callers', () async {
      fakeAdapter.shouldThrowOnDelete = true;

      // Add 2 automated backups with maxRetained = 1
      final meta1 = createDummyMetadata(
        remoteFileId: 'file_1',
        fileName: 'quick_notes_backup_20261101_100000.qnb',
        createdAt: DateTime.utc(2026, 11, 1),
      );
      final meta2 = createDummyMetadata(
        remoteFileId: 'file_2',
        fileName: 'quick_notes_backup_20261102_100000.qnb',
        createdAt: DateTime.utc(2026, 11, 2),
      );
      fakeAdapter.backups.addAll([meta1, meta2]);
      await retentionManager.recordAutomatedCloudBackup(userId: userId, remoteFileId: 'file_1');
      await retentionManager.recordAutomatedCloudBackup(userId: userId, remoteFileId: 'file_2');

      expect(() async {
        final pruned = await retentionManager.pruneGoogleDriveBackups(
          userId: userId,
          storageAdapter: fakeAdapter,
          maxRetained: 1,
        );
        expect(pruned, equals(0));
      }, returnsNormally);
    });

    test('cleans up orphaned cloud IDs if file was deleted remotely', () async {
      await retentionManager.recordAutomatedCloudBackup(userId: userId, remoteFileId: 'remote_exists');
      await retentionManager.recordAutomatedCloudBackup(userId: userId, remoteFileId: 'remote_gone');

      fakeAdapter.backups.add(createDummyMetadata(
        remoteFileId: 'remote_exists',
        fileName: 'backup.qnb',
        createdAt: DateTime.now().toUtc(),
      ));

      await retentionManager.pruneGoogleDriveBackups(
        userId: userId,
        storageAdapter: fakeAdapter,
        maxRetained: 5,
      );

      final ids = await repository.getAutomatedCloudBackupIds(userId);
      expect(ids, contains('remote_exists'));
      expect(ids, isNot(contains('remote_gone')));
    });

    test('returns 0 when user has no automated cloud backups recorded', () async {
      final pruned = await retentionManager.pruneGoogleDriveBackups(
        userId: 'unknown_user',
        storageAdapter: fakeAdapter,
      );
      expect(pruned, equals(0));
    });

    test('recognizes and prunes automatic backups based on explicit backupType=automatic metadata even if local ID tracking is empty', () async {
      final baseDate = DateTime.utc(2026, 11, 1, 10, 0, 0);

      // Create 6 automatic backups identified purely by metadata (NOT recorded in repository)
      for (int i = 0; i < 6; i++) {
        fakeAdapter.backups.add(createDummyMetadata(
          remoteFileId: 'meta_auto_$i',
          fileName: 'quick_notes_backup_2026110${i}_100000.qnb',
          createdAt: baseDate.add(Duration(days: i)),
          backupType: 'automatic',
        ));
      }

      // Add 2 manual backups (backupType is null or manual)
      fakeAdapter.backups.add(createDummyMetadata(
        remoteFileId: 'manual_meta_1',
        fileName: 'quick_notes_backup_20261001_100000.qnb',
        createdAt: baseDate.subtract(const Duration(days: 40)),
        backupType: null,
      ));
      fakeAdapter.backups.add(createDummyMetadata(
        remoteFileId: 'manual_meta_2',
        fileName: 'quick_notes_backup_20261010_100000.qnb',
        createdAt: baseDate.subtract(const Duration(days: 20)),
        backupType: 'manual',
      ));

      // Notice: repository has NO recorded IDs for userId
      final initialIds = await repository.getAutomatedCloudBackupIds(userId);
      expect(initialIds.isEmpty, isTrue);

      final prunedCount = await retentionManager.pruneGoogleDriveBackups(
        userId: userId,
        storageAdapter: fakeAdapter,
        maxRetained: 5,
      );

      // Exactly 1 oldest automatic backup (meta_auto_0) must be pruned
      expect(prunedCount, equals(1));
      expect(fakeAdapter.deletedFileIds, contains('meta_auto_0'));
      expect(fakeAdapter.deletedFileIds, isNot(contains('manual_meta_1')));
      expect(fakeAdapter.deletedFileIds, isNot(contains('manual_meta_2')));
      for (int i = 1; i < 6; i++) {
        expect(fakeAdapter.deletedFileIds, isNot(contains('meta_auto_$i')));
      }
    });
  });
}
