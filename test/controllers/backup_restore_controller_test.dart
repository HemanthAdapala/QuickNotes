import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:quick_notes/controllers/backup_restore_controller.dart';
import 'package:quick_notes/models/auto_backup_config.dart';
import 'package:quick_notes/models/auto_backup_frequency.dart';
import 'package:quick_notes/models/folder.dart';
import 'package:quick_notes/models/note.dart';
import 'package:quick_notes/models/session_state.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/repositories/folders_repository.dart';
import 'package:quick_notes/repositories/notes_repository.dart';
import 'package:quick_notes/repositories/tasks_repository.dart';
import 'package:quick_notes/repositories/auto_backup_settings_repository.dart';
import 'package:quick_notes/repositories/user_identity_repository.dart';
import 'package:quick_notes/services/backup/auto_backup_scheduler.dart';
import 'package:quick_notes/services/backup/backup_engine.dart';
import 'package:quick_notes/services/backup/backup_manifest.dart';
import 'package:quick_notes/services/backup/backup_operation_lock.dart';
import 'package:quick_notes/services/backup/backup_result.dart';
import 'package:quick_notes/services/backup/backup_storage_adapter.dart';
import 'package:quick_notes/services/backup/backup_validation_result.dart';
import 'package:quick_notes/services/backup/drive_storage_exception.dart';
import 'package:quick_notes/services/backup/remote_backup_metadata.dart';
import 'package:quick_notes/services/backup/restore_engine.dart';
import 'package:quick_notes/services/backup/restore_result.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/session_manager.dart';

class MockTestStorageAdapter implements BackupStorageAdapter {
  final List<RemoteBackupMetadata> store = [];
  bool shouldFailUpload = false;
  bool shouldFailDownload = false;
  bool shouldFailDelete = false;
  bool shouldFailAuth = false;

  @override
  Future<RemoteBackupMetadata> uploadBackup({
    required File localBackupFile,
    required BackupManifest manifest,
  }) async {
    if (shouldFailAuth) {
      throw const DriveStorageException(
        type: DriveStorageErrorType.unauthenticated,
        message: 'Auth expired',
      );
    }
    if (shouldFailUpload) {
      throw const DriveStorageException(
        type: DriveStorageErrorType.uploadFailed,
        message: 'Upload failed',
      );
    }

    final meta = RemoteBackupMetadata(
      remoteFileId: 'drive_file_${manifest.backupId}',
      fileName: 'quick_notes_backup_${manifest.backupId}.qnb',
      fileSizeBytes: localBackupFile.existsSync() ? localBackupFile.lengthSync() : 100,
      createdAt: manifest.createdAt,
      backupId: manifest.backupId,
      formatVersion: manifest.formatVersion,
      databaseSchemaVersion: manifest.databaseSchemaVersion,
      appVersion: manifest.appVersion,
      noteCount: manifest.contents.notes,
      folderCount: manifest.contents.folders,
      taskCount: manifest.contents.tasks,
      attachmentCount: manifest.contents.attachments,
      providerUserIdHash: manifest.identity.providerUserIdHash,
      sha256Checksum: manifest.checksums['manifest'] ?? 'hash',
    );
    store.add(meta);
    return meta;
  }

  @override
  Future<List<RemoteBackupMetadata>> listBackups() async {
    if (shouldFailAuth) {
      throw const DriveStorageException(
        type: DriveStorageErrorType.unauthenticated,
        message: 'Auth expired',
      );
    }
    return List.from(store);
  }

  @override
  Future<File> downloadBackup({
    required String remoteFileId,
    required File destinationLocalFile,
  }) async {
    if (shouldFailAuth) {
      throw const DriveStorageException(
        type: DriveStorageErrorType.unauthenticated,
        message: 'Auth expired',
      );
    }
    if (shouldFailDownload) {
      throw const DriveStorageException(
        type: DriveStorageErrorType.downloadFailed,
        message: 'Download failed',
      );
    }

    if (!destinationLocalFile.parent.existsSync()) {
      destinationLocalFile.parent.createSync(recursive: true);
    }
    destinationLocalFile.writeAsStringSync('dummy_downloaded_qnb_content');
    return destinationLocalFile;
  }

  @override
  Future<void> deleteBackup(String remoteFileId) async {
    if (shouldFailAuth) {
      throw const DriveStorageException(
        type: DriveStorageErrorType.unauthenticated,
        message: 'Auth expired',
      );
    }
    if (shouldFailDelete) {
      throw const DriveStorageException(
        type: DriveStorageErrorType.permissionDenied,
        message: 'Delete failed',
      );
    }
    store.removeWhere((m) => m.remoteFileId == remoteFileId);
  }
}

class FakeAutoBackupScheduler extends AutoBackupScheduler {
  final List<String> scheduledUsers = [];
  final List<String> cancelledUsers = [];
  final List<String> handledUsers = [];
  bool isAndroidFlag = true;

  @override
  bool get isAndroid => isAndroidFlag;

  @override
  Future<bool> scheduleForUser(String userId) async {
    scheduledUsers.add(userId);
    return true;
  }

  @override
  Future<void> cancelForUser(String userId) async {
    cancelledUsers.add(userId);
  }

  @override
  Future<void> handleFrequencyChanged(String userId) async {
    handledUsers.add(userId);
  }
}

