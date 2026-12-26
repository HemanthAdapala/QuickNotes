import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'google_drive_backup_service_test.dart';

import 'package:quick_notes/models/auto_backup_config.dart';
import 'package:quick_notes/models/auto_backup_frequency.dart';
import 'package:quick_notes/models/session_state.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/repositories/auto_backup_settings_repository.dart';
import 'package:quick_notes/services/backup/auto_backup_coordinator.dart';
import 'package:quick_notes/services/backup/backup_engine.dart';
import 'package:quick_notes/services/backup/backup_manifest.dart';
import 'package:quick_notes/services/backup/backup_operation_lock.dart';
import 'package:quick_notes/services/backup/backup_result.dart';
import 'package:quick_notes/services/backup/backup_retention_manager.dart';
import 'package:quick_notes/services/backup/backup_storage_adapter.dart';
import 'package:quick_notes/services/backup/backup_validation_result.dart';
import 'package:quick_notes/services/backup/drive_storage_exception.dart';
import 'package:quick_notes/services/backup/remote_backup_metadata.dart';
import 'package:quick_notes/services/session_manager.dart';

class FakeSessionManager implements SessionManager {
  @override
  String? activeUserId;

  @override
  SessionType activeSessionType = SessionType.offline;

  @override
  bool get isLoggedIn => activeUserId != null && activeUserId!.isNotEmpty;

  @override
  bool get isOffline => activeSessionType == SessionType.offline;

  @override
  bool get hasEstablishedSession => true;

  @override
  Future<void> markSessionEstablished({String? userId}) async {}

  @override
  void resetForTesting() {}

  @override
  bool get isAuthenticated =>
      activeSessionType != SessionType.offline && isLoggedIn;

  @override
  String get userId => activeUserId ?? '';

  @override
  String get provider => activeSessionType.toValue();

  @override
  bool get isInitialized => true;

  @override
  Future<void> init() async {}

  @override
  bool get hasCompletedOnboarding => true;

  @override
  Future<void> setOnboardingCompleted() async {}

  @override
  SessionState get currentSessionState =>
      isOffline ? SessionState.offline : SessionState.authenticated;

  @override
  Future<void> saveSession({
    required String userId,
    required SessionType sessionType,
    String? accessToken,
    String? idToken,
  }) async {
    activeUserId = userId;
    activeSessionType = sessionType;
  }

  @override
  Future<String?> getAccessToken() async => null;

  @override
  Future<String?> getIdToken() async => null;

  @override
  Future<void> clearSession() async {
    activeUserId = null;
  }
}

class FakeBackupEngine extends BackupEngine {
  bool shouldSucceed = true;
  String? errorMessage;
  bool emptyCreatedFile = false;
  void Function()? onBeforeCreate;
  void Function(Directory dir)? onAfterCreate;
  BackupMode? lastMode;

  @override
  Future<BackupResult> createBackup({
    Directory? customBackupDir,
    Directory? customDocumentsDir,
    BackupMode mode = BackupMode.manual,
  }) async {
    lastMode = mode;
    if (onBeforeCreate != null) onBeforeCreate!();

    if (!shouldSucceed) {
      return BackupResult.failure(
        error: errorMessage ?? 'Backup engine creation error',
      );
    }

    final dir = customBackupDir ?? Directory.systemTemp;
    if (!dir.existsSync()) dir.createSync(recursive: true);

    final backupFile =
        File(p.join(dir.path, 'quick_notes_backup_20261104_120000.qnb'));
    if (emptyCreatedFile) {
      backupFile.createSync();
    } else {
      backupFile.writeAsStringSync('dummy zip container bytes');
    }

    final dummyManifest = BackupManifest(
      backupId: 'backup_uuid_123',
      createdAt: DateTime.utc(2026, 11, 4, 12, 0, 0),
      identity: BackupManifestIdentity(
        provider: 'offline',
        providerUserIdHash: 'dummy_hash',
      ),
      contents: BackupContentCounts(
        folders: 1,
        notes: 2,
        tasks: 3,
        attachments: 0,
      ),
      checksums: {},
    );

    final valResult = BackupValidationResult.success(
      formatVersion: 1,
      databaseSchemaVersion: 18,
      backupId: 'backup_uuid_123',
      identityStatus: BackupIdentityStatus.match,
      schemaStatus: BackupSchemaStatus.exactMatch,
      manifest: dummyManifest,
    );

    if (onAfterCreate != null) onAfterCreate!(dir);

    return BackupResult.success(
      filePath: backupFile.path,
      backupId: 'backup_uuid_123',
      createdAt: DateTime.utc(2026, 11, 4, 12, 0, 0),
      fileSize: backupFile.lengthSync(),
      noteCount: 2,
      folderCount: 1,
      taskCount: 3,
      attachmentCount: 0,
      validationResult: valResult,
    );
  }
}

