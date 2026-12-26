import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/auto_backup_config.dart';
import '../models/auto_backup_frequency.dart';
import '../models/session_type.dart';
import '../repositories/auto_backup_settings_repository.dart';
import '../services/backup/attachment_uri_resolver.dart';
import '../services/backup/auto_backup_scheduler.dart';
import '../services/backup/backup_engine.dart';
import '../services/backup/backup_format.dart';
import '../services/backup/backup_integrity.dart';
import '../services/backup/backup_operation_lock.dart';
import '../services/backup/backup_result.dart';
import '../services/backup/backup_serializer.dart';
import '../services/backup/backup_storage_adapter.dart';
import '../services/backup/backup_validation_result.dart';
import '../services/backup/backup_validator.dart';
import '../services/backup/drive_storage_exception.dart';
import '../services/backup/google_drive_backup_service.dart';
import '../services/backup/remote_backup_metadata.dart';
import '../services/backup/restore_engine.dart';
import '../services/backup/restore_result.dart';
import '../services/database_service.dart';
import '../services/session_manager.dart';

/// Single operation state enum ensuring strict concurrency mutual exclusion.
enum BackupOperationState {
  idle,
  creatingLocalBackup,
  uploadingCloudBackup,
  loadingCloudBackups,
  restoring,
  deletingCloudBackup,
}

/// BackupRestoreController — Orchestration layer for Backup & Restore UI.
///
/// Principles & Invariants:
/// 1. CONTROL TOWER: Orchestrates operations between UI and underlying engines (BackupEngine, RestoreEngine, BackupStorageAdapter).
/// 2. STRICT CONCURRENCY GUARD: Enforces single active operation state. Duplicate or conflicting actions are blocked.
/// 3. NO DIRECT ENGINE / DB TAMPERING: Never executes raw SQLite queries, inspects ZIP byte payloads, or calls cloud REST endpoints directly.
/// 4. USER-FRIENDLY ERROR MAPPING: Translates technical exceptions into human-readable messages without credential leakage.
class BackupRestoreController extends ChangeNotifier {
  final BackupEngine _backupEngine;
  final RestoreEngine _restoreEngine;
  final BackupStorageAdapter _storageAdapter;
  final SessionManager _sessionManager;
  final BackupOperationLock _backupLock;
  final AutoBackupSettingsRepository _autoBackupSettingsRepository;
  final AutoBackupScheduler _autoBackupScheduler;

  BackupOperationState _operationState = BackupOperationState.idle;
  List<RemoteBackupMetadata> _remoteBackups = const [];
  BackupResult? _lastLocalBackupResult;
  Directory? _lastCustomDocumentsDir;
  RestoreResult? _lastRestoreResult;
  String? _errorMessage;
  String? _infoMessage;
  String? _warningMessage;
  String? _currentRestoreStage;
  AutoBackupConfig? _autoBackupConfig;
  bool _isDriveAuthorized = false;
  final Future<void> Function()? _onRestoreCompleted;
  final Future<void> Function()? _onRollbackCompleted;

  BackupRestoreController({
    required BackupEngine backupEngine,
    required RestoreEngine restoreEngine,
    required BackupStorageAdapter storageAdapter,
    SessionManager? sessionManager,
    BackupOperationLock? backupLock,
    AutoBackupSettingsRepository? autoBackupSettingsRepository,
    AutoBackupScheduler? autoBackupScheduler,
    Future<void> Function()? onRestoreCompleted,
    Future<void> Function()? onRollbackCompleted,
  })  : _backupEngine = backupEngine,
        _restoreEngine = restoreEngine,
        _storageAdapter = storageAdapter,
        _sessionManager = sessionManager ?? SessionManager(),
        _backupLock = backupLock ?? BackupOperationLock(),
        _autoBackupSettingsRepository =
            autoBackupSettingsRepository ?? AutoBackupSettingsRepository(),
        _autoBackupScheduler = autoBackupScheduler ??
            AutoBackupScheduler(
                sessionManager: sessionManager ?? SessionManager()),
        _onRestoreCompleted = onRestoreCompleted,
        _onRollbackCompleted = onRollbackCompleted;

  // ── Getters ──────────────────────────────────────────────────────────────
  BackupOperationState get operationState => _operationState;
  bool get isIdle => _operationState == BackupOperationState.idle;
  bool get isBusy => _operationState != BackupOperationState.idle;

