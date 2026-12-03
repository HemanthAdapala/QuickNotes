import 'dart:io';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../models/auto_backup_config.dart';
import '../../models/session_type.dart';
import '../../repositories/auto_backup_settings_repository.dart';
import '../../repositories/user_identity_repository.dart';
import '../session_manager.dart';
import 'backup_engine.dart';
import 'backup_integrity.dart';
import 'backup_operation_lock.dart';
import 'backup_retention_manager.dart';
import 'backup_storage_adapter.dart';
import 'drive_storage_exception.dart';
import 'google_drive_backup_service.dart';
import 'remote_backup_metadata.dart';

/// Reasons why an automatic backup cannot or should not execute.
enum AutoBackupIneligibilityReason {
  noActiveUser,
  userMismatch,
  disabled,
  locked,
  notDue,
}

/// Evaluation result from [AutoBackupCoordinator.checkEligibility].
class AutoBackupEligibility {
  final bool isEligible;
  final bool isDue;
  final AutoBackupIneligibilityReason? reason;
  final String? message;
  final AutoBackupConfig? config;
  final DateTime? nextScheduledAt;

  const AutoBackupEligibility({
    required this.isEligible,
    required this.isDue,
    this.reason,
    this.message,
    this.config,
    this.nextScheduledAt,
  });

  @override
  String toString() =>
      'AutoBackupEligibility(eligible: $isEligible, due: $isDue, reason: $reason, next: $nextScheduledAt)';
}

/// High-level outcomes for an automatic backup run.
enum AutoBackupOutcome {
  success,
  failed,
  skipped,
  locked,
  reauthRequired,
}

/// Structured outcome returned by [AutoBackupCoordinator.runBackupIfDue] and [AutoBackupCoordinator.runBackupNow].
class AutoBackupResult {
  final AutoBackupOutcome outcome;
  final String? backupFilePath;
  final String? remoteFileId;
  final String? backupFilename;
  final String? message;
  final String? error;

  const AutoBackupResult({
    required this.outcome,
    this.backupFilePath,
    this.remoteFileId,
    this.backupFilename,
    this.message,
    this.error,
  });

  bool get isSuccess => outcome == AutoBackupOutcome.success;
  bool get isFailed => outcome == AutoBackupOutcome.failed;
  bool get isSkipped => outcome == AutoBackupOutcome.skipped;
  bool get isLocked => outcome == AutoBackupOutcome.locked;
  bool get isReauthRequired => outcome == AutoBackupOutcome.reauthRequired;

  factory AutoBackupResult.success({
    String? backupFilePath,
    String? remoteFileId,
    String? backupFilename,
    String? message,
  }) {
    return AutoBackupResult(
      outcome: AutoBackupOutcome.success,
      backupFilePath: backupFilePath,
      remoteFileId: remoteFileId,
      backupFilename: backupFilename,
      message: message,
    );
  }

  factory AutoBackupResult.failed(String error) {
    return AutoBackupResult(
      outcome: AutoBackupOutcome.failed,
      error: error,
      message: error,
    );
  }

  factory AutoBackupResult.skipped(String reason) {
    return AutoBackupResult(
      outcome: AutoBackupOutcome.skipped,
      message: reason,
    );
  }

  factory AutoBackupResult.locked(String message) {
    return AutoBackupResult(
      outcome: AutoBackupOutcome.locked,
      message: message,
      error: message,
    );
  }

  factory AutoBackupResult.reauthRequired(String message) {
    return AutoBackupResult(
      outcome: AutoBackupOutcome.reauthRequired,
      message: message,
      error: message,
    );
  }

  @override
  String toString() =>
      'AutoBackupResult(outcome: ${outcome.name}, file: $backupFilename, error: $error)';
}