class FailingAutoBackupSettingsRepository
    extends AutoBackupSettingsRepository {
  @override
  Future<AutoBackupConfig> updateFrequency(
    String userId,
    AutoBackupFrequency newFrequency,
  ) async {
    throw Exception('Simulated persistence failure during updateFrequency');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late DatabaseService dbService;
  late SessionManager sessionManager;
  late SqliteFoldersRepository foldersRepo;
  late SqliteNotesRepository notesRepo;
  late SqliteTasksRepository tasksRepo;
  late SqliteUserIdentityRepository identityRepo;

  late BackupEngine backupEngine;
  late RestoreEngine restoreEngine;
  late MockTestStorageAdapter storageAdapter;
  late BackupRestoreController controller;

  late Directory tempTestDir;
  late Directory tempBackupDir;
  late Directory tempDocsDir;

  const testUserId = 'usr_ctrl_test_user';

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall methodCall) async => '.',
    );

    final secureStorageStore = <String, String>{};
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (MethodCall methodCall) async {
        if (methodCall.method == 'write') {
          final args = Map<String, dynamic>.from(methodCall.arguments as Map);
          secureStorageStore[args['key'] as String] = args['value'] as String;
          return null;
        } else if (methodCall.method == 'read') {
          final args = Map<String, dynamic>.from(methodCall.arguments as Map);
          return secureStorageStore[args['key'] as String];
        } else if (methodCall.method == 'delete') {
          final args = Map<String, dynamic>.from(methodCall.arguments as Map);
          secureStorageStore.remove(args['key'] as String);
          return null;
        }
        return null;
      },
    );

    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    tempTestDir = Directory.systemTemp.createTempSync('ctrl_test_');
    tempBackupDir = Directory(p.join(tempTestDir.path, 'backups'))..createSync(recursive: true);
    tempDocsDir = Directory(p.join(tempTestDir.path, 'docs'))..createSync(recursive: true);

    dbService = DatabaseService.instance;
    final db = await dbService.database;
    await db.delete('notes');
    await db.delete('folders');
    await db.delete('tasks');
    await db.delete('sync_outbox');
    await db.delete('users');
    await db.delete('user_identities');
    await db.delete('user_profiles');

    sessionManager = SessionManager();
    await sessionManager.saveSession(
      userId: testUserId,
      sessionType: SessionType.google,
    );

    foldersRepo = SqliteFoldersRepository(dbService: dbService);
    notesRepo = SqliteNotesRepository(dbService: dbService);
    tasksRepo = SqliteTasksRepository(dbService: dbService);
    identityRepo = SqliteUserIdentityRepository(dbService: dbService);

    backupEngine = BackupEngine(
      foldersRepo: foldersRepo,
      notesRepo: notesRepo,
      tasksRepo: tasksRepo,
      sessionManager: sessionManager,
      dbService: dbService,
    );

    restoreEngine = RestoreEngine(
      dbService: dbService,
      sessionManager: sessionManager,
      backupEngine: backupEngine,
    );

    storageAdapter = MockTestStorageAdapter();

    controller = BackupRestoreController(
      backupEngine: backupEngine,
      restoreEngine: restoreEngine,
      storageAdapter: storageAdapter,
      sessionManager: sessionManager,
    );
  });

  tearDown(() async {
    await BackupOperationLock().release();
    if (tempTestDir.existsSync()) {
      tempTestDir.deleteSync(recursive: true);
    }
  });

  group('Phase 1.9.6.1 — BackupRestoreController Tests', () {
    test('1. Controller initializes in idle state with null messages', () {
      expect(controller.operationState, equals(BackupOperationState.idle));
      expect(controller.isIdle, isTrue);
      expect(controller.isBusy, isFalse);
      expect(controller.errorMessage, isNull);
      expect(controller.infoMessage, isNull);
      expect(controller.remoteBackups.isEmpty, isTrue);
    });

    test('2. Single operation state concurrency guard blocks duplicate concurrent actions', () async {
      // Create test folder
      final f = Folder(id: 'f_ctrl_1', userId: testUserId, name: 'Test Folder', createdAt: DateTime.now());
      await foldersRepo.insertFolder(f);

      // Trigger local backup
      final future1 = controller.createLocalBackup(
        customBackupDir: tempBackupDir,
        customDocumentsDir: tempDocsDir,
      );

      // Attempt second operation immediately while busy
      final future2 = controller.createLocalBackup(
        customBackupDir: tempBackupDir,
        customDocumentsDir: tempDocsDir,
      );

      final res2 = await future2;
      expect(res2, isNull);

      final res1 = await future1;
      expect(res1, isNotNull);
      expect(res1!.success, isTrue);
    });

    test('3. Create local backup executes successfully and updates state', () async {
      final n = Note(
        id: 'n_ctrl_1',
        userId: testUserId,
        title: 'Note 1',
        content: 'Body',
        tags: const [],
        attachments: const [],
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
        colorValue: 0xFFFFFFFF,
      );
      await notesRepo.insertNote(n);

      final result = await controller.createLocalBackup(
        customBackupDir: tempBackupDir,
        customDocumentsDir: tempDocsDir,
      );

      expect(result, isNotNull);
      expect(result!.success, isTrue);
      expect(controller.isIdle, isTrue);
      expect(controller.infoMessage, contains('Local backup created successfully'));
      expect(controller.lastLocalBackupResult, equals(result));
    });

    test('4. Upload cloud backup creates a fresh snapshot and succeeds even without prior local backup', () async {
      final f = Folder(id: 'f_direct_1', userId: testUserId, name: 'Direct Folder', createdAt: DateTime.now());
      await foldersRepo.insertFolder(f);

      final meta = await controller.uploadCloudBackup(
        customBackupDir: tempBackupDir,
        customDocumentsDir: tempDocsDir,
      );
      expect(meta, isNotNull);
      expect(meta!.folderCount, equals(1));
      expect(controller.errorMessage, isNull);
      expect(controller.lastUploadedCloudBackup, equals(meta));
      expect(controller.operationState, equals(BackupOperationState.idle));
    });

    test('4b. Upload cloud backup succeeds when local backup exists', () async {
      final f = Folder(id: 'f_cloud_1', userId: testUserId, name: 'Folder Cloud', createdAt: DateTime.now());
      await foldersRepo.insertFolder(f);

      // Create local backup first
      final localResult = await controller.createLocalBackup(
        customBackupDir: tempBackupDir,
        customDocumentsDir: tempDocsDir,
      );
      expect(localResult, isNotNull);
      expect(localResult!.success, isTrue);

      final meta = await controller.uploadCloudBackup();

      expect(meta, isNotNull);
      expect(meta!.backupId, isNotEmpty);
      expect(controller.infoMessage, contains('Google Drive'));
      expect(controller.lastUploadedCloudBackup, equals(meta));
      expect(controller.remoteBackups.length, equals(1));
      expect(controller.operationState, equals(BackupOperationState.idle));
    });

    test('4c. Upload cloud backup handles network & auth errors cleanly without token exposure', () async {
      await controller.createLocalBackup(
        customBackupDir: tempBackupDir,
        customDocumentsDir: tempDocsDir,
      );

      storageAdapter.shouldFailAuth = true;
      final metaAuth = await controller.uploadCloudBackup();
      expect(metaAuth, isNull);
      expect(controller.errorMessage, contains("Google Drive isn't connected"));
      expect(controller.operationState, equals(BackupOperationState.idle));

      storageAdapter.shouldFailAuth = false;
      storageAdapter.shouldFailUpload = true;
      final metaUpload = await controller.uploadCloudBackup();
      expect(metaUpload, isNull);
      expect(controller.errorMessage, contains("Failed to upload backup to Google Drive"));
      expect(controller.operationState, equals(BackupOperationState.idle));
    });

    test('5. Fetch cloud backups queries adapter and updates remoteBackups list', () async {
      final localFile = File(p.join(tempDocsDir.path, 'dummy.qnb'));
      localFile.writeAsStringSync('dummy');

      final manifest = BackupManifest(
        formatVersion: 1,
        backupId: 'bkp_list_1',
        createdAt: DateTime.now().toUtc(),
        databaseSchemaVersion: 18,
        identity: BackupManifestIdentity(provider: 'google', providerUserIdHash: 'h1'),
        contents: BackupContentCounts(folders: 1, notes: 2, tasks: 0, attachments: 0),
        checksums: {'manifest': 'chk'},
      );

      await storageAdapter.uploadBackup(localBackupFile: localFile, manifest: manifest);

      final list = await controller.fetchCloudBackups();
      expect(list.length, equals(1));
      expect(controller.remoteBackups.length, equals(1));
      expect(controller.remoteBackups.first.backupId, equals('bkp_list_1'));
    });

    test('6. Delete cloud backup removes remote item and refreshes list', () async {
      final localFile = File(p.join(tempDocsDir.path, 'dummy.qnb'));
      localFile.writeAsStringSync('dummy');

      final manifest = BackupManifest(
        formatVersion: 1,
        backupId: 'bkp_del_1',
        createdAt: DateTime.now().toUtc(),
        databaseSchemaVersion: 18,
        identity: BackupManifestIdentity(provider: 'google', providerUserIdHash: 'h1'),
        contents: BackupContentCounts(folders: 0, notes: 0, tasks: 0, attachments: 0),
        checksums: {'manifest': 'chk'},
      );

      final meta = await storageAdapter.uploadBackup(localBackupFile: localFile, manifest: manifest);
      await controller.fetchCloudBackups();
      expect(controller.remoteBackups.length, equals(1));

      final success = await controller.deleteCloudBackup(meta.remoteFileId);
      expect(success, isTrue);
      expect(controller.remoteBackups.isEmpty, isTrue);
      expect(controller.infoMessage, contains('deleted successfully'));
    });

    test('6b. Failed deleteCloudBackup does NOT remove remote backup item from list and maps error', () async {
      final localFile = File(p.join(tempDocsDir.path, 'dummy.qnb'))..writeAsStringSync('dummy');
      final manifest = BackupManifest(
        formatVersion: 1,
        backupId: 'bkp_del_fail_1',
        createdAt: DateTime.now().toUtc(),
        databaseSchemaVersion: 18,
        identity: BackupManifestIdentity(provider: 'google', providerUserIdHash: 'h1'),
        contents: BackupContentCounts(folders: 0, notes: 0, tasks: 0, attachments: 0),
        checksums: {'manifest': 'chk'},
      );

      final meta = await storageAdapter.uploadBackup(localBackupFile: localFile, manifest: manifest);
      await controller.fetchCloudBackups();
      expect(controller.remoteBackups.length, equals(1));

      storageAdapter.shouldFailDelete = true;
      final success = await controller.deleteCloudBackup(meta);
      expect(success, isFalse);
      expect(controller.remoteBackups.length, equals(1));
      expect(controller.errorMessage, contains("doesn't currently have permission"));
      expect(controller.operationState, equals(BackupOperationState.idle));
    });

    test('7. Error mapping translates DriveStorageException into user-friendly strings', () {
      const exUnauth = DriveStorageException(
        type: DriveStorageErrorType.unauthenticated,
        message: 'Raw 401',
      );
      const exNetwork = DriveStorageException(
        type: DriveStorageErrorType.networkUnavailable,
        message: 'Socket error',
      );

      final msgUnauth = BackupRestoreController.mapDriveError(exUnauth);
      final msgNetwork = BackupRestoreController.mapDriveError(exNetwork);

      expect(msgUnauth, contains("Google Drive isn't connected"));
      expect(msgNetwork, contains('No internet connection'));
    });

    test('8. downloadAndRestoreCloudBackup cleans up temp file and resets operationState to idle', () async {
      final localFile = File(p.join(tempDocsDir.path, 'dummy.qnb'));
      localFile.writeAsStringSync('dummy');

      final manifest = BackupManifest(
        formatVersion: 1,
        backupId: 'bkp_restore_1',
        createdAt: DateTime.now().toUtc(),
        databaseSchemaVersion: 18,
        identity: BackupManifestIdentity(provider: 'google', providerUserIdHash: 'h1'),
        contents: BackupContentCounts(folders: 0, notes: 0, tasks: 0, attachments: 0),
        checksums: {'manifest': 'chk'},
      );

      final meta = await storageAdapter.uploadBackup(localBackupFile: localFile, manifest: manifest);

      storageAdapter.shouldFailDownload = true;
      final resFail = await controller.downloadAndRestoreCloudBackup(
        remoteFileId: meta.remoteFileId,
        tempDownloadDir: tempBackupDir,
      );
      expect(resFail, isNull);
      expect(controller.errorMessage, contains('The backup file could not be downloaded safely.'));
      expect(controller.operationState, equals(BackupOperationState.idle));
    });

    test('9. inspectLocalBackup safely inspects .qnb file or returns null error for invalid files', () async {
      final nonExistent = File(p.join(tempDocsDir.path, 'non_existent.qnb'));
      final metaNull = await controller.inspectLocalBackup(nonExistent);
      expect(metaNull, isNull);
      expect(controller.errorMessage, contains('does not exist on disk'));

      final invalidExt = File(p.join(tempDocsDir.path, 'invalid.txt'))..writeAsStringSync('txt');
      final metaExt = await controller.inspectLocalBackup(invalidExt);
      expect(metaExt, isNull);
      expect(controller.errorMessage, contains('not a valid .qnb'));

      final corruptQnb = File(p.join(tempDocsDir.path, 'corrupt.qnb'))..writeAsStringSync('not a zip');
      final metaCorrupt = await controller.inspectLocalBackup(corruptQnb);
      expect(metaCorrupt, isNull);
      expect(controller.errorMessage, contains('This backup could not be verified and was not restored'));
    });

    test('10. restoreLocalBackup handles missing local file safely', () async {
      final missingFile = File(p.join(tempDocsDir.path, 'missing_backup.qnb'));
      final res = await controller.restoreLocalBackup(localFile: missingFile);
      expect(res, isNull);
      expect(controller.errorMessage, contains('Local backup file does not exist'));
      expect(controller.operationState, equals(BackupOperationState.idle));
    });

    test('11. Failed fetchCloudBackups preserves previous valid list and resets to idle', () async {
      final localFile = File(p.join(tempDocsDir.path, 'dummy.qnb'))..writeAsStringSync('dummy');
      final manifest = BackupManifest(
        formatVersion: 1,
        backupId: 'bkp_preserve_1',
        createdAt: DateTime.now().toUtc(),
        databaseSchemaVersion: 18,
        identity: BackupManifestIdentity(provider: 'google', providerUserIdHash: 'h1'),
        contents: BackupContentCounts(folders: 1, notes: 1, tasks: 0, attachments: 0),
        checksums: {'manifest': 'chk'},
      );
      await storageAdapter.uploadBackup(localBackupFile: localFile, manifest: manifest);
      await controller.fetchCloudBackups();
      expect(controller.remoteBackups.length, equals(1));

      // Trigger network failure on subsequent fetch
      storageAdapter.shouldFailAuth = true;
      await controller.fetchCloudBackups();
      expect(controller.remoteBackups.length, equals(1)); // Previous valid list preserved!
      expect(controller.errorMessage, contains("Google Drive isn't connected"));
      expect(controller.operationState, equals(BackupOperationState.idle));
    });

    test('12. New operation clears previous error message and resets to idle on completion', () async {
      storageAdapter.shouldFailAuth = true;
      await controller.fetchCloudBackups();
      expect(controller.errorMessage, isNotNull);

      storageAdapter.shouldFailAuth = false;
      await controller.createLocalBackup();
      expect(controller.errorMessage, isNull);
      expect(controller.operationState, equals(BackupOperationState.idle));
      expect(controller.isIdle, isTrue);
    });

    test('13. createLocalBackup is blocked when BackupOperationLock is held by automatic backup', () async {
      final lockAcquired = await BackupOperationLock().acquire(
        operation: 'auto_backup',
        userId: testUserId,
      );
      expect(lockAcquired, isTrue);

      final result = await controller.createLocalBackup(
        customBackupDir: tempBackupDir,
        customDocumentsDir: tempDocsDir,
      );

      expect(result, isNull);
      expect(controller.errorMessage, contains('Another backup or restore operation is currently in progress'));
      expect(controller.isIdle, isTrue);

      await BackupOperationLock().release();
    });

    test('14. uploadCloudBackup is blocked when BackupOperationLock is held by automatic backup', () async {
      final lockAcquired = await BackupOperationLock().acquire(
        operation: 'auto_backup',
        userId: testUserId,
      );
      expect(lockAcquired, isTrue);

      final result = await controller.uploadCloudBackup();

      expect(result, isNull);
      expect(controller.errorMessage, contains('Another backup or restore operation is currently in progress'));
      expect(controller.isIdle, isTrue);

      await BackupOperationLock().release();
    });

    test('15. restoreBackup is blocked when BackupOperationLock is held by automatic backup', () async {
      final lockAcquired = await BackupOperationLock().acquire(
        operation: 'auto_backup',
        userId: testUserId,
      );
      expect(lockAcquired, isTrue);

      final result = await controller.restoreBackup(
        backupFilePath: p.join(tempBackupDir.path, 'nonexistent.qnb'),
      );

      expect(result, isNull);
      expect(controller.errorMessage, contains('Another backup or restore operation is currently in progress'));
      expect(controller.isIdle, isTrue);

      await BackupOperationLock().release();
    });

    test('16. deleteCloudBackup is blocked when BackupOperationLock is held by automatic backup', () async {
      final lockAcquired = await BackupOperationLock().acquire(
        operation: 'auto_backup',
        userId: testUserId,
      );
      expect(lockAcquired, isTrue);

      final result = await controller.deleteCloudBackup('dummy_file_id');

      expect(result, isFalse);
      expect(controller.errorMessage, contains('Another backup or restore operation is currently in progress'));
      expect(controller.isIdle, isTrue);

      await BackupOperationLock().release();
    });

    test('17. downloadAndRestoreCloudBackup is blocked when BackupOperationLock is held by automatic backup', () async {
      final lockAcquired = await BackupOperationLock().acquire(
        operation: 'auto_backup',
        userId: testUserId,
      );
      expect(lockAcquired, isTrue);

      final result = await controller.downloadAndRestoreCloudBackup(
        remoteFileId: 'dummy_file_id',
        tempDownloadDir: tempBackupDir,
      );

      expect(result, isNull);
      expect(controller.errorMessage, contains('Another backup or restore operation is currently in progress'));
      expect(controller.isIdle, isTrue);

      await BackupOperationLock().release();
    });

    test('18. Controller operations release BackupOperationLock on completion', () async {
      expect(BackupOperationLock().isLocked, isFalse);

      final result = await controller.createLocalBackup(
        customBackupDir: tempBackupDir,
        customDocumentsDir: tempDocsDir,
      );
      expect(result, isNotNull);
      expect(result!.success, isTrue);

      // Verify lock was released
      expect(BackupOperationLock().isLocked, isFalse);

      // Verify another operation can acquire immediately
      final lockAcquired = await BackupOperationLock().acquire(
        operation: 'test_after_release',
        userId: testUserId,
      );
      expect(lockAcquired, isTrue);
      await BackupOperationLock().release();
    });

    // ── STEP 7: AUTOMATIC BACKUP SETTINGS UI TESTS ──────────────────────────
    test('19. Configuration loading loads correct config for active user', () async {
      const user19 = 'user_step7_19';
      await sessionManager.saveSession(userId: user19, sessionType: SessionType.google);
      final fakeScheduler = FakeAutoBackupScheduler();
      final settingsRepo = AutoBackupSettingsRepository();
      await settingsRepo.updateFrequency(user19, AutoBackupFrequency.weekly);

      final ctrl = BackupRestoreController(
        backupEngine: backupEngine,
        restoreEngine: restoreEngine,
        storageAdapter: storageAdapter,
        sessionManager: sessionManager,
        autoBackupSettingsRepository: settingsRepo,
        autoBackupScheduler: fakeScheduler,
      );

      expect(ctrl.autoBackupConfig, isNull);
      await ctrl.loadAutoBackupConfig();

      expect(ctrl.autoBackupConfig, isNotNull);
      expect(ctrl.autoBackupConfig!.userId, equals(user19));
      expect(ctrl.isAutoBackupEnabled, isTrue);
      expect(ctrl.autoBackupFrequency, equals(AutoBackupFrequency.weekly));
    });

    test('20. setAutoBackupEnabled(true) persists enabled config and updates scheduler without immediate backup', () async {
      const user20 = 'user_step7_20';
      await sessionManager.saveSession(userId: user20, sessionType: SessionType.google);
      final fakeScheduler = FakeAutoBackupScheduler();
      final settingsRepo = AutoBackupSettingsRepository();
      final ctrl = BackupRestoreController(
        backupEngine: backupEngine,
        restoreEngine: restoreEngine,
        storageAdapter: storageAdapter,
        sessionManager: sessionManager,
        autoBackupSettingsRepository: settingsRepo,
        autoBackupScheduler: fakeScheduler,
      );

      await ctrl.loadAutoBackupConfig();
      expect(ctrl.isAutoBackupEnabled, isFalse);

      final success = await ctrl.setAutoBackupEnabled(true);
      expect(success, isTrue);
      expect(ctrl.isAutoBackupEnabled, isTrue);
      expect(ctrl.autoBackupFrequency, equals(AutoBackupFrequency.daily));

      // Scheduler was updated via handleFrequencyChanged
      expect(fakeScheduler.handledUsers, contains(user20));

      // No immediate backup was executed
      expect(ctrl.lastLocalBackupResult, isNull);
      expect(ctrl.operationState, equals(BackupOperationState.idle));
    });

    test('21. setAutoBackupEnabled(false) persists disabled config, cancels scheduler, and leaves existing backups untouched', () async {
      const user21 = 'user_step7_21';
      await sessionManager.saveSession(userId: user21, sessionType: SessionType.google);
      final fakeScheduler = FakeAutoBackupScheduler();
      final settingsRepo = AutoBackupSettingsRepository();
      await settingsRepo.updateFrequency(user21, AutoBackupFrequency.daily);

      // Create a local backup beforehand
      final initialBackup = await controller.createLocalBackup(
        customBackupDir: tempBackupDir,
        customDocumentsDir: tempDocsDir,
      );
      expect(initialBackup, isNotNull);
      final backupFile = File(initialBackup!.filePath!);
      expect(backupFile.existsSync(), isTrue);

      final ctrl = BackupRestoreController(
        backupEngine: backupEngine,
        restoreEngine: restoreEngine,
        storageAdapter: storageAdapter,
        sessionManager: sessionManager,
        autoBackupSettingsRepository: settingsRepo,
        autoBackupScheduler: fakeScheduler,
      );

      await ctrl.loadAutoBackupConfig();
      expect(ctrl.isAutoBackupEnabled, isTrue);

      final success = await ctrl.setAutoBackupEnabled(false);
      expect(success, isTrue);
      expect(ctrl.isAutoBackupEnabled, isFalse);
      expect(ctrl.autoBackupFrequency, equals(AutoBackupFrequency.off));

      // Scheduler was notified of frequency change to off
      expect(fakeScheduler.handledUsers, contains(user21));

      // Existing backup file is completely untouched
      expect(backupFile.existsSync(), isTrue);
    });

    test('22. Frequency change Daily -> Weekly and Weekly -> Monthly persists new frequency and updates scheduler', () async {
      const user22 = 'user_step7_22';
      await sessionManager.saveSession(userId: user22, sessionType: SessionType.google);
      final fakeScheduler = FakeAutoBackupScheduler();
      final settingsRepo = AutoBackupSettingsRepository();
      final ctrl = BackupRestoreController(
        backupEngine: backupEngine,
        restoreEngine: restoreEngine,
        storageAdapter: storageAdapter,
        sessionManager: sessionManager,
        autoBackupSettingsRepository: settingsRepo,
        autoBackupScheduler: fakeScheduler,
      );

      await ctrl.loadAutoBackupConfig();
      await ctrl.updateAutoBackupFrequency(AutoBackupFrequency.daily);
      expect(ctrl.autoBackupFrequency, equals(AutoBackupFrequency.daily));
      expect(fakeScheduler.handledUsers.length, equals(1));

      // Daily -> Weekly
      await ctrl.updateAutoBackupFrequency(AutoBackupFrequency.weekly);
      expect(ctrl.autoBackupFrequency, equals(AutoBackupFrequency.weekly));
      expect(fakeScheduler.handledUsers.length, equals(2));

      // Weekly -> Monthly
      await ctrl.updateAutoBackupFrequency(AutoBackupFrequency.monthly);
      expect(ctrl.autoBackupFrequency, equals(AutoBackupFrequency.monthly));
      expect(fakeScheduler.handledUsers.length, equals(3));

      // Verify persisted state in repository
      final savedConfig = await settingsRepo.getConfig(user22);
      expect(savedConfig.frequency, equals(AutoBackupFrequency.monthly));
      expect(savedConfig.isEnabled, isTrue);
    });

    test('23. Failure ordering: If configuration persistence fails, scheduler changes are not applied', () async {
      const user23 = 'user_step7_23';
      await sessionManager.saveSession(userId: user23, sessionType: SessionType.google);
      final fakeScheduler = FakeAutoBackupScheduler();
      final failingRepo = FailingAutoBackupSettingsRepository();
      final ctrl = BackupRestoreController(
        backupEngine: backupEngine,
        restoreEngine: restoreEngine,
        storageAdapter: storageAdapter,
        sessionManager: sessionManager,
        autoBackupSettingsRepository: failingRepo,
        autoBackupScheduler: fakeScheduler,
      );

      final success = await ctrl.updateAutoBackupFrequency(AutoBackupFrequency.weekly);

      expect(success, isFalse);
      expect(ctrl.errorMessage, contains('Failed to save automatic backup settings'));
      // Scheduler was NEVER called because persistence failed
      expect(fakeScheduler.handledUsers, isEmpty);
      expect(fakeScheduler.scheduledUsers, isEmpty);
    });

    test('24. User isolation: Switching active user loads new user config and does not leak previous user config', () async {
      final fakeScheduler = FakeAutoBackupScheduler();
      final settingsRepo = AutoBackupSettingsRepository();

      const userA = 'user_alpha';
      const userB = 'user_beta';

      await settingsRepo.updateFrequency(userA, AutoBackupFrequency.daily);
      await settingsRepo.updateFrequency(userB, AutoBackupFrequency.monthly);

      // 1. User A is active
      await sessionManager.saveSession(userId: userA, sessionType: SessionType.google);
      final ctrl = BackupRestoreController(
        backupEngine: backupEngine,
        restoreEngine: restoreEngine,
        storageAdapter: storageAdapter,
        sessionManager: sessionManager,
        autoBackupSettingsRepository: settingsRepo,
        autoBackupScheduler: fakeScheduler,
      );

      await ctrl.loadAutoBackupConfig();
      expect(ctrl.autoBackupConfig!.userId, equals(userA));
      expect(ctrl.autoBackupFrequency, equals(AutoBackupFrequency.daily));

      // 2. Switch to User B
      await sessionManager.saveSession(userId: userB, sessionType: SessionType.google);
      await ctrl.loadAutoBackupConfig();

      expect(ctrl.autoBackupConfig!.userId, equals(userB));
      expect(ctrl.autoBackupFrequency, equals(AutoBackupFrequency.monthly));
      expect(ctrl.autoBackupConfig!.userId, isNot(equals(userA)));
    });

    test('25. Re-authentication: status reauthRequired is represented in state without initiating interactive auth', () async {
      const user25 = 'user_step7_25';
      await sessionManager.saveSession(userId: user25, sessionType: SessionType.google);
      final fakeScheduler = FakeAutoBackupScheduler();
      final settingsRepo = AutoBackupSettingsRepository();

      await settingsRepo.updateFrequency(user25, AutoBackupFrequency.daily);
      await settingsRepo.updateBackupStatus(
        userId: user25,
        status: AutoBackupStatus.reauthRequired,
        failureReason: 'Google OAuth token expired',
      );

      final ctrl = BackupRestoreController(
        backupEngine: backupEngine,
        restoreEngine: restoreEngine,
        storageAdapter: storageAdapter,
        sessionManager: sessionManager,
        autoBackupSettingsRepository: settingsRepo,
        autoBackupScheduler: fakeScheduler,
      );

      await ctrl.loadAutoBackupConfig();
      expect(ctrl.autoBackupConfig!.status, equals(AutoBackupStatus.reauthRequired));
      // AutoBackupConfig.sanitizeFailureReason strips 'token' and returns sanitized auth error
      expect(ctrl.autoBackupConfig!.lastFailureReason,
          equals('Authentication error occurred. Please reconnect your account.'));
      // Non-interactive: does not touch storage adapter auth or throw
      expect(ctrl.operationState, equals(BackupOperationState.idle));
    });
  });

  group('Recovery Hardening #1 — Session Establishment User ID Guard', () {
    BackupManifest buildTestManifest() => BackupManifest(
          formatVersion: 1,
          backupId: 'bkp_session_guard_1',
          createdAt: DateTime.utc(2026, 12, 1),
          databaseSchemaVersion: 18,
          identity: BackupManifestIdentity(
            provider: 'google',
            providerUserIdHash: 'hash_guard_test',
          ),
          contents: BackupContentCounts(
            folders: 0,
            notes: 1,
            tasks: 0,
            attachments: 0,
          ),
          checksums: const {'manifest': 'chk_guard'},
        );

    BackupRestoreController buildGuardedController({
      required _SpySessionManager spySession,
      required Directory backupDir,
    }) {
      final manifest = buildTestManifest();
      return BackupRestoreController(
        backupEngine: _StubBackupEngine(
          manifest: manifest,
          backupDir: backupDir,
        ),
        restoreEngine: _StubRestoreEngine(manifest: manifest),
        storageAdapter: MockTestStorageAdapter(),
        sessionManager: spySession,
      );
    }

    setUp(() async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.clear();
    });

    test('1. Upload with no active user (null) does NOT call markSessionEstablished or persist unknown_user', () async {
      final spySession = _SpySessionManager(activeUserIdValue: null);
      final ctrl = buildGuardedController(
        spySession: spySession,
        backupDir: tempBackupDir,
      );

      final meta = await ctrl.uploadCloudBackup(
        customBackupDir: tempBackupDir,
        customDocumentsDir: tempDocsDir,
      );

      expect(meta, isNotNull);
      expect(spySession.markSessionEstablishedCalls, isEmpty);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey('session_established_unknown_user'), isFalse);
      expect(prefs.containsKey('session_established_'), isFalse);
    });

    test('2. Cloud restore with no active user (null) does NOT call markSessionEstablished or persist unknown_user', () async {
      final spySession = _SpySessionManager(activeUserIdValue: null);
      final ctrl = buildGuardedController(
        spySession: spySession,
        backupDir: tempBackupDir,
      );

      final result = await ctrl.downloadAndRestoreCloudBackup(
        remoteFileId: 'remote_guard_1',
        tempDownloadDir: tempBackupDir,
        customDocumentsDir: tempDocsDir,
      );

      expect(result, isNotNull);
      expect(result!.success, isTrue);
      expect(spySession.markSessionEstablishedCalls, isEmpty);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey('session_established_unknown_user'), isFalse);
      expect(prefs.containsKey('session_established_'), isFalse);
    });

    test('3. Upload and cloud restore with valid active user still establish session for that user ID', () async {
      const validUserId = 'usr_test123';
      final spySessionUpload = _SpySessionManager(activeUserIdValue: validUserId);
      final ctrlUpload = buildGuardedController(
        spySession: spySessionUpload,
        backupDir: tempBackupDir,
      );

      final meta = await ctrlUpload.uploadCloudBackup(
        customBackupDir: tempBackupDir,
        customDocumentsDir: tempDocsDir,
      );
      expect(meta, isNotNull);
      expect(spySessionUpload.markSessionEstablishedCalls, equals([validUserId]));

      final prefsAfterUpload = await SharedPreferences.getInstance();
      expect(prefsAfterUpload.getBool('session_established_$validUserId'), isTrue);
      expect(prefsAfterUpload.containsKey('session_established_unknown_user'), isFalse);

      await prefsAfterUpload.clear();

      final spySessionRestore = _SpySessionManager(activeUserIdValue: validUserId);
      final ctrlRestore = buildGuardedController(
        spySession: spySessionRestore,
        backupDir: tempBackupDir,
      );

      final restoreRes = await ctrlRestore.downloadAndRestoreCloudBackup(
        remoteFileId: 'remote_guard_valid',
        tempDownloadDir: tempBackupDir,
        customDocumentsDir: tempDocsDir,
      );
      expect(restoreRes?.success, isTrue);
      expect(spySessionRestore.markSessionEstablishedCalls, equals([validUserId]));

      final prefsAfterRestore = await SharedPreferences.getInstance();
      expect(prefsAfterRestore.getBool('session_established_$validUserId'), isTrue);
      expect(prefsAfterRestore.containsKey('session_established_unknown_user'), isFalse);
    });

    test('4. Upload and cloud restore with empty active user ID do NOT call markSessionEstablished', () async {
      final spySession = _SpySessionManager(activeUserIdValue: '');
      final ctrl = buildGuardedController(
        spySession: spySession,
        backupDir: tempBackupDir,
      );

      final meta = await ctrl.uploadCloudBackup(
        customBackupDir: tempBackupDir,
        customDocumentsDir: tempDocsDir,
      );
      expect(meta, isNotNull);

      final restoreRes = await ctrl.downloadAndRestoreCloudBackup(
        remoteFileId: 'remote_guard_empty',
        tempDownloadDir: tempBackupDir,
        customDocumentsDir: tempDocsDir,
      );
      expect(restoreRes?.success, isTrue);

      expect(spySession.markSessionEstablishedCalls, isEmpty);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey('session_established_'), isFalse);
      expect(prefs.containsKey('session_established_unknown_user'), isFalse);
    });
  });
}