class FakeBackupStorageAdapter implements BackupStorageAdapter {
  final List<RemoteBackupMetadata> remoteBackups = [];
  final List<File> uploadedFiles = [];
  DriveStorageException? driveExceptionToThrow;
  Exception? generalExceptionToThrow;
  String? lastUploadedStagingPath;
  String? lastBackupType;

  @override
  Future<RemoteBackupMetadata> uploadBackup({
    required File localBackupFile,
    required BackupManifest manifest,
    String? backupType,
  }) async {
    lastBackupType = backupType;
    lastUploadedStagingPath = localBackupFile.path;

    if (driveExceptionToThrow != null) {
      throw driveExceptionToThrow!;
    }
    if (generalExceptionToThrow != null) {
      throw generalExceptionToThrow!;
    }

    uploadedFiles.add(localBackupFile);

    final metadata = RemoteBackupMetadata(
      remoteFileId: 'drive_file_999',
      fileName: p.basename(localBackupFile.path),
      fileSizeBytes: localBackupFile.lengthSync(),
      createdAt: DateTime.utc(2026, 11, 4, 12, 5, 0),
      backupId: manifest.backupId,
      formatVersion: manifest.formatVersion,
      databaseSchemaVersion: manifest.databaseSchemaVersion,
      appVersion: manifest.appVersion,
      noteCount: manifest.contents.notes,
      folderCount: manifest.contents.folders,
      taskCount: manifest.contents.tasks,
      attachmentCount: manifest.contents.attachments,
      providerUserIdHash: manifest.identity.providerUserIdHash,
      sha256Checksum: 'dummy_checksum',
      backupType: backupType,
    );
    remoteBackups.add(metadata);
    return metadata;
  }

  @override
  Future<List<RemoteBackupMetadata>> listBackups() async =>
      List.of(remoteBackups);

  @override
  Future<File> downloadBackup({
    required String remoteFileId,
    required File destinationLocalFile,
  }) async {
    throw UnimplementedError();
  }

  @override
  Future<void> deleteBackup(String remoteFileId) async {
    remoteBackups.removeWhere((b) => b.remoteFileId == remoteFileId);
  }
}

class SpyRetentionManager extends BackupRetentionManager {
  int localPruneCalls = 0;
  int cloudPruneCalls = 0;
  bool shouldThrow = false;

  SpyRetentionManager({super.settingsRepository});

  @override
  Future<int> pruneLocalBackups({
    required Directory autoBackupDir,
    int maxRetained = BackupRetentionManager.defaultMaxLocalBackups,
  }) async {
    localPruneCalls++;
    if (shouldThrow) throw Exception('Local prune failed');
    return super.pruneLocalBackups(
      autoBackupDir: autoBackupDir,
      maxRetained: maxRetained,
    );
  }

  @override
  Future<int> pruneGoogleDriveBackups({
    required String userId,
    required BackupStorageAdapter storageAdapter,
    int maxRetained = BackupRetentionManager.defaultMaxGoogleDriveBackups,
  }) async {
    cloudPruneCalls++;
    if (shouldThrow) throw Exception('Cloud prune failed');
    return super.pruneGoogleDriveBackups(
      userId: userId,
      storageAdapter: storageAdapter,
      maxRetained: maxRetained,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory mockDocsDir;

  setUpAll(() {
    mockDocsDir = Directory(p.join(Directory.current.path, '.test_mock_docs_coord'));
    if (!mockDocsDir.existsSync()) {
      mockDocsDir.createSync(recursive: true);
    }
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall methodCall) async => mockDocsDir.path,
    );
  });