/// AutoBackupCoordinator — Core execution coordinator and orchestrator for automated backups.
///
/// Responsibilities:
/// 1. Session resolution and active user validation.
/// 2. Concurrency protection via [BackupOperationLock].
/// 3. Dynamic storage routing:
///    - Offline users -> `<application_documents>/backups/auto/`.
///    - Google users -> Temporary staging -> Google Drive (`drive.file` scope) -> staging cleanup.
/// 4. Silent non-interactive authentication verification for Google users.
/// 5. Status management and sanitized failure reporting in [AutoBackupSettingsRepository].
/// 6. Invoking [BackupRetentionManager] strictly after confirmed backup success.
class AutoBackupCoordinator {
  final AutoBackupSettingsRepository _settingsRepository;
  final SessionManager _sessionManager;
  final BackupEngine _backupEngine;
  final BackupStorageAdapter? _storageAdapter;
  final GoogleSignIn? _googleSignIn;
  final GoogleSignInAuthorizationClient? _authorizationClient;
  final BackupRetentionManager _retentionManager;
  final BackupOperationLock _backupLock;
  final UserIdentityRepository? _userIdentityRepository;
  final Future<Directory> Function()? _documentsDirectoryProvider;
  final Future<bool> Function()? _googleAuthVerifier;

  AutoBackupCoordinator({
    AutoBackupSettingsRepository? settingsRepository,
    SessionManager? sessionManager,
    BackupEngine? backupEngine,
    BackupStorageAdapter? storageAdapter,
    GoogleSignIn? googleSignIn,
    GoogleSignInAuthorizationClient? authorizationClient,
    BackupRetentionManager? retentionManager,
    BackupOperationLock? backupLock,
    UserIdentityRepository? userIdentityRepository,
    Future<Directory> Function()? documentsDirectoryProvider,
    Future<bool> Function()? googleAuthVerifier,
  })  : _settingsRepository =
            settingsRepository ?? AutoBackupSettingsRepository(),
        _sessionManager = sessionManager ?? SessionManager(),
        _backupEngine = backupEngine ?? BackupEngine(),
        _storageAdapter = storageAdapter,
        _googleSignIn = googleSignIn,
        _authorizationClient = authorizationClient,
        _retentionManager = retentionManager ?? BackupRetentionManager(),
        _backupLock = backupLock ?? BackupOperationLock(),
        _userIdentityRepository = userIdentityRepository,
        _documentsDirectoryProvider = documentsDirectoryProvider,
        _googleAuthVerifier = googleAuthVerifier;

  bool get _shouldEnforceLocalUserIdentity =>
      _userIdentityRepository != null ||
      (_storageAdapter == null &&
          _authorizationClient == null &&
          _googleAuthVerifier == null);

  /// Whether a backup or restore operation is currently running.
  bool get isBackupRunning => _backupLock.isLocked;

  /// Evaluates whether an automated backup can and should run for the active user.
  Future<AutoBackupEligibility> checkEligibility({String? targetUserId}) async {
    await _sessionManager.reload();
    final activeUserId = _sessionManager.activeUserId;
    if (activeUserId == null || activeUserId.trim().isEmpty) {
      return const AutoBackupEligibility(
        isEligible: false,
        isDue: false,
        reason: AutoBackupIneligibilityReason.noActiveUser,
        message: 'No active canonical user session exists.',
      );
    }

    if (targetUserId != null &&
        targetUserId.trim().isNotEmpty &&
        targetUserId.trim() != activeUserId.trim()) {
      return const AutoBackupEligibility(
        isEligible: false,
        isDue: false,
        reason: AutoBackupIneligibilityReason.userMismatch,
        message: 'Target user does not match the active session user.',
      );
    }

    if (_shouldEnforceLocalUserIdentity) {
      final repo = _userIdentityRepository ?? SqliteUserIdentityRepository();
      final user = await repo.findUserById(activeUserId);
      if (user == null) {
        return const AutoBackupEligibility(
          isEligible: false,
          isDue: false,
          reason: AutoBackupIneligibilityReason.noActiveUser,
          message: 'Active canonical user no longer exists in local database.',
        );
      }
    }

    if (_backupLock.isLocked || await _backupLock.isLockedGlobally()) {
      return const AutoBackupEligibility(
        isEligible: false,
        isDue: false,
        reason: AutoBackupIneligibilityReason.locked,
        message: 'A backup or restore operation is currently active.',
      );
    }

    final config = await _settingsRepository.getConfig(
      activeUserId,
      reload: true,
    );
    if (!config.isEnabled) {
      return AutoBackupEligibility(
        isEligible: false,
        isDue: false,
        reason: AutoBackupIneligibilityReason.disabled,
        message: 'Automatic backup is turned off for this user.',
        config: config,
      );
    }

    // Determine due state based on frequency calendar calculation
    final nowUtc = DateTime.now().toUtc();
    DateTime? nextSchedule;
    bool isDue;

    if (config.lastSuccessfulAt == null) {
      // First run since enablement; execute immediately
      isDue = true;
    } else {
      try {
        nextSchedule =
            config.frequency.computeNextSchedule(config.lastSuccessfulAt!);
        isDue = !nowUtc.isBefore(nextSchedule);
      } catch (_) {
        isDue = true;
      }
    }

    if (!isDue) {
      return AutoBackupEligibility(
        isEligible: true,
        isDue: false,
        reason: AutoBackupIneligibilityReason.notDue,
        message: 'Automatic backup is not due yet.',
        config: config,
        nextScheduledAt: nextSchedule,
      );
    }

    return AutoBackupEligibility(
      isEligible: true,
      isDue: true,
      config: config,
      nextScheduledAt: nextSchedule,
    );
  }