  List<RemoteBackupMetadata> get remoteBackups =>
      List.unmodifiable(_remoteBackups);
  BackupResult? get lastLocalBackupResult => _lastLocalBackupResult;
  RestoreResult? get lastRestoreResult => _lastRestoreResult;
  String? get errorMessage => _errorMessage;
  String? get infoMessage => _infoMessage;
  String? get warningMessage => _warningMessage;
  String? get currentRestoreStage => _currentRestoreStage;

  AutoBackupConfig? get autoBackupConfig => _autoBackupConfig;
  bool get isAutoBackupEnabled => _autoBackupConfig?.isEnabled ?? false;
  AutoBackupFrequency get autoBackupFrequency =>
      _autoBackupConfig?.frequency ?? AutoBackupFrequency.off;
  bool get isDriveAuthorized => _storageAdapter is GoogleDriveBackupService
      ? _isDriveAuthorized
      : _sessionManager.activeSessionType == SessionType.google;

  DateTime? get nextScheduledBackupTime {
    final config = _autoBackupConfig;
    if (config == null || !config.isEnabled) return null;
    try {
      final ref =
          config.lastSuccessfulAt ?? config.enabledAt ?? DateTime.now().toUtc();
      return config.frequency.computeNextSchedule(ref);
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, int>> fetchCurrentDataCounts() async {
    try {
      final userId = _sessionManager.activeUserId;
      if (userId == null || userId.trim().isEmpty) {
        return {'notes': 0, 'folders': 0, 'tasks': 0, 'attachments': 0};
      }
      final activeId = userId.trim();

      final db = await DatabaseService.instance.database;
      final noteRows = await db.query(
        'notes',
        columns: ['content', 'attachments', 'isLocked'],
        where: 'userId = ? AND (isDeleted IS NULL OR isDeleted = 0)',
        whereArgs: [activeId],
      );
      final foldersRes = await db.rawQuery(
          'SELECT COUNT(*) as cnt FROM folders WHERE userId = ? AND (isDeleted IS NULL OR isDeleted = 0)',
          [activeId]);
      final tasksRes = await db.rawQuery(
          'SELECT COUNT(*) as cnt FROM tasks WHERE userId = ? AND (isDeleted IS NULL OR isDeleted = 0)',
          [activeId]);

      final nCnt = noteRows.length;
      final fCnt = (foldersRes.first['cnt'] as num?)?.toInt() ?? 0;
      final tCnt = (tasksRes.first['cnt'] as num?)?.toInt() ?? 0;
      final aCnt = await _countUniqueNoteAttachments(noteRows);

      return {
        'notes': nCnt,
        'folders': fCnt,
        'tasks': tCnt,
        'attachments': aCnt,
      };
    } catch (_) {
      return {'notes': 0, 'folders': 0, 'tasks': 0, 'attachments': 0};
    }
  }

  /// Counts unique normalized local attachment references across active-user
  /// non-deleted notes, following `BackupEngine` discovery and deduplication rules.
  Future<int> _countUniqueNoteAttachments(
      List<Map<String, Object?>> noteRows) async {
    String? docsDirPath =
        AttachmentUriResolver.cachedDocsDirPath ?? _lastCustomDocumentsDir?.path;
    if (docsDirPath == null) {
      try {
        docsDirPath = (await getApplicationDocumentsDirectory()).path;
      } catch (_) {
        docsDirPath = null;
      }
    }

    final uniqueAttachments = <String>{};

    void collectRef(String? rawUri) {
      if (rawUri == null) return;
      final trimmed = rawUri.trim();
      if (trimmed.isEmpty) return;

      final norm = BackupSerializer.normalizeAttachmentUri(
        trimmed,
        docsDirPath: docsDirPath,
      );
      if (!norm.startsWith(BackupFormat.attachmentSchemePrefix)) return;

      final baseFilename =
          norm.substring(BackupFormat.attachmentSchemePrefix.length);
      if (baseFilename.isEmpty) return;

      uniqueAttachments.add(baseFilename.toLowerCase());
    }

    for (final row in noteRows) {
      final isLocked = row['isLocked'] == true || row['isLocked'] == 1;
      if (!isLocked) {
        final content = (row['content'] as String?) ?? '';
        if (content.isNotEmpty) {
          for (final img in AttachmentUriResolver.findMarkdownImages(content)) {
            collectRef(img.destination);
          }
        }
      }

      final rawAtt = row['attachments'];
      if (rawAtt is String && rawAtt.trim().isNotEmpty) {
        try {
          final decoded = jsonDecode(rawAtt);
          if (decoded is List) {
            for (final item in decoded) {
              if (item is Map) {
                final attMap = Map<String, dynamic>.from(item);
                final pathStr = attMap['path'] as String? ??
                    attMap['url'] as String? ??
                    '';
                if (pathStr.isNotEmpty) {
                  collectRef(pathStr);
                }
                final urlStr = attMap['url'] as String? ?? '';
                if (urlStr.isNotEmpty && urlStr != pathStr) {
                  collectRef(urlStr);
                }
              }
            }
          }
        } catch (_) {
          // Malformed attachment JSON on a single note must not break counting.
        }
      }
    }

    return uniqueAttachments.length;
  }

  // ── Concurrency Protection Helper ─────────────────────────────────────────
  bool _startOperation(BackupOperationState state) {
    if (_operationState != BackupOperationState.idle) {
      _errorMessage =
          'Another operation is currently in progress. Please wait.';
      notifyListeners();
      return false;
    }
    _operationState = state;
    _errorMessage = null;
    _infoMessage = null;
    _warningMessage = null;
    notifyListeners();
    return true;
  }

  void _finishOperation() {
    _operationState = BackupOperationState.idle;
    _currentRestoreStage = null;
    notifyListeners();
  }

  void clearMessages() {
    _errorMessage = null;
    _infoMessage = null;
    _warningMessage = null;
    notifyListeners();
  }

  // ── 0. Automatic Backup Configuration & Drive Authorization Status ──────
  /// Silently checks whether Google Drive authorization has been granted for
  /// the active Google session without displaying consent UI.
  Future<void> refreshDriveAuthorizationStatus() async {
    if (_sessionManager.activeSessionType != SessionType.google) {
      if (_isDriveAuthorized) {
        _isDriveAuthorized = false;
        notifyListeners();
      }
      return;
    }
    final adapter = _storageAdapter;
    if (adapter is! GoogleDriveBackupService) {
      if (!_isDriveAuthorized) {
        _isDriveAuthorized = true;
        notifyListeners();
      }
      return;
    }
    final authorized = await adapter.isDriveAuthorized();
    if (_isDriveAuthorized != authorized) {
      _isDriveAuthorized = authorized;
      notifyListeners();
    }
  }

  /// Interactively requests Google Drive authorization (`drive.file`) when
  /// initiated by a user tap on the Backup & Sync screen.
  Future<bool> connectGoogleDrive() async {
    if (_sessionManager.activeSessionType != SessionType.google) {
      _errorMessage =
          'Please sign in with Google first to enable Google Drive backups.';
      notifyListeners();
      return false;
    }
    final adapter = _storageAdapter;
    if (adapter is! GoogleDriveBackupService) {
      _isDriveAuthorized = true;
      notifyListeners();
      return true;
    }
    if (!_startOperation(BackupOperationState.loadingCloudBackups)) {
      return false;
    }
    try {
      final granted = await adapter.requestDriveAuthorization();
      _isDriveAuthorized = granted;
      if (granted) {
        _infoMessage = 'Google Drive connected successfully.';
      } else {
        _errorMessage =
            "Quick Notes doesn't currently have permission to access Google Drive. Please grant Google Drive access when prompted.";
      }
      return granted;
    } on DriveStorageException catch (e) {
      _isDriveAuthorized = false;
      _errorMessage = mapDriveError(e);
      return false;
    } catch (_) {
      _isDriveAuthorized = false;
      _errorMessage =
          "Quick Notes doesn't currently have permission to access Google Drive. Please grant Google Drive access when prompted.";
      return false;
    } finally {
      _finishOperation();
    }
  }

  /// Loads the Auto Backup configuration for the active canonical user.
  Future<void> loadAutoBackupConfig() async {
    final userId = _sessionManager.activeUserId;
    if (userId == null || userId.trim().isEmpty) {
      _autoBackupConfig = AutoBackupConfig.initial('guest');
      notifyListeners();
      return;
    }
    _autoBackupConfig =
        await _autoBackupSettingsRepository.getConfig(userId.trim());
    notifyListeners();
  }

  /// Sets the Auto Backup enabled state.
  ///
  /// When [enabled] is `true`:
  /// - Resumes previous frequency or falls back to [fallbackFrequency] (default: [AutoBackupFrequency.daily]).
  /// - Persists the configuration and registers background work.
  /// - Does NOT immediately execute a backup.
  ///
  /// When [enabled] is `false`:
  /// - Sets frequency to [AutoBackupFrequency.off].
  /// - Persists the configuration and cancels the background schedule.
  /// - Does NOT delete existing automatic or manual backups.
  Future<bool> setAutoBackupEnabled(
    bool enabled, {
    AutoBackupFrequency? fallbackFrequency,
  }) async {
    if (!enabled) {
      return await updateAutoBackupFrequency(AutoBackupFrequency.off);
    }

    final targetFrequency = fallbackFrequency ??
        ((_autoBackupConfig != null && _autoBackupConfig!.frequency.isEnabled)
            ? _autoBackupConfig!.frequency
            : AutoBackupFrequency.daily);

    return await updateAutoBackupFrequency(targetFrequency);
  }

  /// Updates the Auto Backup frequency adhering to the strict execution order:
  /// 1. Persist the updated configuration successfully in storage.
  /// 2. Update/reschedule the Android scheduler via [AutoBackupScheduler].
  ///
  /// If persistence fails, the scheduler is NOT called.
  Future<bool> updateAutoBackupFrequency(
    AutoBackupFrequency frequency,
  ) async {
    final userId = _sessionManager.activeUserId;
    if (userId == null || userId.trim().isEmpty) {
      _errorMessage =
          'No active user session found to configure automatic backup.';
      notifyListeners();
      return false;
    }

    final trimmedId = userId.trim();

    try {
      // 1. FIRST: Persist the configuration successfully
      final updatedConfig = await _autoBackupSettingsRepository.updateFrequency(
        trimmedId,
        frequency,
      );
      _autoBackupConfig = updatedConfig;
      notifyListeners();

      // 2. THEN: Update/reschedule the Android scheduler
      try {
        await _autoBackupScheduler.handleFrequencyChanged(trimmedId);
      } catch (_) {
        // Platform scheduler exception handled gracefully
      }

      return true;
    } catch (e) {
      _errorMessage = 'Failed to save automatic backup settings: $e';
      notifyListeners();
      return false;
    }
  }

  // ── 1. Local Backup Creation ──────────────────────────────────────────────
  Future<BackupResult?> createLocalBackup({
    Directory? customBackupDir,
    Directory? customDocumentsDir,
  }) async {
    final userId = _sessionManager.activeUserId ?? 'unknown_user';
    final acquired = await _backupLock.acquire(
      operation: 'manual_backup',
      userId: userId,
    );
    if (!acquired) {
      _errorMessage =
          'Another backup or restore operation is currently in progress. Please wait.';
      notifyListeners();
      return null;
    }

    try {
      if (!_startOperation(BackupOperationState.creatingLocalBackup)) return null;

      try {
        if (customDocumentsDir != null) {
          _lastCustomDocumentsDir = customDocumentsDir;
        }
        final result = await _backupEngine.createBackup(
          customBackupDir: customBackupDir,
          customDocumentsDir: customDocumentsDir,
          mode: BackupMode.manual,
        );

        _lastLocalBackupResult = result;
        if (result.success) {
          _warningMessage =
              result.warnings.isNotEmpty ? result.warnings.join('\n') : null;
          _infoMessage =
              'Local backup created successfully (${result.noteCount} notes, ${result.folderCount} folders).';
        } else {
          _errorMessage = 'Local backup creation failed: ${result.error}';
        }
        return result;
      } catch (e) {
        _errorMessage =
            'An unexpected error occurred during local backup creation.';
        return BackupResult.failure(error: e.toString());
      } finally {
        _finishOperation();
      }
    } finally {
      await _backupLock.release();
    }
  }

  RemoteBackupMetadata? _lastUploadedCloudBackup;
  RemoteBackupMetadata? get lastUploadedCloudBackup => _lastUploadedCloudBackup;

  Future<void> _markSessionEstablishedIfActiveUser() async {
    final activeUserId = _sessionManager.activeUserId;
    if (activeUserId == null || activeUserId.trim().isEmpty) {
      return;
    }
    await _sessionManager.markSessionEstablished(userId: activeUserId);
  }

  // ── 2. Cloud Backup Upload ────────────────────────────────────────────────
  /// Always generates a fresh point-in-time `.qnb` snapshot from the live
  /// SQLite database and attachments before uploading to Google Drive.
  Future<RemoteBackupMetadata?> uploadCloudBackup({
    Directory? customBackupDir,
    Directory? customDocumentsDir,
  }) async {
    final lockUserId = _sessionManager.activeUserId ?? 'unknown_user';
    final acquired = await _backupLock.acquire(
      operation: 'manual_upload',
      userId: lockUserId,
    );
    if (!acquired) {
      _errorMessage =
          'Another backup or restore operation is currently in progress. Please wait.';
      notifyListeners();
      return null;
    }

    try {
      if (!_startOperation(BackupOperationState.uploadingCloudBackup)) {
        return null;
      }

      Directory? ownedTempDir;
      try {
        if (customDocumentsDir != null) {
          _lastCustomDocumentsDir = customDocumentsDir;
        }
        final effectiveDocsDir =
            customDocumentsDir ?? _lastCustomDocumentsDir;
        final targetBackupDir = customBackupDir ??
            (ownedTempDir =
                Directory.systemTemp.createTempSync('quicknotes_cloud_upload_'));

        final freshResult = await _backupEngine.createBackup(
          customBackupDir: targetBackupDir,
          customDocumentsDir: effectiveDocsDir,
          mode: BackupMode.manual,
        );

        final manifest = freshResult.validationResult?.manifest;
        if (!freshResult.success ||
            freshResult.filePath == null ||
            manifest == null ||
            !File(freshResult.filePath!).existsSync()) {
          _errorMessage = freshResult.error ??
              'Failed to create a fresh backup snapshot for upload.';
          return null;
        }

        final freshFile = File(freshResult.filePath!);
        final remoteMetadata = await _storageAdapter.uploadBackup(
          localBackupFile: freshFile,
          manifest: manifest,
        );

        _lastUploadedCloudBackup = remoteMetadata;
        _isDriveAuthorized = true;
        await _markSessionEstablishedIfActiveUser();
        final preservedWarning =
            freshResult.warnings.isNotEmpty ? freshResult.warnings.join('\n') : null;
        _infoMessage = 'Backup uploaded to Google Drive successfully.';
        await fetchCloudBackups();
        _warningMessage = preservedWarning;
        return remoteMetadata;
      } on DriveStorageException catch (e) {
        if (e.type == DriveStorageErrorType.permissionDenied ||
            e.type == DriveStorageErrorType.unauthenticated) {
          _isDriveAuthorized = false;
        }
        _errorMessage = mapDriveError(e);
        return null;
      } catch (e) {
        _errorMessage = 'Failed to upload backup to cloud storage.';
        return null;
      } finally {
        if (ownedTempDir != null && ownedTempDir.existsSync()) {
          try {
            ownedTempDir.deleteSync(recursive: true);
          } catch (_) {}
        }
        _finishOperation();
      }
    } finally {
      await _backupLock.release();
    }
  }

  // ── 3. Fetch Cloud Backups Listing ────────────────────────────────────────
  Future<List<RemoteBackupMetadata>> fetchCloudBackups() async {
    if (_operationState != BackupOperationState.idle &&
        _operationState != BackupOperationState.uploadingCloudBackup &&
        _operationState != BackupOperationState.deletingCloudBackup) {
      return _remoteBackups;
    }

    final previousState = _operationState;
    if (previousState == BackupOperationState.idle) {
      _operationState = BackupOperationState.loadingCloudBackups;
      notifyListeners();
    }

    try {
      final list = await _storageAdapter.listBackups();
      _isDriveAuthorized = true;
      list.sort((a, b) => b.createdAt.compareTo(a.createdAt));
      _remoteBackups = list;
      return list;
    } on DriveStorageException catch (e) {
      if (e.type == DriveStorageErrorType.permissionDenied ||
          e.type == DriveStorageErrorType.unauthenticated) {
        _isDriveAuthorized = false;
      }
      _errorMessage = mapDriveError(e);
      return const [];
    } catch (e) {
      debugPrint('fetchCloudBackups error: $e');
      _errorMessage =
          'Failed to retrieve cloud backup listing: ${e.toString()}';
      return const [];
    } finally {
      if (previousState == BackupOperationState.idle) {
        _finishOperation();
      }
    }
  }

  // ── 4. Restore from Backup (Cloud or Local) ───────────────────────────────
  Future<RestoreResult?> restoreBackup({
    required String backupFilePath,
    Directory? customDocumentsDir,
    bool forceOfflineOverride = false,
  }) async {
    final userId = _sessionManager.activeUserId ?? 'unknown_user';
    final acquired = await _backupLock.acquire(
      operation: 'manual_restore',
      userId: userId,
    );
    if (!acquired) {
      _errorMessage =
          'Another backup or restore operation is currently in progress. Please wait.';
      notifyListeners();
      return null;
    }

    RestoreResult? completedResult;
    try {
      if (!_startOperation(BackupOperationState.restoring)) return null;

      try {
        _currentRestoreStage = 'Validating backup...';
        notifyListeners();

        final result = await _restoreEngine.restoreFromBackup(
          backupFilePath: backupFilePath,
          customDocumentsDir: customDocumentsDir,
          forceOfflineOverride: forceOfflineOverride,
        );

        completedResult = result;
        _lastRestoreResult = result;
        if (result.success) {
          _applyRestoreSuccessMessages(result, isCloud: false);
        } else {
          _errorMessage = mapRestoreError(result);
        }
        return result;
      } catch (e) {
        _errorMessage = 'The backup could not be restored safely.';
        return RestoreResult.failure(
          error: RestoreError(
            type: RestoreErrorType.databaseRestoreFailed,
            message: e.toString(),
          ),
        );
      } finally {
        _finishOperation();
      }
    } finally {
      try {
        if (completedResult?.success == true) {
          await _backupLock.runWithRestoreCompletionCallback(() async {
            await _onRestoreCompleted?.call();
          });
        } else if (completedResult?.rolledBack == true ||
            completedResult?.error?.type == RestoreErrorType.rollbackFailed) {
          try {
            await _backupLock.runWithRestoreCompletionCallback(() async {
              await _onRollbackCompleted?.call();
            });
          } catch (_) {}
        }
      } finally {
        await _backupLock.release();
      }
    }
  }

  /// Inspects a local .qnb file safely via BackupValidator without mutating data or performing restore.
  Future<RemoteBackupMetadata?> inspectLocalBackup(File file) async {
    if (!file.existsSync()) {
      _errorMessage = 'Specified backup file does not exist on disk.';
      notifyListeners();
      return null;
    }
    if (!file.path.toLowerCase().endsWith('.qnb')) {
      _errorMessage =
          'Selected file is not a valid .qnb Quick Notes backup file.';
      notifyListeners();
      return null;
    }

    try {
      final zipBytes = file.readAsBytesSync();
      final archiveInput = BackupArchiveInput.fromZipBytes(zipBytes);
      String? expectedProviderUserIdHash;
      String? legacyExpectedProviderUserIdHash;
      String? expectedProvider;
      final activeUserId = _sessionManager.activeUserId;
      if (activeUserId != null && activeUserId.isNotEmpty) {
        expectedProvider =
            _sessionManager.activeSessionType == SessionType.google
                ? 'google'
                : 'offline';
        final db = await DatabaseService.instance.database;
        final identityMaps = await db.query(
          'user_identities',
          where: 'userId = ?',
          whereArgs: [activeUserId],
          limit: 1,
        );
        if (identityMaps.isNotEmpty) {
          final pUserId = identityMaps.first['providerUserId'] as String? ?? '';
          expectedProvider =
              identityMaps.first['provider'] as String? ?? expectedProvider;
          expectedProviderUserIdHash = BackupIntegrity.sha256String(pUserId);
          legacyExpectedProviderUserIdHash =
              BackupIntegrity.legacyPreP04Sha256String(pUserId);
        }
      }

      final validationResult = await BackupValidator.validate(
        archiveInput: archiveInput,
        expectedProviderUserIdHash: expectedProviderUserIdHash,
        legacyExpectedProviderUserIdHash: legacyExpectedProviderUserIdHash,
        expectedProvider: expectedProvider,
      );

      if (!validationResult.isValid || validationResult.manifest == null) {
        final firstError = validationResult.errors.isNotEmpty
            ? validationResult.errors.first.message
            : 'Backup validation failed.';
        _errorMessage =
            'This backup could not be verified and was not restored ($firstError).';
        notifyListeners();
        return null;
      }

      final manifest = validationResult.manifest!;
      return RemoteBackupMetadata(
        remoteFileId: file.path,
        fileName: p.basename(file.path),
        fileSizeBytes: file.lengthSync(),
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
        sha256Checksum: '',
        requiresOfflineOverride: validationResult.identityStatus ==
            BackupIdentityStatus.offlineOverrideNeeded,
      );
    } catch (_) {
      _errorMessage =
          'Selected file could not be parsed as a valid .qnb archive.';
      notifyListeners();
      return null;
    }
  }

  /// Restores from a local .qnb file safely.
  Future<RestoreResult?> restoreLocalBackup({
    required File localFile,
    Directory? customDocumentsDir,
    bool forceOfflineOverride = false,
  }) async {
    if (!localFile.existsSync()) {
      _errorMessage = 'Local backup file does not exist.';
      notifyListeners();
      return null;
    }
    return restoreBackup(
      backupFilePath: localFile.path,
      customDocumentsDir: customDocumentsDir,
      forceOfflineOverride: forceOfflineOverride,
    );
  }

  // ── 5. Cloud Restore Flow (Download -> Restore) ───────────────────────────
  Future<RestoreResult?> downloadAndRestoreCloudBackup({
    required String remoteFileId,
    required Directory tempDownloadDir,
    Directory? customDocumentsDir,
    bool forceOfflineOverride = false,
  }) async {
    final lockUserId = _sessionManager.activeUserId ?? 'unknown_user';
    final acquired = await _backupLock.acquire(
      operation: 'manual_restore',
      userId: lockUserId,
    );
    if (!acquired) {
      _errorMessage =
          'Another backup or restore operation is currently in progress. Please wait.';
      notifyListeners();
      return null;
    }

    RestoreResult? completedResult;
    try {
      if (!_startOperation(BackupOperationState.restoring)) return null;

      File? tempDownloadedFile;
      try {
        _currentRestoreStage = 'Downloading backup from Google Drive...';
        notifyListeners();

        final destFile = File(
            p.join(tempDownloadDir.path, 'downloaded_cloud_$remoteFileId.qnb'));
        tempDownloadedFile = await _storageAdapter.downloadBackup(
          remoteFileId: remoteFileId,
          destinationLocalFile: destFile,
        );
        _isDriveAuthorized = true;

        _currentRestoreStage = 'Executing multi-resource restore...';
        notifyListeners();

        final result = await _restoreEngine.restoreFromBackup(
          backupFilePath: tempDownloadedFile.path,
          customDocumentsDir: customDocumentsDir,
          forceOfflineOverride: forceOfflineOverride,
        );

        completedResult = result;
        _lastRestoreResult = result;
        if (result.success) {
          await _markSessionEstablishedIfActiveUser();
          _applyRestoreSuccessMessages(result, isCloud: true);
        } else {
          _errorMessage = mapRestoreError(result);
        }
        return result;
      } on DriveStorageException catch (e) {
        _errorMessage = mapDriveError(e);
        return null;
      } catch (e) {
        _errorMessage =
            'The cloud backup could not be downloaded or restored safely.';
        return null;
      } finally {
        if (tempDownloadedFile != null && tempDownloadedFile.existsSync()) {
          try {
            tempDownloadedFile.deleteSync();
          } catch (_) {}
        }
        _finishOperation();
      }
    } finally {
      try {
        if (completedResult?.success == true) {
          await _backupLock.runWithRestoreCompletionCallback(() async {
            await _onRestoreCompleted?.call();
          });
        } else if (completedResult?.rolledBack == true ||
            completedResult?.error?.type == RestoreErrorType.rollbackFailed) {
          try {
            await _backupLock.runWithRestoreCompletionCallback(() async {
              await _onRollbackCompleted?.call();
            });
          } catch (_) {}
        }
      } finally {
        await _backupLock.release();
      }
    }
  }

  // ── 6. Delete Cloud Backup ────────────────────────────────────────────────
  Future<bool> deleteCloudBackup(dynamic target) async {
    final userId = _sessionManager.activeUserId ?? 'unknown_user';
    final acquired = await _backupLock.acquire(
      operation: 'manual_delete',
      userId: userId,
    );
    if (!acquired) {
      _errorMessage =
          'Another backup or restore operation is currently in progress. Please wait.';
      notifyListeners();
      return false;
    }

    try {
      if (!_startOperation(BackupOperationState.deletingCloudBackup))
        return false;

      final String remoteFileId = target is RemoteBackupMetadata
          ? target.remoteFileId
          : target.toString();

      try {
        await _storageAdapter.deleteBackup(remoteFileId);
        _isDriveAuthorized = true;
        _infoMessage = 'Cloud backup deleted successfully.';
        _remoteBackups =
            _remoteBackups.where((b) => b.remoteFileId != remoteFileId).toList();
        notifyListeners();
        return true;
      } on DriveStorageException catch (e) {
        if (e.type == DriveStorageErrorType.permissionDenied ||
            e.type == DriveStorageErrorType.unauthenticated) {
          _isDriveAuthorized = false;
        }
        _errorMessage = mapDriveError(e);
        return false;
      } catch (e) {
        _errorMessage = 'Failed to delete remote cloud backup.';
        return false;
      } finally {
        _finishOperation();
      }
    } finally {
      await _backupLock.release();
    }
  }

  void _applyRestoreSuccessMessages(
    RestoreResult result, {
    required bool isCloud,
  }) {
    _warningMessage =
        result.warnings.isNotEmpty ? result.warnings.join('\n') : null;
    if (result.hasUnrecoverableLockedNotes) {
      final readableNotes = result.noteCount - result.unrecoverableLockedNoteCount;
      _infoMessage =
          '${isCloud ? 'Cloud restore' : 'Restore'} finished with encrypted vault warning: '
          '$readableNotes readable note(s), ${result.folderCount} folders, and ${result.taskCount} tasks restored; '
          '${result.unrecoverableLockedNoteCount} vault-locked note(s) remain encrypted without the original Vault key.';
      return;
    }
    final prefix = isCloud ? 'Cloud restore complete!' : 'Restore complete!';
    _infoMessage =
        '$prefix Restored ${result.noteCount} notes, ${result.folderCount} folders, and ${result.taskCount} tasks.';
  }

  // ── 7. Human-Readable Error Mappings ─────────────────────────────────────
  static String mapDriveError(DriveStorageException exception) {
    switch (exception.type) {
      case DriveStorageErrorType.unauthenticated:
        return "Google Drive isn't connected. Please sign in with Google to enable cloud backups.";
      case DriveStorageErrorType.networkUnavailable:
        return 'No internet connection. Please check your network and try again.';
      case DriveStorageErrorType.permissionDenied:
        if (exception.message
            .contains('Google Drive permission denied (403):')) {
          final details = exception.message
              .split('Google Drive permission denied (403):')
              .last
              .trim();
          if (details.contains('disabled') ||
              details.contains('has not been used')) {
            return "Google Drive API is not enabled in Google Cloud Console. Please enable 'Google Drive API' for your project.";
          }
          if (details.isNotEmpty && details.length < 160) {
            return "Google Drive permission denied: $details";
          }
        }
        return "Quick Notes doesn't currently have permission to access Google Drive. Please grant Google Drive access when prompted.";
      case DriveStorageErrorType.backupNotFound:
        return 'This cloud backup is no longer available on Google Drive.';
      case DriveStorageErrorType.quotaExceeded:
      case DriveStorageErrorType.insufficientStorage:
        return 'Your Google Drive storage is full. Free up space and try again.';
      case DriveStorageErrorType.uploadFailed:
        return 'Failed to upload backup to Google Drive.';
      case DriveStorageErrorType.downloadFailed:
        return 'The backup file could not be downloaded safely.';
    }
  }

  static String mapRestoreError(RestoreResult result) {
    if (result.error == null) return 'Restore failed.';
    switch (result.error!.type) {
      case RestoreErrorType.identityMismatch:
        if (result.validationResult?.identityStatus ==
            BackupIdentityStatus.offlineOverrideNeeded) {
          return 'This backup was created with an offline account and requires explicit confirmation to restore into your current account.';
        }
        return 'Backup identity does not match your current Google account.';
      case RestoreErrorType.validationFailed:
      case RestoreErrorType.unsupportedSchema:
      case RestoreErrorType.invalidBackup:
        return 'This backup file is invalid, corrupted, or uses an unsupported database schema.';
      case RestoreErrorType.safetySnapshotFailed:
        return 'Could not create a safety snapshot before restoring. Restore aborted.';
      case RestoreErrorType.stagingFailed:
        return 'Failed to prepare backup files for restore. Restore aborted.';
      case RestoreErrorType.attachmentRestoreFailed:
        return 'Failed to restore image attachments. Your existing data remains untouched.';
      case RestoreErrorType.databaseRestoreFailed:
        return 'Failed to restore database records. Your existing data remains untouched.';
      case RestoreErrorType.filesystemCommitFailed:
        return 'Failed to commit attachment files. Database restored cleanly.';
      case RestoreErrorType.verificationFailed:
        return 'Post-restore verification failed. Database and attachments were rolled back to safety snapshot.';
      case RestoreErrorType.rollbackFailed:
        return 'Post-restore verification failed and rollback to safety snapshot also failed. A safety snapshot remains saved on device.';
      case RestoreErrorType.cleanupFailed:
        return 'Restore completed, but temporary files could not be cleaned up.';
    }
  }
}