  tearDownAll(() {
    try {
      if (mockDocsDir.existsSync()) {
        mockDocsDir.deleteSync(recursive: true);
      }
    } catch (_) {}
  });

  late SharedPreferences prefs;
  late AutoBackupSettingsRepository repository;
  late FakeSessionManager sessionManager;
  late FakeBackupEngine fakeEngine;
  late FakeBackupStorageAdapter fakeStorageAdapter;
  late SpyRetentionManager spyRetentionManager;
  late BackupOperationLock backupLock;
  late Directory tempDocsDir;
  late bool mockAuthValid;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();

    repository = AutoBackupSettingsRepository(prefs: prefs);
    sessionManager = FakeSessionManager();

    fakeEngine = FakeBackupEngine();
    fakeStorageAdapter = FakeBackupStorageAdapter();
    spyRetentionManager = SpyRetentionManager(settingsRepository: repository);
    backupLock = BackupOperationLock();
    backupLock.resetLocalState();

    tempDocsDir = Directory.systemTemp.createTempSync('coordinator_test_docs_');
    mockAuthValid = true;
  });

  tearDown(() async {
    await backupLock.release(prefs: prefs);
    backupLock.resetLocalState();
    try {
      if (tempDocsDir.existsSync()) {
        tempDocsDir.deleteSync(recursive: true);
      }
    } catch (_) {}
  });

  AutoBackupCoordinator createCoordinator({
    Future<bool> Function()? authVerifier,
  }) {
    return AutoBackupCoordinator(
      settingsRepository: repository,
      sessionManager: sessionManager,
      backupEngine: fakeEngine,
      storageAdapter: fakeStorageAdapter,
      retentionManager: spyRetentionManager,
      backupLock: backupLock,
      documentsDirectoryProvider: () async => tempDocsDir,
      googleAuthVerifier: authVerifier ?? (() async => mockAuthValid),
    );
  }

  group('AutoBackupCoordinator — Eligibility Checking', () {
    test('rejects execution when no active canonical user session exists', () async {
      sessionManager.activeUserId = null;
      final coordinator = createCoordinator();

      final eligibility = await coordinator.checkEligibility();
      expect(eligibility.isEligible, isFalse);
      expect(eligibility.reason, equals(AutoBackupIneligibilityReason.noActiveUser));

      final result = await coordinator.runBackupIfDue();
      expect(result.isSkipped, isTrue);
    });

    test('rejects execution when targetUserId does not match active session user', () async {
      sessionManager.activeUserId = 'user_alice';
      final coordinator = createCoordinator();

      final eligibility =
          await coordinator.checkEligibility(targetUserId: 'user_bob');
      expect(eligibility.isEligible, isFalse);
      expect(eligibility.reason, equals(AutoBackupIneligibilityReason.userMismatch));

      final result = await coordinator.runBackupIfDue(targetUserId: 'user_bob');
      expect(result.isSkipped, isTrue);
    });

    test('rejects execution when automatic backup frequency is off (disabled)', () async {
      const userId = 'user_offline_1';
      sessionManager.activeUserId = userId;
      await repository.updateFrequency(userId, AutoBackupFrequency.off);

      final coordinator = createCoordinator();
      final eligibility = await coordinator.checkEligibility();
      expect(eligibility.isEligible, isFalse);
      expect(eligibility.reason, equals(AutoBackupIneligibilityReason.disabled));

      final result = await coordinator.runBackupIfDue();
      expect(result.isSkipped, isTrue);
    });

    test('rejects execution with locked status when another operation holds the lock', () async {
      const userId = 'user_offline_1';
      sessionManager.activeUserId = userId;
      await repository.updateFrequency(userId, AutoBackupFrequency.daily);

      // Lock is held
      await backupLock.acquire(operation: 'manual_backup', userId: userId);

      final coordinator = createCoordinator();
      final eligibility = await coordinator.checkEligibility();
      expect(eligibility.isEligible, isFalse);
      expect(eligibility.reason, equals(AutoBackupIneligibilityReason.locked));

      final result = await coordinator.runBackupIfDue();
      expect(result.isLocked, isTrue);
    });

    test('marks eligible and due immediately if backup has never run before', () async {
      const userId = 'user_offline_1';
      sessionManager.activeUserId = userId;
      await repository.updateFrequency(userId, AutoBackupFrequency.daily);

      final coordinator = createCoordinator();
      final eligibility = await coordinator.checkEligibility();
      expect(eligibility.isEligible, isTrue);
      expect(eligibility.isDue, isTrue);
    });

    test('marks eligible but not due if scheduled interval has not elapsed', () async {
      const userId = 'user_offline_1';
      sessionManager.activeUserId = userId;
      await repository.updateFrequency(userId, AutoBackupFrequency.daily);

      // Successfully ran 1 hour ago
      await repository.updateLastSuccessfulAt(
        userId: userId,
        successfulAt: DateTime.now().toUtc().subtract(const Duration(hours: 1)),
      );

      final coordinator = createCoordinator();
      final eligibility = await coordinator.checkEligibility();
      expect(eligibility.isEligible, isTrue);
      expect(eligibility.isDue, isFalse);
      expect(eligibility.reason, equals(AutoBackupIneligibilityReason.notDue));

      final result = await coordinator.runBackupIfDue();
      expect(result.isSkipped, isTrue);
    });
  });

  group('AutoBackupCoordinator — Offline User Execution Flow', () {
    const userId = 'user_offline_99';

    setUp(() async {
      sessionManager.activeUserId = userId;
      sessionManager.activeSessionType = SessionType.offline;
      await repository.updateFrequency(userId, AutoBackupFrequency.daily);
    });

    test('creates backup in <docs>/backups/auto/ and records success', () async {
      final coordinator = createCoordinator();

      final result = await coordinator.runBackupIfDue();

      expect(result.isSuccess, isTrue);
      expect(result.backupFilename, equals('quick_notes_backup_20261104_120000.qnb'));
      expect(result.backupFilePath, isNotNull);
      expect(result.backupFilePath, contains(p.join('backups', 'auto')));

      // Verify file exists on disk
      expect(File(result.backupFilePath!).existsSync(), isTrue);

      // Verify configuration updated
      final config = await repository.getConfig(userId);
      expect(config.status, equals(AutoBackupStatus.success));
      expect(config.lastSuccessfulAt, isNotNull);
      expect(config.lastAttemptedAt, isNotNull);
      expect(config.lastSuccessfulBackupFilename, equals(result.backupFilename));
      expect(config.lastFailureReason, isNull);

      // Verify retention manager invoked
      expect(spyRetentionManager.localPruneCalls, equals(1));
      expect(spyRetentionManager.cloudPruneCalls, equals(0));

      // Verify lock is released
      expect(coordinator.isBackupRunning, isFalse);
    });

    test('handles BackupEngine failure safely and records sanitized error', () async {
      fakeEngine.shouldSucceed = false;
      fakeEngine.errorMessage = 'C:\\data\\users\\secret\\db.sqlite failed to read';

      final coordinator = createCoordinator();
      final result = await coordinator.runBackupIfDue();

      expect(result.isFailed, isTrue);

      final config = await repository.getConfig(userId);
      expect(config.status, equals(AutoBackupStatus.failed));
      expect(config.lastFailureReason, isNotNull);
      expect(config.lastFailureReason, isNot(contains('C:\\data')));
      expect(config.lastFailureReason, contains('[path]'));

      // Retention must NOT be called on failure
      expect(spyRetentionManager.localPruneCalls, equals(0));

      // Lock is released
      expect(coordinator.isBackupRunning, isFalse);
    });

    test('fails if generated backup file is empty', () async {
      fakeEngine.emptyCreatedFile = true;

      final coordinator = createCoordinator();
      final result = await coordinator.runBackupIfDue();

      expect(result.isFailed, isTrue);
      final config = await repository.getConfig(userId);
      expect(config.status, equals(AutoBackupStatus.failed));
    });

    test('aborts and cleans up if session changes during archive creation', () async {
      fakeEngine.onBeforeCreate = () {
        // Switch user session mid-operation
        sessionManager.activeUserId = 'malicious_user';
      };

      final coordinator = createCoordinator();
      final result = await coordinator.runBackupIfDue();

      expect(result.isFailed, isTrue);
      expect(result.error, contains('User session changed'));

      final config = await repository.getConfig(userId);
      expect(config.status, equals(AutoBackupStatus.failed));

      // Auto backup folder must have no stray files left
      final autoDir = Directory(p.join(tempDocsDir.path, 'backups', 'auto'));
      if (autoDir.existsSync()) {
        expect(autoDir.listSync().isEmpty, isTrue);
      }
    });

    test('retention failure does not fail an otherwise successful backup', () async {
      spyRetentionManager.shouldThrow = true;

      final coordinator = createCoordinator();
      final result = await coordinator.runBackupIfDue();

      expect(result.isSuccess, isTrue);
      final config = await repository.getConfig(userId);
      expect(config.status, equals(AutoBackupStatus.success));
    });
  });

  group('AutoBackupCoordinator — Google Sign-In Execution Flow', () {
    const userId = 'user_google_77';

    setUp(() async {
      sessionManager.activeUserId = userId;
      sessionManager.activeSessionType = SessionType.google;
      await repository.updateFrequency(userId, AutoBackupFrequency.daily);
    });

    test('stages in temp dir, uploads to Drive, cleans staging, records cloud ID', () async {
      final coordinator = createCoordinator();

      final result = await coordinator.runBackupIfDue();

      expect(result.isSuccess, isTrue);
      expect(result.remoteFileId, equals('drive_file_999'));
      expect(result.backupFilename, equals('quick_notes_backup_20261104_120000.qnb'));

      // Staging directory must be cleaned up
      expect(fakeStorageAdapter.lastUploadedStagingPath, isNotNull);
      final stagedFile = File(fakeStorageAdapter.lastUploadedStagingPath!);
      expect(stagedFile.existsSync(), isFalse, reason: 'Staging archive must be deleted');
      expect(stagedFile.parent.existsSync(), isFalse, reason: 'Staging directory must be deleted');

      // Verify cloud ID recorded in settings repository
      final cloudIds = await repository.getAutomatedCloudBackupIds(userId);
      expect(cloudIds, contains('drive_file_999'));

      // Verify status updated to success
      final config = await repository.getConfig(userId);
      expect(config.status, equals(AutoBackupStatus.success));

      // Verify retention manager invoked for cloud
      expect(spyRetentionManager.cloudPruneCalls, equals(1));
      expect(spyRetentionManager.localPruneCalls, equals(0));

      // Lock is released
      expect(coordinator.isBackupRunning, isFalse);
    });

    test('aborts with reauthRequired when silent Google auth check fails', () async {
      mockAuthValid = false;
      final coordinator = createCoordinator(authVerifier: () async => false);

      final result = await coordinator.runBackupIfDue();

      expect(result.isReauthRequired, isTrue);

      final config = await repository.getConfig(userId);
      expect(config.status, equals(AutoBackupStatus.reauthRequired));

      // Engine should not even have run
      expect(fakeStorageAdapter.uploadedFiles.isEmpty, isTrue);
      expect(coordinator.isBackupRunning, isFalse);
    });

    test('sets reauthRequired when upload throws unauthenticated DriveStorageException', () async {
      fakeStorageAdapter.driveExceptionToThrow = const DriveStorageException(
        type: DriveStorageErrorType.unauthenticated,
        message: 'OAuth access token expired or revoked',
      );

      final coordinator = createCoordinator();
      final result = await coordinator.runBackupIfDue();

      expect(result.isReauthRequired, isTrue);

      final config = await repository.getConfig(userId);
      expect(config.status, equals(AutoBackupStatus.reauthRequired));

      // Staging directory must be cleaned up even on upload error
      final stagedFile = File(fakeStorageAdapter.lastUploadedStagingPath!);
      expect(stagedFile.parent.existsSync(), isFalse);
      expect(coordinator.isBackupRunning, isFalse);
    });

    test('sets failed when upload throws non-auth DriveStorageException', () async {
      fakeStorageAdapter.driveExceptionToThrow = const DriveStorageException(
        type: DriveStorageErrorType.networkUnavailable,
        message: 'No internet connection',
      );

      final coordinator = createCoordinator();
      final result = await coordinator.runBackupIfDue();

      expect(result.isFailed, isTrue);

      final config = await repository.getConfig(userId);
      expect(config.status, equals(AutoBackupStatus.failed));
      expect(config.lastFailureReason, contains('No internet connection'));
      expect(coordinator.isBackupRunning, isFalse);
    });

    test('sanitizes token and credential keywords in general exceptions', () async {
      fakeStorageAdapter.generalExceptionToThrow = Exception('Bearer ya29.secret_token failed');

      final coordinator = createCoordinator();
      final result = await coordinator.runBackupIfDue();

      expect(result.isReauthRequired, isTrue);

      final config = await repository.getConfig(userId);
      expect(config.lastFailureReason, isNot(contains('ya29')));
      expect(config.lastFailureReason, isNot(contains('secret_token')));
      expect(config.lastFailureReason, contains('Authentication error occurred'));
    });
  });

  group('AutoBackupCoordinator — runBackupNow', () {
    const userId = 'user_offline_manual';

    setUp(() async {
      sessionManager.activeUserId = userId;
      sessionManager.activeSessionType = SessionType.offline;
      await repository.updateFrequency(userId, AutoBackupFrequency.daily);
    });

    test('bypasses schedule check and runs immediately even when not due', () async {
      // Mark as recently run 5 minutes ago
      await repository.updateLastSuccessfulAt(
        userId: userId,
        successfulAt: DateTime.now().toUtc().subtract(const Duration(minutes: 5)),
      );

      final coordinator = createCoordinator();

      // runBackupIfDue would skip
      final skipped = await coordinator.runBackupIfDue();
      expect(skipped.isSkipped, isTrue);

      // runBackupNow proceeds
      final result = await coordinator.runBackupNow();
      expect(result.isSuccess, isTrue);
    });

    test('still rejects runBackupNow if frequency is disabled', () async {
      await repository.updateFrequency(userId, AutoBackupFrequency.off);

      final coordinator = createCoordinator();
      final result = await coordinator.runBackupNow();
      expect(result.isSkipped, isTrue);
    });

    test('still rejects runBackupNow if lock is active', () async {
      await backupLock.acquire(operation: 'restore', userId: userId);

      final coordinator = createCoordinator();
      final result = await coordinator.runBackupNow();
      expect(result.isLocked, isTrue);
    });

    test('silent Google auth check uses authorizationForScopes without calling authorizeScopes', () async {
      const googleUserId = 'user_google_silent_v7';
      sessionManager.activeUserId = googleUserId;
      sessionManager.activeSessionType = SessionType.google;
      await repository.updateFrequency(googleUserId, AutoBackupFrequency.daily);

      final fakeAuthClient = FakeGoogleSignInAuthorizationClient(
        authorizedToken: null,
      );
      final coordinator = AutoBackupCoordinator(
        settingsRepository: repository,
        sessionManager: sessionManager,
        backupEngine: fakeEngine,
        storageAdapter: fakeStorageAdapter,
        authorizationClient: fakeAuthClient,
        retentionManager: spyRetentionManager,
        backupLock: backupLock,
        documentsDirectoryProvider: () async => tempDocsDir,
      );

      final result = await coordinator.runBackupNow();
      expect(result.isReauthRequired, isTrue);
      expect(fakeAuthClient.authorizationForScopesCalled, isTrue);
      expect(fakeAuthClient.authorizeScopesCalled, isFalse);
    });
  });
}