  /// Evaluates eligibility and executes the backup only if it is currently due.
  Future<AutoBackupResult> runBackupIfDue({String? targetUserId}) async {
    final eligibility = await checkEligibility(targetUserId: targetUserId);

    if (!eligibility.isEligible) {
      if (eligibility.reason == AutoBackupIneligibilityReason.locked) {
        return AutoBackupResult.locked(
          eligibility.message ?? 'Backup operation is currently locked.',
        );
      }
      return AutoBackupResult.skipped(
        eligibility.message ?? 'Backup is not eligible to run.',
      );
    }

    if (!eligibility.isDue) {
      return AutoBackupResult.skipped(
        eligibility.message ?? 'Backup is not due yet.',
      );
    }

    return await _executeBackup(
      eligibility.config!.userId,
      eligibility.config!,
    );
  }

  /// Manually triggers an immediate automatic backup execution, bypassing the due check.
  ///
  /// Still validates active session, enabled frequency, and concurrency locks.
  Future<AutoBackupResult> runBackupNow({String? targetUserId}) async {
    await _sessionManager.reload();
    final activeUserId = _sessionManager.activeUserId;
    if (activeUserId == null || activeUserId.trim().isEmpty) {
      return AutoBackupResult.skipped(
        'No active canonical user session exists.',
      );
    }

    if (targetUserId != null &&
        targetUserId.trim().isNotEmpty &&
        targetUserId.trim() != activeUserId.trim()) {
      return AutoBackupResult.skipped(
        'Target user does not match the active session user.',
      );
    }

    if (_shouldEnforceLocalUserIdentity) {
      final repo = _userIdentityRepository ?? SqliteUserIdentityRepository();
      final user = await repo.findUserById(activeUserId);
      if (user == null) {
        return AutoBackupResult.skipped(
          'Active canonical user no longer exists in local database.',
        );
      }
    }

    if (_backupLock.isLocked || await _backupLock.isLockedGlobally()) {
      return AutoBackupResult.locked(
        'A backup or restore operation is currently active.',
      );
    }

    final config = await _settingsRepository.getConfig(
      activeUserId,
      reload: true,
    );
    if (!config.isEnabled) {
      return AutoBackupResult.skipped(
        'Automatic backup is turned off for this user.',
      );
    }

    return await _executeBackup(activeUserId, config);
  }

