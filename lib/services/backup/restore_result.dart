import 'backup_validation_result.dart';

/// Categories of restore failures.
enum RestoreErrorType {
  validationFailed,
  identityMismatch,
  unsupportedSchema,
  invalidBackup,
  safetySnapshotFailed,
  stagingFailed,
  databaseRestoreFailed,
  attachmentRestoreFailed,
  filesystemCommitFailed,
  verificationFailed,
  rollbackFailed,
  cleanupFailed,
}

/// Single structured restore error.
class RestoreError {
  final RestoreErrorType type;
  final String message;
  final String? target;

  const RestoreError({
    required this.type,
    required this.message,
    this.target,
  });

  @override
  String toString() =>
      '[$type] $message${target != null ? " (target: $target)" : ""}';
}

/// RestoreResult — Structured outcome report emitted by RestoreEngine.
class RestoreResult {
  final bool success;
  final String? backupId;
  final DateTime? restoredAt;
  final int folderCount;
  final int noteCount;
  final int taskCount;
  final int attachmentCount;
  final BackupIdentityStatus identityStatus;
  final BackupValidationResult? validationResult;
  final String? safetySnapshotPath;
  final bool verificationPassed;
  final bool rolledBack;
  final int lockedNoteCount;
  final int unrecoverableLockedNoteCount;
  final List<String> warnings;
  final RestoreError? error;

  const RestoreResult({
    required this.success,
    this.backupId,
    this.restoredAt,
    this.folderCount = 0,
    this.noteCount = 0,
    this.taskCount = 0,
    this.attachmentCount = 0,
    this.identityStatus = BackupIdentityStatus.unknown,
    this.validationResult,
    this.safetySnapshotPath,
    this.verificationPassed = false,
    this.rolledBack = false,
    this.lockedNoteCount = 0,
    this.unrecoverableLockedNoteCount = 0,
    this.warnings = const [],
    this.error,
  });

  bool get hasWarnings => warnings.isNotEmpty;
  bool get hasUnrecoverableLockedNotes => unrecoverableLockedNoteCount > 0;

  factory RestoreResult.failure({
    required RestoreError error,
    BackupValidationResult? validationResult,
    String? safetySnapshotPath,
    bool rolledBack = false,
    List<String> warnings = const [],
  }) {
    return RestoreResult(
      success: false,
      error: error,
      validationResult: validationResult,
      safetySnapshotPath: safetySnapshotPath,
      rolledBack: rolledBack,
      warnings: warnings,
    );
  }

  factory RestoreResult.success({
    required String backupId,
    required DateTime restoredAt,
    required int folderCount,
    required int noteCount,
    required int taskCount,
    required int attachmentCount,
    required BackupIdentityStatus identityStatus,
    required BackupValidationResult validationResult,
    required String safetySnapshotPath,
    int lockedNoteCount = 0,
    int unrecoverableLockedNoteCount = 0,
    List<String> warnings = const [],
  }) {
    return RestoreResult(
      success: true,
      backupId: backupId,
      restoredAt: restoredAt,
      folderCount: folderCount,
      noteCount: noteCount,
      taskCount: taskCount,
      attachmentCount: attachmentCount,
      identityStatus: identityStatus,
      validationResult: validationResult,
      safetySnapshotPath: safetySnapshotPath,
      verificationPassed: true,
      lockedNoteCount: lockedNoteCount,
      unrecoverableLockedNoteCount: unrecoverableLockedNoteCount,
      warnings: warnings,
    );
  }
}