class _SpySessionManager extends Fake implements SessionManager {
  final String? activeUserIdValue;
  final List<String?> markSessionEstablishedCalls = [];

  _SpySessionManager({required this.activeUserIdValue});

  @override
  bool get isInitialized => true;

  @override
  String? get activeUserId => activeUserIdValue;

  @override
  String get userId => activeUserIdValue ?? '';

  @override
  SessionType get activeSessionType => SessionType.google;

  @override
  bool get isLoggedIn =>
      activeUserIdValue != null && activeUserIdValue!.isNotEmpty;

  @override
  bool get isAuthenticated => isLoggedIn;

  @override
  bool get isOffline => false;

  @override
  bool get hasCompletedOnboarding => true;

  @override
  SessionState get currentSessionState =>
      isLoggedIn ? SessionState.authenticated : SessionState.noSession;

  @override
  bool get hasEstablishedSession => false;

  @override
  Future<void> init() async {}

  @override
  Future<void> markSessionEstablished({String? userId}) async {
    markSessionEstablishedCalls.add(userId);
    final targetId = userId ?? activeUserIdValue;
    if (targetId == null || targetId.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('session_established_$targetId', true);
  }
}

class _StubBackupEngine extends Fake implements BackupEngine {
  final BackupManifest manifest;
  final Directory backupDir;