  /// Core coordinator execution routine protected by mutual exclusion.
  Future<AutoBackupResult> _executeBackup(
    String userId,
    AutoBackupConfig config,
  ) async {
    final acquired = await _backupLock.acquire(
      operation: 'auto_backup',
      userId: userId,
    );

    if (!acquired) {
      return AutoBackupResult.locked(
        'Failed to acquire backup lock; another operation is running.',
      );
    }

    try {
      // Re-verify session identity immediately after acquiring lock
      if (_sessionManager.activeUserId != userId) {
        const sessionSwitchedError =
            'User session changed immediately prior to backup execution.';
        await _settingsRepository.updateBackupStatus(
          userId: userId,
          status: AutoBackupStatus.failed,
          failureReason: sessionSwitchedError,
        );
        return AutoBackupResult.failed(sessionSwitchedError);
      }

      // Mark inProgress and record attempt timestamp
      final nowUtc = DateTime.now().toUtc();
      await _settingsRepository.updateLastAttemptedAt(userId, nowUtc);
      await _settingsRepository.updateBackupStatus(
        userId: userId,
        status: AutoBackupStatus.inProgress,
      );

      // Route storage based on active session type
      final sessionType = _sessionManager.activeSessionType;

      if (sessionType == SessionType.google) {
        return await _executeGoogleDriveBackup(userId, config);
      } else if (sessionType == SessionType.offline) {
        return await _executeOfflineBackup(userId, config);
      } else {
        final unsupportedError =
            'Unsupported session type for automatic backup: ${sessionType.toValue()}';
        await _settingsRepository.updateBackupStatus(
          userId: userId,
          status: AutoBackupStatus.failed,
          failureReason: unsupportedError,
        );
        return AutoBackupResult.failed(unsupportedError);
      }
    } finally {
      await _backupLock.release();
    }
  }

  /// Offline User Flow: Creates `.qnb` archive in `<application_documents>/backups/auto/`.
  Future<AutoBackupResult> _executeOfflineBackup(
    String userId,
    AutoBackupConfig config,
  ) async {
    Directory docsDir;
    if (_documentsDirectoryProvider != null) {
      docsDir = await _documentsDirectoryProvider!();
    } else {
      docsDir = await getApplicationDocumentsDirectory();
    }

    final autoBackupDir = Directory(p.join(docsDir.path, 'backups', 'auto'));
    if (!autoBackupDir.existsSync()) {
      autoBackupDir.createSync(recursive: true);
    }

    final backupResult = await _backupEngine.createBackup(
      customBackupDir: autoBackupDir,
      customDocumentsDir: docsDir,
      mode: BackupMode.automatic,
    );

    // Cross-session guard: ensure session did not switch during archive generation
    if (_sessionManager.activeUserId != userId) {
      if (backupResult.filePath != null) {
        final staleFile = File(backupResult.filePath!);
        if (staleFile.existsSync()) staleFile.deleteSync();
      }
      const switchedError =
          'User session changed during local backup archive creation.';
      await _settingsRepository.updateBackupStatus(
        userId: userId,
        status: AutoBackupStatus.failed,
        failureReason: switchedError,
      );
      return AutoBackupResult.failed(switchedError);
    }

    if (!backupResult.success || backupResult.filePath == null) {
      final errorMsg =
          backupResult.error ?? 'BackupEngine failed to create local archive.';
      await _settingsRepository.updateBackupStatus(
        userId: userId,
        status: AutoBackupStatus.failed,
        failureReason: errorMsg,
      );
      return AutoBackupResult.failed(errorMsg);
    }

    final backupFile = File(backupResult.filePath!);
    if (!backupFile.existsSync() || backupFile.lengthSync() == 0) {
      const errorMsg = 'Local backup file is missing or empty on disk.';
      await _settingsRepository.updateBackupStatus(
        userId: userId,
        status: AutoBackupStatus.failed,
        failureReason: errorMsg,
      );
      return AutoBackupResult.failed(errorMsg);
    }

    final filename = p.basename(backupFile.path);
    final successTime = backupResult.createdAt ?? DateTime.now().toUtc();

    // Mark successful execution in persistent repository
    await _settingsRepository.updateLastSuccessfulAt(
      userId: userId,
      successfulAt: successTime,
      backupFilename: filename,
    );

    // Enforce local retention strictly after confirmed backup success
    try {
      await _retentionManager.pruneLocalBackups(autoBackupDir: autoBackupDir);
    } catch (_) {
      // Retention failure must never fail an otherwise successful backup
    }

    return AutoBackupResult.success(
      backupFilePath: backupFile.path,
      backupFilename: filename,
      message: 'Local automatic backup created successfully.',
    );
  }

  /// Google Sign-In Flow: Silent auth verification -> Temp staging -> Google Drive upload -> Cleanup.
  Future<AutoBackupResult> _executeGoogleDriveBackup(
    String userId,
    AutoBackupConfig config,
  ) async {
    String? expectedGoogleUserId;
    String? expectedGoogleEmail;

    if (_shouldEnforceLocalUserIdentity) {
      final repo = _userIdentityRepository ?? SqliteUserIdentityRepository();
      final user = await repo.findUserById(userId);
      if (user == null) {
        return AutoBackupResult.skipped(
          'Active canonical user no longer exists in local database.',
        );
      }
      final googleIdentity = await repo.findIdentityForUser(userId, 'google');
      if (googleIdentity == null ||
          googleIdentity.providerUserId.trim().isEmpty ||
          googleIdentity.email == null ||
          googleIdentity.email!.trim().isEmpty) {
        const missingIdentityReason =
            'Google identity binding is missing for the active Quick Notes account.';
        await _settingsRepository.updateBackupStatus(
          userId: userId,
          status: AutoBackupStatus.reauthRequired,
          failureReason: missingIdentityReason,
        );
        return AutoBackupResult.reauthRequired(missingIdentityReason);
      }
      expectedGoogleUserId = googleIdentity.providerUserId.trim();
      expectedGoogleEmail = googleIdentity.email!.trim();
    }

    // 1. Silent, non-interactive auth verification with transient-vs-reauth classification
    final authCheck = await _checkGoogleAuthSilently(
      expectedGoogleUserId: expectedGoogleUserId,
      expectedGoogleEmail: expectedGoogleEmail,
    );
    if (authCheck.isTransientFailure) {
      final transientReason = authCheck.message ??
          'Temporary network or Google authentication error during Drive check.';
      await _settingsRepository.updateBackupStatus(
        userId: userId,
        status: AutoBackupStatus.failed,
        failureReason: transientReason,
      );
      return AutoBackupResult.failed(transientReason);
    }
    if (!authCheck.isAuthorized) {
      final reauthReason = authCheck.message ??
          'Google Drive authorization is missing, expired, or requires user interaction.';
      await _settingsRepository.updateBackupStatus(
        userId: userId,
        status: AutoBackupStatus.reauthRequired,
        failureReason: reauthReason,
      );
      return AutoBackupResult.reauthRequired(reauthReason);
    }

    // 2. Prepare isolated temporary staging directory
    final stagingDir =
        Directory.systemTemp.createTempSync('quick_notes_auto_backup_staging_');

    try {
      Directory docsDir;
      if (_documentsDirectoryProvider != null) {
        docsDir = await _documentsDirectoryProvider!();
      } else {
        docsDir = await getApplicationDocumentsDirectory();
      }

      // 3. Generate .qnb archive in staging directory
      final backupResult = await _backupEngine.createBackup(
        customBackupDir: stagingDir,
        customDocumentsDir: docsDir,
        mode: BackupMode.automatic,
      );

      // Session switch guard
      if (_sessionManager.activeUserId != userId) {
        const switchedError =
            'User session changed during cloud backup archive staging.';
        await _settingsRepository.updateBackupStatus(
          userId: userId,
          status: AutoBackupStatus.failed,
          failureReason: switchedError,
        );
        return AutoBackupResult.failed(switchedError);
      }

      if (!backupResult.success || backupResult.filePath == null) {
        final errorMsg = backupResult.error ??
            'BackupEngine failed to create staged cloud archive.';
        await _settingsRepository.updateBackupStatus(
          userId: userId,
          status: AutoBackupStatus.failed,
          failureReason: errorMsg,
        );
        return AutoBackupResult.failed(errorMsg);
      }

      final stagedFile = File(backupResult.filePath!);
      if (!stagedFile.existsSync() || stagedFile.lengthSync() == 0) {
        const errorMsg = 'Staged cloud backup archive is missing or empty.';
        await _settingsRepository.updateBackupStatus(
          userId: userId,
          status: AutoBackupStatus.failed,
          failureReason: errorMsg,
        );
        return AutoBackupResult.failed(errorMsg);
      }

      final manifest = backupResult.validationResult?.manifest;
      if (manifest == null) {
        const errorMsg =
            'Backup manifest is missing from staged validation result.';
        await _settingsRepository.updateBackupStatus(
          userId: userId,
          status: AutoBackupStatus.failed,
          failureReason: errorMsg,
        );
        return AutoBackupResult.failed(errorMsg);
      }

      if (expectedGoogleUserId != null) {
        final expectedStd = BackupIntegrity.sha256String(expectedGoogleUserId);
        final expectedLegacy =
            BackupIntegrity.legacyPreP04Sha256String(expectedGoogleUserId);
        final manifestHash = manifest.identity.providerUserIdHash.trim();
        if (manifestHash != expectedStd && manifestHash != expectedLegacy) {
          const identityMismatchError =
              'Backup manifest identity hash mismatch against active Google identity.';
          await _settingsRepository.updateBackupStatus(
            userId: userId,
            status: AutoBackupStatus.failed,
            failureReason: identityMismatchError,
          );
          return AutoBackupResult.failed(identityMismatchError);
        }
      }

      // 4. Upload staged archive via BackupStorageAdapter
      final adapter = _storageAdapter ??
          GoogleDriveBackupService(
            googleSignIn: _googleSignIn,
            authorizationClient: _authorizationClient,
            sessionManager: _sessionManager,
            expectedGoogleUserId: expectedGoogleUserId,
            expectedGoogleEmail: expectedGoogleEmail,
            userIdentityRepository: _userIdentityRepository,
            verifyDriveAccountIdentity: true,
            defaultBackupType: 'automatic',
            nonInteractive: true,
            promptUserForScope: false,
          );

      RemoteBackupMetadata metadata;
      if (adapter is GoogleDriveBackupService) {
        metadata = await adapter.uploadBackup(
          localBackupFile: stagedFile,
          manifest: manifest,
          backupType: 'automatic',
          nonInteractive: true,
        );
      } else {
        try {
          metadata = await (adapter as dynamic).uploadBackup(
            localBackupFile: stagedFile,
            manifest: manifest,
            backupType: 'automatic',
            nonInteractive: true,
          );
        } catch (_) {
          try {
            metadata = await (adapter as dynamic).uploadBackup(
              localBackupFile: stagedFile,
              manifest: manifest,
              backupType: 'automatic',
            );
          } catch (_) {
            metadata = await adapter.uploadBackup(
              localBackupFile: stagedFile,
              manifest: manifest,
            );
          }
        }
      }

      // Session switch guard post-upload
      if (_sessionManager.activeUserId != userId) {
        const switchedError =
            'User session changed during cloud backup upload.';
        await _settingsRepository.updateBackupStatus(
          userId: userId,
          status: AutoBackupStatus.failed,
          failureReason: switchedError,
        );
        return AutoBackupResult.failed(switchedError);
      }

      // 5. Verify upload success from returned metadata
      if (metadata.remoteFileId.trim().isEmpty) {
        const errorMsg = 'Remote storage returned empty backup file ID.';
        await _settingsRepository.updateBackupStatus(
          userId: userId,
          status: AutoBackupStatus.failed,
          failureReason: errorMsg,
        );
        return AutoBackupResult.failed(errorMsg);
      }

      // 6. Record remote backup ID to protect against manual backup pruning
      await _retentionManager.recordAutomatedCloudBackup(
        userId: userId,
        remoteFileId: metadata.remoteFileId,
      );

      // 7. Update persistent repository status and timestamps
      await _settingsRepository.updateLastSuccessfulAt(
        userId: userId,
        successfulAt: metadata.createdAt,
        backupFilename: metadata.fileName,
      );

      // 8. Invoke cloud retention strictly after confirmed backup success
      try {
        await _retentionManager.pruneGoogleDriveBackups(
          userId: userId,
          storageAdapter: adapter,
        );
      } catch (_) {
        // Retention failure must never fail an otherwise successful backup
      }

      return AutoBackupResult.success(
        remoteFileId: metadata.remoteFileId,
        backupFilename: metadata.fileName,
        message: 'Google Drive automatic backup completed successfully.',
      );
    } on DriveStorageException catch (e) {
      final isAuth = e.type == DriveStorageErrorType.unauthenticated ||
          e.type == DriveStorageErrorType.permissionDenied;
      final status =
          isAuth ? AutoBackupStatus.reauthRequired : AutoBackupStatus.failed;
      await _settingsRepository.updateBackupStatus(
        userId: userId,
        status: status,
        failureReason: e.message,
      );
      return isAuth
          ? AutoBackupResult.reauthRequired(e.message)
          : AutoBackupResult.failed(e.message);
    } catch (e) {
      final sanitized =
          AutoBackupConfig.sanitizeFailureReason(e.toString()) ?? 'Upload failed';
      final isAuth = sanitized.toLowerCase().contains('authentication') ||
          sanitized.toLowerCase().contains('reauth');
      final status =
          isAuth ? AutoBackupStatus.reauthRequired : AutoBackupStatus.failed;
      await _settingsRepository.updateBackupStatus(
        userId: userId,
        status: status,
        failureReason: sanitized,
      );
      return isAuth
          ? AutoBackupResult.reauthRequired(sanitized)
          : AutoBackupResult.failed(sanitized);
    } finally {
      // 9. Guaranteed cleanup of temporary local staging archive and directory
      try {
        if (stagingDir.existsSync()) {
          stagingDir.deleteSync(recursive: true);
        }
      } catch (_) {
        // Safe staging cleanup suppression
      }
    }
  }