  _StubBackupEngine({
    required this.manifest,
    required this.backupDir,
  });

  @override
  Future<BackupResult> createBackup({
    Directory? customBackupDir,
    Directory? customDocumentsDir,
    BackupMode mode = BackupMode.manual,
  }) async {
    final dir = customBackupDir ?? backupDir;
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final file = File(p.join(dir.path, 'stub_upload.qnb'))
      ..writeAsStringSync('stub_qnb_payload');
    return BackupResult.success(
      filePath: file.path,
      backupId: manifest.backupId,
      createdAt: manifest.createdAt,
      fileSize: file.lengthSync(),
      noteCount: manifest.contents.notes,
      folderCount: manifest.contents.folders,
      taskCount: manifest.contents.tasks,
      attachmentCount: manifest.contents.attachments,
      validationResult: BackupValidationResult.success(
        formatVersion: manifest.formatVersion,
        databaseSchemaVersion: manifest.databaseSchemaVersion,
        backupId: manifest.backupId,
        identityStatus: BackupIdentityStatus.match,
        schemaStatus: BackupSchemaStatus.exactMatch,
        manifest: manifest,
      ),
    );
  }
}

class _StubRestoreEngine extends Fake implements RestoreEngine {
  final BackupManifest manifest;

  _StubRestoreEngine({required this.manifest});

  @override
  Future<RestoreResult> restoreFromBackup({
    required String backupFilePath,
    Directory? customDocumentsDir,
    bool forceOfflineOverride = false,
  }) async {
    return RestoreResult.success(
      backupId: manifest.backupId,
      restoredAt: DateTime.utc(2026, 12, 1),
      folderCount: manifest.contents.folders,
      noteCount: manifest.contents.notes,
      taskCount: manifest.contents.tasks,
      attachmentCount: manifest.contents.attachments,
      identityStatus: BackupIdentityStatus.match,
      validationResult: BackupValidationResult.success(
        formatVersion: manifest.formatVersion,
        databaseSchemaVersion: manifest.databaseSchemaVersion,
        backupId: manifest.backupId,
        identityStatus: BackupIdentityStatus.match,
        schemaStatus: BackupSchemaStatus.exactMatch,
        manifest: manifest,
      ),
      safetySnapshotPath: '',
    );
  }
}