  /// Silent, non-interactive Google Drive authorization verification with
  /// structured failure classification so transient network/SDK failures do not
  /// spuriously mark the account as [AutoBackupStatus.reauthRequired].
  Future<DriveAuthCheckResult> _checkGoogleAuthSilently({
    String? expectedGoogleUserId,
    String? expectedGoogleEmail,
  }) async {
    if (_googleAuthVerifier != null) {
      final ok = await _googleAuthVerifier!();
      return DriveAuthCheckResult(
        status: ok
            ? DriveAuthCheckStatus.authorized
            : DriveAuthCheckStatus.reauthRequired,
      );
    }

    try {
      if (_sessionManager.activeSessionType != SessionType.google ||
          !_sessionManager.isLoggedIn) {
        return const DriveAuthCheckResult(
          status: DriveAuthCheckStatus.reauthRequired,
          message: 'Active session is not an authenticated Google session.',
        );
      }

      final adapter = _storageAdapter;
      if (adapter is GoogleDriveBackupService) {
        return await adapter.checkDriveAuthorizationStatus();
      }

      final verifierService = GoogleDriveBackupService(
        googleSignIn: _googleSignIn,
        authorizationClient: _authorizationClient,
        sessionManager: _sessionManager,
        expectedGoogleUserId: expectedGoogleUserId,
        expectedGoogleEmail: expectedGoogleEmail,
        userIdentityRepository: _userIdentityRepository,
        verifyDriveAccountIdentity: _shouldEnforceLocalUserIdentity,
        nonInteractive: true,
        promptUserForScope: false,
      );
      return await verifierService.checkDriveAuthorizationStatus();
    } catch (e) {
      return DriveAuthCheckResult(
        status: DriveAuthCheckStatus.transientFailure,
        message: AutoBackupConfig.sanitizeFailureReason(e.toString()) ??
            'Google authorization check failed transiently.',
      );
    }
  }
}
