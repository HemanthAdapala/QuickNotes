import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../../models/folder.dart';
import '../../models/session_type.dart';
import '../../models/task_item.dart';
import '../database_service.dart';
import '../note_notification_id_store.dart';
import '../note_reminder_reconciler.dart';
import '../notification_id_manager.dart';
import '../session_manager.dart';
import '../vault_service.dart';
import 'attachment_uri_resolver.dart';
import 'backup_engine.dart';
import 'backup_format.dart';
import 'backup_integrity.dart';
import 'backup_serializer.dart';
import 'backup_validation_result.dart';
import 'backup_validator.dart';
import 'restore_result.dart';

/// RestoreEngine — Hardened orchestrator for multi-resource atomic restore operations.
///
/// Multi-Resource Safety Pipeline: PREPARE -> COMMIT -> VERIFY -> FINALIZE
///
/// Invariants:
/// 1. UNTRUSTED INPUT: Incoming .qnb file validated via BackupValidator before any mutation.
/// 2. STRICT SCHEMA POLICY: Only databaseSchemaVersion == 18 supported. Older/newer rejected.
/// 3. IDENTITY ISOLATION: Restoring across different authenticated identities is strictly BLOCKED.
/// 4. PRE-RESTORE SAFETY SNAPSHOT: Full local .qnb safety snapshot captured before commit phase.
/// 5. ATTACHMENT STAGING & ROLLBACK: Attachments staged first; previous attachments preserved in rollback workspace.
/// 6. SQLITE TRANSACTION: Multi-table replace executed inside database transaction with ZERO sync_outbox events.
/// 7. INTERNAL NON-RECURSIVE ROLLBACK: Explicit _rollbackRestore helper prevents recursive restore loops.
class RestoreEngine {
  final DatabaseService _dbService;
  final SessionManager _sessionManager;
  final BackupEngine _backupEngine;
  final int Function(Set<int> usedIds)? _notificationIdAllocator;
  final bool Function()? _forcePostCommitVerificationFailure;
  final NoteReminderReconciler? _noteReminderReconciler;
  final NoteNotificationIdStore? _noteIdStore;
  final Future<bool> Function()? _postCommitReconcile;
  final Future<bool> Function()? _rollbackTaskReconcile;

  RestoreEngine({
    DatabaseService? dbService,
    SessionManager? sessionManager,
    BackupEngine? backupEngine,
    int Function(Set<int> usedIds)? notificationIdAllocator,
    bool Function()? forcePostCommitVerificationFailure,
    NoteReminderReconciler? noteReminderReconciler,
    NoteNotificationIdStore? noteIdStore,
    Future<bool> Function()? postCommitReconcile,
    Future<bool> Function()? rollbackTaskReconcile,
  })  : _dbService = dbService ?? DatabaseService.instance,
        _sessionManager = sessionManager ?? SessionManager(),
        _backupEngine = backupEngine ??
            BackupEngine(
              dbService: dbService,
              sessionManager: sessionManager,
            ),
        _notificationIdAllocator = notificationIdAllocator,
        _forcePostCommitVerificationFailure =
            forcePostCommitVerificationFailure,
        _noteReminderReconciler = noteReminderReconciler,
        _noteIdStore = noteIdStore,
        _postCommitReconcile = postCommitReconcile,
        _rollbackTaskReconcile = rollbackTaskReconcile;

  static String recoveryJournalPathForUser(String docsDirPath, String userId) {
    final safeUserId = userId.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
    return p.join(docsDirPath, 'restore_alarm_recovery_$safeUserId.json');
  }

  static String rollbackFailedMarkerPathForUser(
    String docsDirPath,
    String userId,
  ) {
    final safeUserId = userId.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
    return p.join(docsDirPath, 'restore_rollback_failed_$safeUserId.json');
  }

  static String recoveryPendingFlagKey(String userId) =>
      'restore_recovery_pending_$userId';

  static String rollbackFailedFlagKey(String userId) =>
      'restore_rollback_failed_$userId';

  /// Executes a multi-resource atomic restore of a validated local .qnb backup file.
  Future<RestoreResult> restoreFromBackup({
    required String backupFilePath,
    Directory? customDocumentsDir,
    bool forceOfflineOverride = false,
  }) async {
    final activeUserId = _sessionManager.activeUserId;
    if (activeUserId == null || activeUserId.isEmpty) {
      return RestoreResult.failure(
        error: const RestoreError(
          type: RestoreErrorType.identityMismatch,
          message: 'No active canonical user session exists for restore',
        ),
      );
    }

    final backupFile = File(backupFilePath);
    if (!backupFile.existsSync()) {
      return RestoreResult.failure(
        error: RestoreError(
          type: RestoreErrorType.invalidBackup,
          message: 'Specified backup file does not exist on disk',
          target: backupFilePath,
        ),
      );
    }

    Directory? docsDir;
    Directory? tempWorkspace;
    Directory? attachmentRollbackWorkspace;
    final stagedNewAttachmentFiles = <File>[];
    final stagedNewPathsNormalized = <String>{};
    String? safetySnapshotPath;
    String? previousSyncCursor;
    Database? activeDb;
    File? journalFile;
    bool dbCommitted = false;
    Map<String, int> oldNotificationIdByTaskId = const {};
    Set<int> oldNoteNotificationIds = <int>{};
    List<Map<String, dynamic>> copiedOutboxRows = const [];

    try {
      // ── STAGE 1: PREPARE & VALIDATE (Touchless Gate) ────────────────────
      final zipBytes = backupFile.readAsBytesSync();
      final archiveInput = BackupArchiveInput.fromZipBytes(zipBytes);

      String expectedProviderUserIdHash =
          BackupIntegrity.sha256String(activeUserId);
      String legacyExpectedProviderUserIdHash =
          BackupIntegrity.legacyPreP04Sha256String(activeUserId);
      final db = await _dbService.database;
      activeDb = db;

      final identityMaps = await db.query(
        'user_identities',
        where: 'userId = ?',
        whereArgs: [activeUserId],
        limit: 1,
      );

      String expectedProvider =
          _sessionManager.activeSessionType == SessionType.google
              ? 'google'
              : 'offline';
      if (identityMaps.isNotEmpty) {
        final pUserId = identityMaps.first['providerUserId'] as String? ?? '';
        expectedProvider =
            identityMaps.first['provider'] as String? ?? expectedProvider;
        expectedProviderUserIdHash = BackupIntegrity.sha256String(pUserId);
        legacyExpectedProviderUserIdHash =
            BackupIntegrity.legacyPreP04Sha256String(pUserId);
      }

      // Gate 1: BackupValidator Check (Strict Schema v18 & Format v1 Check)
      final validationResult = await BackupValidator.validate(
        archiveInput: archiveInput,
        expectedProviderUserIdHash: expectedProviderUserIdHash,
        legacyExpectedProviderUserIdHash: legacyExpectedProviderUserIdHash,
        expectedProvider: expectedProvider,
      );

      if (!validationResult.isValid) {
        return RestoreResult.failure(
          error: RestoreError(
            type: RestoreErrorType.validationFailed,
            message:
                'Backup file failed pre-restore validation: ${validationResult.errors.first.message}',
            target: validationResult.errors.first.targetPath,
          ),
          validationResult: validationResult,
        );
      }

      // Gate 2: Identity Isolation Guard
      if (validationResult.identityStatus == BackupIdentityStatus.mismatch) {
        return RestoreResult.failure(
          error: const RestoreError(
            type: RestoreErrorType.identityMismatch,
            message:
                'Identity isolation guard blocked restore: Backup identity does not match current authenticated user',
          ),
          validationResult: validationResult,
        );
      }
      if (validationResult.identityStatus ==
              BackupIdentityStatus.offlineOverrideNeeded &&
          !forceOfflineOverride) {
        return RestoreResult.failure(
          error: const RestoreError(
            type: RestoreErrorType.identityMismatch,
            message:
                'Identity isolation guard blocked restore: Backup was created by an offline identity and requires explicit user override',
          ),
          validationResult: validationResult,
        );
      }

      // Gate 3: Create Isolated Restore Workspace & Stage JSON Payloads
      docsDir = customDocumentsDir ?? await getApplicationDocumentsDirectory();

      // Gate 4 Phase 2.2.2 (Objective B1/B2): Inspect existing rollback-failure
      // state BEFORE any workspace creation or attachment/DB mutation.
      final priorInspection = await _inspectPriorRollbackFailure(
        docsDir: docsDir,
        activeUserId: activeUserId,
      );
      if (priorInspection.shouldAbort) {
        return RestoreResult.failure(
          error: RestoreError(
            type: RestoreErrorType.rollbackFailed,
            message: priorInspection.abortReason ??
                'Unresolved rollback failure detected; aborting restore to preserve recovery evidence.',
          ),
          validationResult: validationResult,
        );
      }

      tempWorkspace = Directory(
          p.join(docsDir.path, 'restore_workspace_${const Uuid().v4()}'));
      tempWorkspace.createSync(recursive: true);

      final manifest = validationResult.manifest!;
      final foldersJson =
          archiveInput.getFileString(BackupFormat.foldersDataFileName)!;
      final notesJson =
          archiveInput.getFileString(BackupFormat.notesDataFileName)!;
      final tasksJson =
          archiveInput.getFileString(BackupFormat.tasksDataFileName)!;

      final rawFoldersList = jsonDecode(foldersJson) as List;
      final rawNotesList = jsonDecode(notesJson) as List;
      final rawTasksList = jsonDecode(tasksJson) as List;

      final restoredFolders = rawFoldersList
          .map((e) => BackupSerializer.deserializeFolder(
              Map<String, dynamic>.from(e as Map)))
          .toList();
      final restoredNotes = rawNotesList
          .map((e) => BackupSerializer.deserializeNote(
              Map<String, dynamic>.from(e as Map)))
          .toList();
      final restoredTasks = rawTasksList
          .map((e) => BackupSerializer.deserializeTask(
              Map<String, dynamic>.from(e as Map)))
          .toList();

      final sortedFolders = _topologicalSortFolders(restoredFolders);

      // Gate 4: Create Pre-Restore Safety Snapshot (automatic mode tolerates
      // missing local attachment binaries so valid restores are never blocked).
      final snapshotResult = await _backupEngine.createBackup(
        customDocumentsDir: docsDir,
        customBackupDir: Directory(p.join(docsDir.path, 'backups')),
        mode: BackupMode.automatic,
      );

      if (!snapshotResult.success) {
        _cleanupDirectory(tempWorkspace);
        return RestoreResult.failure(
          error: RestoreError(
            type: RestoreErrorType.safetySnapshotFailed,
            message:
                'Pre-restore safety snapshot creation failed: ${snapshotResult.error}',
          ),
          validationResult: validationResult,
        );
      }
      safetySnapshotPath = snapshotResult.filePath;

      // Stage Original Attachment Files into Rollback Location
      attachmentRollbackWorkspace = Directory(
          p.join(docsDir.path, 'attachments_backup_${const Uuid().v4()}'));
      attachmentRollbackWorkspace.createSync(recursive: true);
      _preserveCurrentAttachments(
          docsDir: docsDir, rollbackDir: attachmentRollbackWorkspace);

      // ── STAGE 2: STAGE NEW ATTACHMENTS (Before SQLite Commit) ───────────
      if (customDocumentsDir == null) {
        AttachmentUriResolver.setResolvedDocumentsDir(docsDir.path);
      }
      final attachmentFiles = archiveInput.entries.keys
          .where((k) =>
              k.startsWith('${BackupFormat.attachmentsDirectory}/') &&
              k.length > BackupFormat.attachmentsDirectory.length + 1)
          .toList();

      try {
        for (final attPath in attachmentFiles) {
          final filename =
              attPath.substring(BackupFormat.attachmentsDirectory.length + 1);
          if (!_isSafeRollbackAttachmentSegment(filename)) {
            throw StateError('Unsafe archive attachment path: $attPath');
          }
          final bytes = archiveInput.getFileBytes(attPath)!;

          final targetCandidates =
              AttachmentUriResolver.isAudioAttachmentPath(filename)
                  ? [
                      File(p.join(docsDir.path, 'audio', filename)),
                    ]
                  : [
                      File(p.join(docsDir.path, filename)),
                      File(p.join(docsDir.path, 'images', filename)),
                    ];

          for (final target in targetCandidates) {
            final normTargetPath = p.normalize(target.path);
            if (!target.existsSync() &&
                stagedNewPathsNormalized.add(normTargetPath)) {
              stagedNewAttachmentFiles.add(target);
            }
            if (!target.parent.existsSync()) {
              target.parent.createSync(recursive: true);
            }
            target.writeAsBytesSync(bytes, flush: true);
          }
        }
      } catch (attError) {
        _cleanupStagedNewAttachments(stagedNewAttachmentFiles);
        _restorePreservedAttachments(
            docsDir: docsDir, rollbackDir: attachmentRollbackWorkspace);
        _cleanupDirectory(tempWorkspace);
        _cleanupDirectory(attachmentRollbackWorkspace);

        return RestoreResult.failure(
          error: RestoreError(
            type: RestoreErrorType.attachmentRestoreFailed,
            message: 'Attachment file staging failed: ${attError.toString()}',
          ),
          validationResult: validationResult,
          safetySnapshotPath: safetySnapshotPath,
        );
      }

      // ── STAGE 3: COMMIT SQLITE TRANSACTION ──────────────────────────────
      // Capture current sync cursor, outbox rows, and existing notification IDs
      // before replacing SQLite data so rollback and OS alarm cleanup are exact.
      try {
        final prefs = await SharedPreferences.getInstance();
        previousSyncCursor = prefs.getString('sync_cursor_$activeUserId');
      } catch (_) {}

      final preRestoreTaskRows = await db.query(
        'tasks',
        columns: ['id', 'notificationId'],
        where: 'userId = ?',
        whereArgs: [activeUserId],
      );
      oldNotificationIdByTaskId = <String, int>{};
      final oldBaseNotificationIds = <int>{};
      final oldAllAssociatedIds = <int>{};
      for (final row in preRestoreTaskRows) {
        final taskId = row['id'] as String?;
        final nid = (row['notificationId'] as num?)?.toInt() ?? 0;
        if (taskId != null && nid > 0) {
          oldNotificationIdByTaskId[taskId] = nid;
          oldBaseNotificationIds.add(nid);
          oldAllAssociatedIds
              .addAll(NotificationIdManager.getAllAssociatedIds(nid));
        }
      }

      final originalOutboxRows = await db.query(
        'sync_outbox',
        where: 'userId = ?',
        whereArgs: [activeUserId],
        orderBy: 'localSequence ASC',
      );
      copiedOutboxRows = originalOutboxRows
          .map((row) => Map<String, dynamic>.from(row))
          .toList();

      final noteIdStore =
          _noteIdStore ?? NoteNotificationIdStore(customDocumentsDir: docsDir);
      final mappedNoteIds =
          await noteIdStore.getAllMappings(userId: activeUserId);
      oldNoteNotificationIds = <int>{...mappedNoteIds.values};
      if (priorInspection.priorNoteNotificationIds.isNotEmpty) {
        oldNoteNotificationIds.addAll(priorInspection.priorNoteNotificationIds);
      }

      journalFile =
          File(recoveryJournalPathForUser(docsDir.path, activeUserId));
      // Union any valid prior recovery-journal alarm IDs so unresolved
      // pre-failure OS alarms are never dropped.
      if (priorInspection.priorBaseNotificationIds.isNotEmpty) {
        oldBaseNotificationIds.addAll(priorInspection.priorBaseNotificationIds);
      }
      if (priorInspection.priorAllAssociatedIds.isNotEmpty) {
        oldAllAssociatedIds.addAll(priorInspection.priorAllAssociatedIds);
      }
      _writeRecoveryJournal(
        journalFile: journalFile,
        userId: activeUserId,
        stage: 'committing',
        oldBaseNotificationIds: oldBaseNotificationIds.toList(),
        oldAllAssociatedIds: oldAllAssociatedIds.toList(),
        oldNoteNotificationIds: oldNoteNotificationIds.toList(),
        safetySnapshotPath: safetySnapshotPath,
      );
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(recoveryPendingFlagKey(activeUserId), true);
      } catch (_) {}

      try {
        await db.transaction((txn) async {
          // Objective C: Re-verify active user identity immediately before
          // mutating SQLite so concurrent account changes cannot commit under
          // a stale session identity.
          if (_sessionManager.activeUserId != activeUserId) {
            throw StateError(
              'Active user session changed during restore ($activeUserId -> ${_sessionManager.activeUserId}); aborting commit.',
            );
          }

          // Scoped purge of active user's existing records and stale pending outbox mutations
          await txn.delete('sync_outbox',
              where: 'userId = ?', whereArgs: [activeUserId]);
          await txn
              .delete('tasks', where: 'userId = ?', whereArgs: [activeUserId]);
          await txn
              .delete('notes', where: 'userId = ?', whereArgs: [activeUserId]);
          await txn.delete('folders',
              where: 'userId = ?', whereArgs: [activeUserId]);

          // Objective A: Verify no restored primary key collides with another
          // user's existing rows before inserting, and enforce ConflictAlgorithm.abort.
          await _assertNoCrossUserCollisions(
            txn: txn,
            activeUserId: activeUserId,
            folderIds: sortedFolders.map((f) => f.id).toList(),
            noteIds: restoredNotes.map((n) => n.id).toList(),
            taskIds: restoredTasks.map((t) => t.id).toList(),
          );

          // Insert Restored Folders (Parent-first)
          for (final folder in sortedFolders) {
            final map = folder.toMap();
            map['userId'] = activeUserId;
            await txn.insert('folders', map,
                conflictAlgorithm: ConflictAlgorithm.abort);
          }

          // Insert Restored Notes
          for (final note in restoredNotes) {
            final map = note.toMap();
            map['userId'] = activeUserId;
            await txn.insert('notes', map,
                conflictAlgorithm: ConflictAlgorithm.abort);
          }

          // Insert Restored Tasks with unique non-zero notification IDs
          // reserving oldBaseNotificationIds so old OS alarms cannot collide.
          await _insertTasksWithUniqueNotificationIds(
            txn,
            activeUserId,
            restoredTasks,
            allocator: _notificationIdAllocator,
            additionalReservedIds: oldBaseNotificationIds,
          );
        });
        dbCommitted = true;
      } catch (dbError) {
        // SQLite automatically rolled back its transaction. Clear journal and rollback attachments.
        _deleteFileQuietly(journalFile);
        try {
          final prefs = await SharedPreferences.getInstance();
          await prefs.remove(recoveryPendingFlagKey(activeUserId));
        } catch (_) {}
        _cleanupStagedNewAttachments(stagedNewAttachmentFiles);
        _restorePreservedAttachments(
            docsDir: docsDir, rollbackDir: attachmentRollbackWorkspace);
        _cleanupDirectory(tempWorkspace);
        _cleanupDirectory(attachmentRollbackWorkspace);

        return RestoreResult.failure(
          error: RestoreError(
            type: RestoreErrorType.databaseRestoreFailed,
            message:
                'SQLite database transaction failed: ${dbError.toString()}',
          ),
          validationResult: validationResult,
          safetySnapshotPath: safetySnapshotPath,
        );
      }

      // Reset Sync Cursor on Commit Success
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove('sync_cursor_$activeUserId');
      } catch (_) {}

      // ── STAGE 4: POST-COMMIT VERIFICATION ───────────────────────────────
      final postFolders = await db
          .query('folders', where: 'userId = ?', whereArgs: [activeUserId]);
      final postNotes = await db
          .query('notes', where: 'userId = ?', whereArgs: [activeUserId]);
      final postTasks = await db
          .query('tasks', where: 'userId = ?', whereArgs: [activeUserId]);

      final integrityFailureReason = await _verifyPostCommitIntegrity(
        db: db,
        docsDir: docsDir,
        manifest: manifest,
        archiveInput: archiveInput,
        attachmentFiles: attachmentFiles,
        postFoldersCount: postFolders.length,
        postNotesCount: postNotes.length,
        postTasksCount: postTasks.length,
        expectedFoldersCount: restoredFolders.length,
        expectedNotesCount: restoredNotes.length,
        expectedTasksCount: restoredTasks.length,
      );

      final forceVerificationFailure =
          _forcePostCommitVerificationFailure?.call() ?? false;
      if (forceVerificationFailure || integrityFailureReason != null) {
        // Verification Failed: Execute explicit non-recursive internal rollback!
        try {
          await _rollbackRestore(
            db: db,
            activeUserId: activeUserId,
            safetySnapshotPath: safetySnapshotPath!,
            docsDir: docsDir,
            rollbackDir: attachmentRollbackWorkspace,
            stagedNewAttachmentFiles: stagedNewAttachmentFiles,
            previousSyncCursor: previousSyncCursor,
            originalOutboxRows: copiedOutboxRows,
            oldNotificationIdByTaskId: oldNotificationIdByTaskId,
            oldNoteNotificationIds: oldNoteNotificationIds.toList(),
            noteReminderReconciler: _noteReminderReconciler,
            rollbackTaskReconcile: _rollbackTaskReconcile,
          );
        } catch (rollbackError) {
          final persisted = await _persistRollbackFailureMarker(
            docsDir: docsDir,
            userId: activeUserId,
            safetySnapshotPath: safetySnapshotPath,
            journalPath: journalFile.path,
            attachmentRollbackWorkspacePath: attachmentRollbackWorkspace.path,
            error: rollbackError,
          );
          _cleanupDirectory(tempWorkspace);
          return RestoreResult.failure(
            error: RestoreError(
              type: RestoreErrorType.rollbackFailed,
              message: persisted
                  ? 'Post-restore verification failed and rollback to safety snapshot failed: $rollbackError'
                  : 'CRITICAL: Post-restore verification failed, rollback failed ($rollbackError), and rollback-failure evidence could not be durably persisted.',
            ),
            validationResult: validationResult,
            safetySnapshotPath: safetySnapshotPath,
          );
        }

        await _clearRecoveryJournalSafely(journalFile, activeUserId);
        _cleanupDirectory(tempWorkspace);
        _cleanupDirectory(attachmentRollbackWorkspace);

        return RestoreResult.failure(
          error: RestoreError(
            type: RestoreErrorType.verificationFailed,
            message: integrityFailureReason ??
                'Post-restore verification count check failed; database and attachments rolled back to safety snapshot',
          ),
          validationResult: validationResult,
          safetySnapshotPath: safetySnapshotPath,
          rolledBack: true,
        );
      }

      // Mark journal committed so post-restore alarm cancellation + TaskEngine
      // reconciliation (or crash recovery on next init) completes cleanup.
      _writeRecoveryJournal(
        journalFile: journalFile,
        userId: activeUserId,
        stage: 'committed',
        oldBaseNotificationIds: oldBaseNotificationIds.toList(),
        oldAllAssociatedIds: oldAllAssociatedIds.toList(),
        oldNoteNotificationIds: oldNoteNotificationIds.toList(),
        safetySnapshotPath: safetySnapshotPath,
      );

      if (!_verifyCommittedJournalOnDisk(
        journalFile: journalFile,
        expectedUserId: activeUserId,
      )) {
        _cleanupDirectory(tempWorkspace);
        return RestoreResult.failure(
          error: const RestoreError(
            type: RestoreErrorType.verificationFailed,
            message:
                'Committed recovery journal could not be verified on disk; preserving rollback evidence.',
          ),
          validationResult: validationResult,
          safetySnapshotPath: safetySnapshotPath,
        );
      }

      final postCommitReconcile = _postCommitReconcile;
      if (postCommitReconcile != null) {
        final reconciled = await postCommitReconcile();
        if (reconciled) {
          await _clearRecoveryJournalSafely(journalFile, activeUserId);
        }
      }

      // Crash-safe rollback-failed marker cleanup (Objective B4):
      // Only after Stage 4 integrity + committed journal verification pass,
      // clear SharedPreferences flag FIRST and disk marker SECOND.
      final cleanupError = await _clearRollbackFailureMarkerSafely(
        docsDir: docsDir,
        userId: activeUserId,
        hadPriorFailure: priorInspection.hadPriorFailure,
      );
      if (cleanupError != null) {
        _cleanupDirectory(tempWorkspace);
        return RestoreResult.failure(
          error: RestoreError(
            type: RestoreErrorType.cleanupFailed,
            message: cleanupError,
          ),
          validationResult: validationResult,
          safetySnapshotPath: safetySnapshotPath,
        );
      }

      // ── STAGE 5: FINALIZE ────────────────────────────────────────────────
      _cleanupDirectory(tempWorkspace);
      _cleanupDirectory(attachmentRollbackWorkspace);

      final lockedNotes = restoredNotes.where((n) => n.isLocked).toList();
      final restoreWarnings = <String>[];
      var unrecoverableLockedCount = 0;
      if (lockedNotes.isNotEmpty) {
        final hasKey = await VaultService.instance.hasMasterKey();
        for (final lockedNote in lockedNotes) {
          final titleOk =
              await VaultService.instance.canDecryptText(lockedNote.title);
          final contentOk =
              await VaultService.instance.canDecryptText(lockedNote.content);
          if (!titleOk || !contentOk) {
            unrecoverableLockedCount++;
          }
        }
        if (unrecoverableLockedCount > 0) {
          restoreWarnings.add(
            '$unrecoverableLockedCount of ${lockedNotes.length} restored vault-locked note(s) '
            'cannot be decrypted without the original Vault master key '
            '(inline images inside encrypted note bodies could not be restored automatically). '
            'Non-vault notes were restored.',
          );
        } else if (!hasKey) {
          restoreWarnings.add(
            '${lockedNotes.length} vault-locked note(s) restored, but no Vault master key was found on this device. '
            'Encrypted vault content requires the original device\'s Vault key.',
          );
        } else {
          restoreWarnings.add(
            '${lockedNotes.length} vault-locked note(s) remain encrypted and unlock with this device\'s Vault key. '
            'Inline images embedded inside encrypted note bodies cannot be verified or packaged during encrypted backup.',
          );
        }
      }

      return RestoreResult.success(
        backupId: manifest.backupId,
        restoredAt: DateTime.now().toUtc(),
        folderCount: restoredFolders.length,
        noteCount: restoredNotes.length,
        taskCount: restoredTasks.length,
        attachmentCount: attachmentFiles.length,
        identityStatus: validationResult.identityStatus,
        validationResult: validationResult,
        safetySnapshotPath: safetySnapshotPath ?? '',
        lockedNoteCount: lockedNotes.length,
        unrecoverableLockedNoteCount: unrecoverableLockedCount,
        warnings: restoreWarnings,
      );
    } catch (e) {
      if (dbCommitted) {
        if (activeDb != null &&
            docsDir != null &&
            attachmentRollbackWorkspace != null &&
            safetySnapshotPath != null) {
          try {
            await _rollbackRestore(
              db: activeDb,
              activeUserId: activeUserId,
              safetySnapshotPath: safetySnapshotPath,
              docsDir: docsDir,
              rollbackDir: attachmentRollbackWorkspace,
              stagedNewAttachmentFiles: stagedNewAttachmentFiles,
              previousSyncCursor: previousSyncCursor,
              originalOutboxRows: copiedOutboxRows,
              oldNotificationIdByTaskId: oldNotificationIdByTaskId,
              oldNoteNotificationIds: oldNoteNotificationIds.toList(),
              noteReminderReconciler: _noteReminderReconciler,
              rollbackTaskReconcile: _rollbackTaskReconcile,
            );
            await _clearRecoveryJournalSafely(journalFile, activeUserId);
            _cleanupDirectory(tempWorkspace);
            _cleanupDirectory(attachmentRollbackWorkspace);
            return RestoreResult.failure(
              error: RestoreError(
                type: RestoreErrorType.databaseRestoreFailed,
                message:
                    'Post-commit restore error rolled back to safety snapshot: ${e.toString()}',
              ),
              safetySnapshotPath: safetySnapshotPath,
              rolledBack: true,
            );
          } catch (rollbackError) {
            final persisted = await _persistRollbackFailureMarker(
              docsDir: docsDir,
              userId: activeUserId,
              safetySnapshotPath: safetySnapshotPath,
              journalPath: journalFile?.path,
              attachmentRollbackWorkspacePath:
                  attachmentRollbackWorkspace.path,
              error: rollbackError,
            );
            _cleanupDirectory(tempWorkspace);
            return RestoreResult.failure(
              error: RestoreError(
                type: RestoreErrorType.rollbackFailed,
                message: persisted
                    ? 'Post-commit restore failed and rollback to safety snapshot failed: $rollbackError'
                    : 'CRITICAL: Post-commit restore failed, rollback failed ($rollbackError), and rollback-failure evidence could not be durably persisted.',
              ),
              safetySnapshotPath: safetySnapshotPath,
            );
          }
        }
        var persisted = false;
        if (docsDir != null) {
          persisted = await _persistRollbackFailureMarker(
            docsDir: docsDir,
            userId: activeUserId,
            safetySnapshotPath: safetySnapshotPath,
            journalPath: journalFile?.path,
            attachmentRollbackWorkspacePath: attachmentRollbackWorkspace?.path,
            error: e,
          );
        }
        _cleanupDirectory(tempWorkspace);
        return RestoreResult.failure(
          error: RestoreError(
            type: RestoreErrorType.rollbackFailed,
            message: persisted
                ? 'Post-commit restore error: ${e.toString()}'
                : 'CRITICAL: Post-commit restore error (${e.toString()}) and rollback-failure evidence could not be durably persisted.',
          ),
          safetySnapshotPath: safetySnapshotPath,
        );
      }

      if (docsDir != null) {
        _cleanupStagedNewAttachments(stagedNewAttachmentFiles);
      }
      if (attachmentRollbackWorkspace != null && docsDir != null) {
        _restorePreservedAttachments(
            docsDir: docsDir,
            rollbackDir: attachmentRollbackWorkspace);
      }
      _cleanupDirectory(tempWorkspace);
      _cleanupDirectory(attachmentRollbackWorkspace);

      return RestoreResult.failure(
        error: RestoreError(
          type: RestoreErrorType.databaseRestoreFailed,
          message: 'RestoreEngine execution error: ${e.toString()}',
        ),
        safetySnapshotPath: safetySnapshotPath,
      );
    }
  }

  /// Internal explicit non-recursive rollback helper. Re-establishes pre-restore safety snapshot state.
  static Future<void> _rollbackRestore({
    required Database db,
    required String activeUserId,
    required String safetySnapshotPath,
    required Directory docsDir,
    required Directory rollbackDir,
    List<File> stagedNewAttachmentFiles = const [],
    required String? previousSyncCursor,
    List<Map<String, dynamic>> originalOutboxRows = const [],
    Map<String, int> oldNotificationIdByTaskId = const {},
    List<int> oldNoteNotificationIds = const [],
    NoteReminderReconciler? noteReminderReconciler,
    Future<bool> Function()? rollbackTaskReconcile,
  }) async {
    // 1. Validate safety snapshot, JSON payloads, and rollback workspace
    // BEFORE modifying or reverting any attachment files on disk.
    if (!rollbackDir.existsSync()) {
      throw StateError(
        'Attachment rollback workspace does not exist at ${rollbackDir.path}',
      );
    }
    final snapshotFile = File(safetySnapshotPath);
    if (!snapshotFile.existsSync()) {
      throw StateError(
        'Pre-restore safety snapshot does not exist at $safetySnapshotPath',
      );
    }

    final zipBytes = snapshotFile.readAsBytesSync();
    final input = BackupArchiveInput.fromZipBytes(zipBytes);

    final fJson = input.getFileString(BackupFormat.foldersDataFileName);
    final nJson = input.getFileString(BackupFormat.notesDataFileName);
    final tJson = input.getFileString(BackupFormat.tasksDataFileName);
    if (fJson == null || nJson == null || tJson == null) {
      throw StateError(
        'Pre-restore safety snapshot is missing required data entries',
      );
    }

    final manifestJson = input.getFileString(BackupFormat.manifestFileName);
    if (manifestJson != null) {
      final snapManifest = jsonDecode(manifestJson) as Map<String, dynamic>;
      final checksums = snapManifest['checksums'] as Map?;
      final useLegacy = snapManifest['hashAlgorithm'] == null;
      if (checksums != null) {
        for (final entryName in [
          BackupFormat.foldersDataFileName,
          BackupFormat.notesDataFileName,
          BackupFormat.tasksDataFileName,
        ]) {
          final expectedDigest = checksums[entryName] as String?;
          final entryBytes = input.getFileBytes(entryName);
          if (expectedDigest != null && entryBytes != null) {
            final actualDigest = BackupIntegrity.hashBytesForAlgorithm(
              entryBytes,
              useLegacyPreP04: useLegacy,
            );
            if (actualDigest != expectedDigest) {
              throw StateError(
                'Pre-restore safety snapshot checksum mismatch for $entryName',
              );
            }
          }
        }
      }
    }

    final snapFolders = (jsonDecode(fJson) as List)
        .map((e) => BackupSerializer.deserializeFolder(
            Map<String, dynamic>.from(e as Map)))
        .toList();
    final snapNotes = (jsonDecode(nJson) as List)
        .map((e) => BackupSerializer.deserializeNote(
            Map<String, dynamic>.from(e as Map)))
        .toList();
    final snapTasks = (jsonDecode(tJson) as List)
        .map((e) => BackupSerializer.deserializeTask(
            Map<String, dynamic>.from(e as Map)))
        .toList();

    final sortedFolders = _topologicalSortFolders(snapFolders);

    // 2. Remove newly staged Stage 2 attachment files and restore prior files
    _cleanupStagedNewAttachments(stagedNewAttachmentFiles, throwOnError: true);
    _restorePreservedAttachments(
      docsDir: docsDir,
      rollbackDir: rollbackDir,
      throwOnError: true,
    );

    await db.transaction((txn) async {
      await txn.delete('sync_outbox',
          where: 'userId = ?', whereArgs: [activeUserId]);
      await txn
          .delete('tasks', where: 'userId = ?', whereArgs: [activeUserId]);
      await txn
          .delete('notes', where: 'userId = ?', whereArgs: [activeUserId]);
      await txn.delete('folders',
          where: 'userId = ?', whereArgs: [activeUserId]);

      await _assertNoCrossUserCollisions(
        txn: txn,
        activeUserId: activeUserId,
        folderIds: sortedFolders.map((f) => f.id).toList(),
        noteIds: snapNotes.map((n) => n.id).toList(),
        taskIds: snapTasks.map((t) => t.id).toList(),
        outboxRows: originalOutboxRows,
      );

      for (final f in sortedFolders) {
        final map = f.toMap();
        map['userId'] = activeUserId;
        await txn.insert('folders', map,
            conflictAlgorithm: ConflictAlgorithm.abort);
      }
      for (final n in snapNotes) {
        final map = n.toMap();
        map['userId'] = activeUserId;
        await txn.insert('notes', map,
            conflictAlgorithm: ConflictAlgorithm.abort);
      }

      final restoredSnapTasks = <TaskItem>[];
      final existingRows = await txn.query(
        'tasks',
        columns: ['notificationId'],
        where: 'notificationId > 0',
      );
      final usedIds = <int>{
        for (final row in existingRows) (row['notificationId'] as num).toInt(),
      };
      for (final t in snapTasks) {
        final originalNid = oldNotificationIdByTaskId[t.id] ?? 0;
        if (originalNid > 0 &&
            originalNid <= NotificationIdManager.maxBaseId &&
            !usedIds.contains(originalNid)) {
          usedIds.add(originalNid);
          final map = t.toMap();
          map['userId'] = activeUserId;
          map['notificationId'] = originalNid;
          await txn.insert('tasks', map,
              conflictAlgorithm: ConflictAlgorithm.abort);
        } else {
          restoredSnapTasks.add(t);
        }
      }
      if (restoredSnapTasks.isNotEmpty) {
        await _insertTasksWithUniqueNotificationIds(
          txn,
          activeUserId,
          restoredSnapTasks,
          additionalReservedIds: usedIds,
        );
      }

      for (final outboxRow in originalOutboxRows) {
        final rowCopy = Map<String, dynamic>.from(outboxRow);
        rowCopy['userId'] = activeUserId;
        await txn.insert(
          'sync_outbox',
          rowCopy,
          conflictAlgorithm: ConflictAlgorithm.abort,
        );
      }
    });

    // 3. Restore Previous Sync Cursor
    try {
      final prefs = await SharedPreferences.getInstance();
      if (previousSyncCursor != null) {
        await prefs.setString('sync_cursor_$activeUserId', previousSyncCursor);
      } else {
        await prefs.remove('sync_cursor_$activeUserId');
      }
    } catch (_) {}

    // 4. Reconcile note reminders against the rolled-back original DB state
    final effectiveNoteReconciler = noteReminderReconciler ??
        (Platform.isAndroid
            ? NoteReminderReconciler(
                noteIdStore:
                    NoteNotificationIdStore(customDocumentsDir: docsDir),
              )
            : null);
    if (effectiveNoteReconciler != null) {
      final noteRollbackOk =
          await effectiveNoteReconciler.reconcileForActiveUser(
        additionalCancelIds: oldNoteNotificationIds,
      );
      if (!noteRollbackOk) {
        throw StateError('Rollback note reminder reconciliation failed.');
      }
    }
    if (rollbackTaskReconcile != null) {
      final taskRollbackOk = await rollbackTaskReconcile();
      if (!taskRollbackOk) {
        throw StateError('Rollback task reminder reconciliation failed.');
      }
    }
  }

  /// Clears SharedPreferences pending flag FIRST, then deletes recovery journal
  /// files only if preference removal succeeded.
  static Future<void> _clearRecoveryJournalSafely(
    File? journalFile,
    String userId,
  ) async {
    if (userId.isNotEmpty) {
      try {
        final prefs = await SharedPreferences.getInstance();
        final removed = await prefs.remove(recoveryPendingFlagKey(userId));
        if (!removed) return;
      } catch (_) {
        return;
      }
    }
    if (journalFile != null) {
      _deleteFileQuietly(journalFile);
      _deleteFileQuietly(File('${journalFile.path}.bak'));
      _deleteFileQuietly(File('${journalFile.path}.tmp'));
    }
  }

  static void _cleanupStagedNewAttachments(
    List<File> newlyStagedFiles, {
    bool throwOnError = false,
  }) {
    for (final file in newlyStagedFiles) {
      try {
        if (file.existsSync()) {
          file.deleteSync();
        }
      } catch (e) {
        if (throwOnError) rethrow;
      }
    }
  }

  @visibleForTesting
  static void preserveCurrentAttachmentsForTest({
    required Directory docsDir,
    required Directory rollbackDir,
  }) =>
      _preserveCurrentAttachments(docsDir: docsDir, rollbackDir: rollbackDir);

  @visibleForTesting
  static void restorePreservedAttachmentsForTest({
    required Directory docsDir,
    required Directory rollbackDir,
    bool throwOnError = false,
  }) =>
      _restorePreservedAttachments(
        docsDir: docsDir,
        rollbackDir: rollbackDir,
        throwOnError: throwOnError,
      );

  static bool _isSafeRollbackAttachmentSegment(String filename) {
    if (filename.isEmpty ||
        filename == '.' ||
        filename == '..' ||
        filename.contains('/') ||
        filename.contains('\\') ||
        p.isAbsolute(filename)) {
      return false;
    }
    return true;
  }

  static void _preserveCurrentAttachments({
    required Directory docsDir,
    required Directory rollbackDir,
  }) {
    final attachmentsRoot = Directory(p.join(rollbackDir.path, 'attachments'));
    final rootBucket = Directory(p.join(attachmentsRoot.path, 'root'));
    final imagesBucket = Directory(p.join(attachmentsRoot.path, 'images'));
    final audioBucket = Directory(p.join(attachmentsRoot.path, 'audio'));
    final manifestEntries = <String, String>{};

    if (docsDir.existsSync()) {
      final rootFiles = docsDir.listSync().whereType<File>().where(
          (f) => p.extension(f.path).isNotEmpty && !f.path.endsWith('.db'));
      for (final file in rootFiles) {
        final filename = p.basename(file.path);
        if (!_isSafeRollbackAttachmentSegment(filename)) continue;
        try {
          if (!rootBucket.existsSync()) {
            rootBucket.createSync(recursive: true);
          }
          final bytes = file.readAsBytesSync();
          final dest = File(p.join(rootBucket.path, filename));
          dest.writeAsBytesSync(bytes, flush: true);
          manifestEntries['root/$filename'] =
              BackupIntegrity.sha256Bytes(bytes);
        } catch (_) {}
      }

      final imagesDir = Directory(p.join(docsDir.path, 'images'));
      if (imagesDir.existsSync()) {
        for (final file in imagesDir.listSync().whereType<File>()) {
          final filename = p.basename(file.path);
          if (!_isSafeRollbackAttachmentSegment(filename)) continue;
          try {
            if (!imagesBucket.existsSync()) {
              imagesBucket.createSync(recursive: true);
            }
            final bytes = file.readAsBytesSync();
            final dest = File(p.join(imagesBucket.path, filename));
            dest.writeAsBytesSync(bytes, flush: true);
            manifestEntries['images/$filename'] =
                BackupIntegrity.sha256Bytes(bytes);
          } catch (_) {}
        }
      }

      final audioDir = Directory(p.join(docsDir.path, 'audio'));
      if (audioDir.existsSync()) {
        for (final file in audioDir.listSync().whereType<File>()) {
          final filename = p.basename(file.path);
          if (!_isSafeRollbackAttachmentSegment(filename)) continue;
          try {
            if (!audioBucket.existsSync()) {
              audioBucket.createSync(recursive: true);
            }
            final bytes = file.readAsBytesSync();
            final dest = File(p.join(audioBucket.path, filename));
            dest.writeAsBytesSync(bytes, flush: true);
            manifestEntries['audio/$filename'] =
                BackupIntegrity.sha256Bytes(bytes);
          } catch (_) {}
        }
      }
    }

    try {
      final manifestFile =
          File(p.join(rollbackDir.path, 'attachments_manifest.json'));
      manifestFile.writeAsStringSync(jsonEncode(manifestEntries), flush: true);
    } catch (_) {}
  }

  static void _restorePreservedAttachments({
    required Directory docsDir,
    required Directory rollbackDir,
    bool throwOnError = false,
  }) {
    if (!rollbackDir.existsSync()) return;

    final manifestFile =
        File(p.join(rollbackDir.path, 'attachments_manifest.json'));
    final attachmentsRoot = Directory(p.join(rollbackDir.path, 'attachments'));

    Map<String, String> manifest = {};
    if (manifestFile.existsSync()) {
      try {
        final decoded = jsonDecode(manifestFile.readAsStringSync());
        if (decoded is Map<String, dynamic>) {
          manifest = decoded.map((k, v) => MapEntry(k, v.toString()));
        } else {
          throw const FormatException('Invalid attachment rollback manifest');
        }
      } catch (e) {
        if (throwOnError) rethrow;
        return;
      }
    }

    // Validate all manifest entries and restore each file strictly to its original bucket.
    for (final entry in manifest.entries) {
      try {
        final relPath = entry.key;
        final expectedSha = entry.value;
        final parts = relPath.split('/');
        if (parts.length != 2) {
          throw StateError('Unsafe attachment rollback path: $relPath');
        }
        final bucket = parts[0];
        final filename = parts[1];
        if ((bucket != 'root' && bucket != 'images' && bucket != 'audio') ||
            !_isSafeRollbackAttachmentSegment(filename)) {
          throw StateError('Unsafe attachment rollback path: $relPath');
        }

        final sourceFile =
            File(p.join(attachmentsRoot.path, bucket, filename));
        if (!sourceFile.existsSync()) {
          throw FileSystemException(
              'Missing preserved rollback attachment', sourceFile.path);
        }
        final sourceBytes = sourceFile.readAsBytesSync();
        final actualSourceSha = BackupIntegrity.sha256Bytes(sourceBytes);
        if (actualSourceSha != expectedSha) {
          throw StateError(
              'Corrupted rollback attachment checksum for $relPath');
        }

        final targetFile = bucket == 'images'
            ? File(p.join(docsDir.path, 'images', filename))
            : bucket == 'audio'
                ? File(p.join(docsDir.path, 'audio', filename))
                : File(p.join(docsDir.path, filename));
        if (!targetFile.parent.existsSync()) {
          targetFile.parent.createSync(recursive: true);
        }
        targetFile.writeAsBytesSync(sourceBytes, flush: true);

        if (!targetFile.existsSync()) {
          throw FileSystemException(
              'Restored attachment missing after write', targetFile.path);
        }
        final restoredSha =
            BackupIntegrity.sha256Bytes(targetFile.readAsBytesSync());
        if (restoredSha != expectedSha) {
          throw StateError(
              'Restored attachment checksum mismatch for $relPath');
        }
      } catch (e) {
        if (throwOnError) rethrow;
      }
    }
  }

  static List<Folder> _topologicalSortFolders(List<Folder> folders) {
    final result = <Folder>[];
    final addedIds = <String>{};
    final map = {for (final f in folders) f.id: f};

    void visit(Folder f) {
      if (addedIds.contains(f.id)) return;
      final parentId = f.parentId;
      if (parentId != null &&
          parentId.isNotEmpty &&
          map.containsKey(parentId)) {
        visit(map[parentId]!);
      }
      addedIds.add(f.id);
      result.add(f);
    }

    for (final f in folders) {
      visit(f);
    }
    return result;
  }

  static int _defaultNotificationIdAllocator(Set<int> usedIds) {
    final random = Random();
    for (int attempt = 0; attempt < 10000; attempt++) {
      final candidate = random.nextInt(NotificationIdManager.maxBaseId) + 1;
      if (!usedIds.contains(candidate)) {
        return candidate;
      }
    }
    throw StateError(
      'Unable to allocate a unique notification ID in [1, ${NotificationIdManager.maxBaseId}].',
    );
  }

  static Future<void> _insertTasksWithUniqueNotificationIds(
    Transaction txn,
    String activeUserId,
    List<TaskItem> tasks, {
    int Function(Set<int> usedIds)? allocator,
    Set<int> additionalReservedIds = const {},
  }) async {
    if (tasks.isEmpty) return;

    final existingRows = await txn.query(
      'tasks',
      columns: ['notificationId'],
      where: 'notificationId > 0',
    );
    final usedIds = <int>{
      for (final row in existingRows) (row['notificationId'] as num).toInt(),
      ...additionalReservedIds.where((id) => id > 0),
    };
    final resolveId = allocator ?? _defaultNotificationIdAllocator;

    for (final task in tasks) {
      final allocatedId = resolveId(usedIds);
      if (allocatedId < 1 ||
          allocatedId > NotificationIdManager.maxBaseId ||
          usedIds.contains(allocatedId)) {
        throw StateError(
          'Invalid or duplicate allocated notification ID: $allocatedId',
        );
      }
      usedIds.add(allocatedId);

      final map = task.toMap();
      map['userId'] = activeUserId;
      map['notificationId'] = allocatedId;
      await txn.insert(
        'tasks',
        map,
        conflictAlgorithm: ConflictAlgorithm.abort,
      );
    }
  }

  static Future<void> _assertNoCrossUserCollisions({
    required Transaction txn,
    required String activeUserId,
    required List<String> folderIds,
    required List<String> noteIds,
    required List<String> taskIds,
    List<Map<String, dynamic>> outboxRows = const [],
  }) async {
    Future<void> checkIds(String table, String column, List<String> ids) async {
      if (ids.isEmpty) return;
      const chunkSize = 200;
      for (var i = 0; i < ids.length; i += chunkSize) {
        final chunk = ids.sublist(i, min(i + chunkSize, ids.length));
        final placeholders = List.filled(chunk.length, '?').join(', ');
        final conflicts = await txn.query(
          table,
          columns: [column, 'userId'],
          where: '$column IN ($placeholders) AND userId != ?',
          whereArgs: [...chunk, activeUserId],
          limit: 1,
        );
        if (conflicts.isNotEmpty) {
          final conflictId = conflicts.first[column];
          throw StateError(
            'Cross-user primary-key collision in $table ($column=$conflictId); aborting restore to protect existing account data.',
          );
        }
      }
    }

    await checkIds('folders', 'id', folderIds);
    await checkIds('notes', 'id', noteIds);
    await checkIds('tasks', 'id', taskIds);

    if (outboxRows.isNotEmpty) {
      final outboxIds = outboxRows
          .map((r) => r['id']?.toString())
          .whereType<String>()
          .where((s) => s.isNotEmpty)
          .toList();
      final outboxOpIds = outboxRows
          .map((r) => r['operationId']?.toString())
          .whereType<String>()
          .where((s) => s.isNotEmpty)
          .toList();
      await checkIds('sync_outbox', 'id', outboxIds);
      await checkIds('sync_outbox', 'operationId', outboxOpIds);
    }
  }

  static void _writeFileAtomically(File targetFile, String payload) {
    if (!targetFile.parent.existsSync()) {
      targetFile.parent.createSync(recursive: true);
    }
    final tmpFile = File('${targetFile.path}.tmp');
    tmpFile.writeAsStringSync(payload, flush: true);

    try {
      tmpFile.renameSync(targetFile.path);
    } on FileSystemException {
      if (!Platform.isWindows || !targetFile.existsSync()) {
        rethrow;
      }
      final bakFile = File('${targetFile.path}.bak');
      if (bakFile.existsSync()) {
        bakFile.deleteSync();
      }
      targetFile.renameSync(bakFile.path);
      try {
        tmpFile.renameSync(targetFile.path);
      } catch (_) {
        if (!targetFile.existsSync() && bakFile.existsSync()) {
          try {
            bakFile.renameSync(targetFile.path);
          } catch (_) {}
        }
        rethrow;
      }
      _deleteFileQuietly(bakFile);
    }
  }

  static void _writeRecoveryJournal({
    required File journalFile,
    required String userId,
    required String stage,
    required List<int> oldBaseNotificationIds,
    required List<int> oldAllAssociatedIds,
    List<int> oldNoteNotificationIds = const [],
    String? safetySnapshotPath,
  }) {
    final payload = jsonEncode({
      'version': 1,
      'userId': userId,
      'stage': stage,
      'oldBaseNotificationIds': oldBaseNotificationIds,
      'oldAllAssociatedIds': oldAllAssociatedIds,
      'oldNoteNotificationIds': oldNoteNotificationIds,
      'safetySnapshotPath': safetySnapshotPath,
      'createdAt': DateTime.now().toUtc().toIso8601String(),
    });
    _writeFileAtomically(journalFile, payload);
  }

  static Future<bool> _persistRollbackFailureMarker({
    required Directory docsDir,
    required String userId,
    String? safetySnapshotPath,
    String? journalPath,
    String? attachmentRollbackWorkspacePath,
    required Object error,
  }) async {
    bool diskPersisted = false;
    bool prefsPersisted = false;
    try {
      final markerFile = File(rollbackFailedMarkerPathForUser(docsDir.path, userId));
      final payload = jsonEncode({
        'version': 1,
        'userId': userId,
        'safetySnapshotPath': safetySnapshotPath,
        'journalPath': journalPath,
        'attachmentRollbackWorkspacePath': attachmentRollbackWorkspacePath,
        'error': error.toString(),
        'failedAt': DateTime.now().toUtc().toIso8601String(),
      });
      _writeFileAtomically(markerFile, payload);
      diskPersisted = markerFile.existsSync();
    } catch (_) {
      diskPersisted = false;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      prefsPersisted = await prefs.setBool(rollbackFailedFlagKey(userId), true);
    } catch (_) {
      prefsPersisted = false;
    }
    return diskPersisted && prefsPersisted;
  }

  static Future<_PriorRollbackInspection> _inspectPriorRollbackFailure({
    required Directory docsDir,
    required String activeUserId,
  }) async {
    bool prefsFailed = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      prefsFailed = prefs.getBool(rollbackFailedFlagKey(activeUserId)) == true;
    } catch (_) {
      return const _PriorRollbackInspection(
        hadPriorFailure: true,
        shouldAbort: true,
        abortReason:
            'Could not verify prior rollback-failure preference state; aborting restore safely.',
      );
    }

    final markerFile =
        File(rollbackFailedMarkerPathForUser(docsDir.path, activeUserId));
    final bakFile = File('${markerFile.path}.bak');
    File? effectiveMarker;
    if (markerFile.existsSync()) {
      effectiveMarker = markerFile;
    } else if (bakFile.existsSync()) {
      effectiveMarker = bakFile;
    }

    if (prefsFailed && effectiveMarker == null) {
      return const _PriorRollbackInspection(
        hadPriorFailure: true,
        shouldAbort: true,
        abortReason:
            'Rollback-failure preference flag is set but the rollback marker file is missing; aborting restore to preserve evidence.',
      );
    }

    final priorBaseIds = <int>{};
    final priorAllIds = <int>{};

    if (effectiveMarker != null) {
      Map<String, dynamic> decoded;
      try {
        final raw = jsonDecode(effectiveMarker.readAsStringSync());
        if (raw is! Map<String, dynamic>) {
          throw const FormatException('Marker is not a JSON object');
        }
        decoded = raw;
      } catch (e) {
        return _PriorRollbackInspection(
          hadPriorFailure: true,
          shouldAbort: true,
          abortReason:
              'Malformed rollback-failure marker on disk ($e); aborting restore to preserve evidence.',
        );
      }

      if (decoded['version'] != 1 || decoded['userId'] != activeUserId) {
        return const _PriorRollbackInspection(
          hadPriorFailure: true,
          shouldAbort: true,
          abortReason:
              'Rollback-failure marker version or user mismatch; aborting restore to preserve evidence.',
        );
      }

      final snapPath = decoded['safetySnapshotPath'] as String?;
      if (snapPath != null && snapPath.isNotEmpty) {
        final snapFile = File(snapPath);
        if (!snapFile.existsSync()) {
          return const _PriorRollbackInspection(
            hadPriorFailure: true,
            shouldAbort: true,
            abortReason:
                'Rollback-failure safety snapshot is missing; aborting restore to preserve recovery evidence.',
          );
        }
        try {
          final snapInput =
              BackupArchiveInput.fromZipBytes(snapFile.readAsBytesSync());
          if (snapInput.getFileString(BackupFormat.foldersDataFileName) ==
                  null ||
              snapInput.getFileString(BackupFormat.notesDataFileName) == null ||
              snapInput.getFileString(BackupFormat.tasksDataFileName) == null) {
            return const _PriorRollbackInspection(
              hadPriorFailure: true,
              shouldAbort: true,
              abortReason:
                  'Rollback-failure safety snapshot is missing required entries; aborting restore.',
            );
          }
        } catch (e) {
          return _PriorRollbackInspection(
            hadPriorFailure: true,
            shouldAbort: true,
            abortReason:
                'Rollback-failure safety snapshot is corrupt ($e); aborting restore.',
          );
        }
      }

      final rollbackWsPath =
          decoded['attachmentRollbackWorkspacePath'] as String?;
      if (rollbackWsPath != null &&
          rollbackWsPath.isNotEmpty &&
          !Directory(rollbackWsPath).existsSync()) {
        return const _PriorRollbackInspection(
          hadPriorFailure: true,
          shouldAbort: true,
          abortReason:
              'Rollback-failure attachment workspace is missing; aborting restore to preserve evidence.',
        );
      }

      final priorJournalPath = decoded['journalPath'] as String? ??
          recoveryJournalPathForUser(docsDir.path, activeUserId);
      final priorJournalFile = File(priorJournalPath);
      final priorJournalBak = File('$priorJournalPath.bak');
      final effectiveJournal = priorJournalFile.existsSync()
          ? priorJournalFile
          : (priorJournalBak.existsSync() ? priorJournalBak : null);
      final priorNoteIds = <int>{};
      if (effectiveJournal != null) {
        try {
          final jRaw = jsonDecode(effectiveJournal.readAsStringSync());
          if (jRaw is Map<String, dynamic> &&
              jRaw['version'] == 1 &&
              jRaw['userId'] == activeUserId) {
            final baseList =
                (jRaw['oldBaseNotificationIds'] as List?) ?? const [];
            final allList =
                (jRaw['oldAllAssociatedIds'] as List?) ?? const [];
            final noteList =
                (jRaw['oldNoteNotificationIds'] as List?) ?? const [];
            for (final id in baseList) {
              if (id is int && id > 0) priorBaseIds.add(id);
            }
            for (final id in allList) {
              if (id is int && id > 0) priorAllIds.add(id);
            }
            for (final id in noteList) {
              if (id is int && id > 0) priorNoteIds.add(id);
            }
          }
        } catch (_) {}
      }

      return _PriorRollbackInspection(
        hadPriorFailure: true,
        shouldAbort: false,
        priorBaseNotificationIds: priorBaseIds,
        priorAllAssociatedIds: priorAllIds,
        priorNoteNotificationIds: priorNoteIds,
      );
    }

    return const _PriorRollbackInspection(
      hadPriorFailure: false,
      shouldAbort: false,
    );
  }

  static Future<String?> _verifyPostCommitIntegrity({
    required Database db,
    required Directory docsDir,
    required dynamic manifest,
    required BackupArchiveInput archiveInput,
    required List<String> attachmentFiles,
    required int postFoldersCount,
    required int postNotesCount,
    required int postTasksCount,
    required int expectedFoldersCount,
    required int expectedNotesCount,
    required int expectedTasksCount,
  }) async {
    if (postFoldersCount != expectedFoldersCount ||
        postNotesCount != expectedNotesCount ||
        postTasksCount != expectedTasksCount) {
      return 'Post-restore verification count check failed; database and attachments rolled back to safety snapshot';
    }

    try {
      final quickCheck = await db.rawQuery('PRAGMA quick_check');
      final ok = quickCheck.length == 1 &&
          quickCheck.first.values.any((v) => v?.toString().toLowerCase() == 'ok');
      if (!ok) {
        return 'SQLite PRAGMA quick_check failed after restore commit.';
      }
    } catch (e) {
      return 'SQLite PRAGMA quick_check threw an error: $e';
    }

    try {
      final tables = await db.rawQuery(
          "SELECT name FROM sqlite_master WHERE type = 'table'");
      final tableNames =
          tables.map((r) => r['name']?.toString()).whereType<String>().toSet();
      const requiredTables = [
        'folders',
        'notes',
        'tasks',
        'sync_outbox',
        'user_profiles',
        'users',
        'user_identities',
      ];
      for (final tbl in requiredTables) {
        if (!tableNames.contains(tbl)) {
          return 'Required SQLite table "$tbl" missing after restore commit.';
        }
      }
    } catch (e) {
      return 'SQLite table verification failed: $e';
    }

    final checksums = (manifest.checksums as Map<String, String>?) ?? const {};
    final useLegacy = manifest.isLegacyHashFormat == true;
    for (final attPath in attachmentFiles) {
      final filename =
          attPath.substring(BackupFormat.attachmentsDirectory.length + 1);
      final expectedDigest = checksums[attPath];
      final candidates = AttachmentUriResolver.isAudioAttachmentPath(filename)
          ? [File(p.join(docsDir.path, 'audio', filename))]
          : [
              File(p.join(docsDir.path, filename)),
              File(p.join(docsDir.path, 'images', filename)),
            ];
      for (final candidate in candidates) {
        if (!candidate.existsSync()) {
          return 'Restored attachment file missing on disk: ${candidate.path}';
        }
        if (expectedDigest != null) {
          final actualDigest = BackupIntegrity.hashBytesForAlgorithm(
            candidate.readAsBytesSync(),
            useLegacyPreP04: useLegacy,
          );
          if (actualDigest != expectedDigest) {
            return 'Restored attachment checksum mismatch on disk: ${candidate.path}';
          }
        }
      }
    }

    return null;
  }

  static bool _verifyCommittedJournalOnDisk({
    required File journalFile,
    required String expectedUserId,
  }) {
    try {
      if (!journalFile.existsSync()) return false;
      final decoded = jsonDecode(journalFile.readAsStringSync());
      return decoded is Map<String, dynamic> &&
          decoded['version'] == 1 &&
          decoded['userId'] == expectedUserId &&
          decoded['stage'] == 'committed';
    } catch (_) {
      return false;
    }
  }

  static Future<String?> _clearRollbackFailureMarkerSafely({
    required Directory docsDir,
    required String userId,
    required bool hadPriorFailure,
  }) async {
    final markerFile =
        File(rollbackFailedMarkerPathForUser(docsDir.path, userId));
    final bakFile = File('${markerFile.path}.bak');
    final tmpFile = File('${markerFile.path}.tmp');
    final hasAnyDiskMarker =
        markerFile.existsSync() || bakFile.existsSync() || tmpFile.existsSync();

    // 1. Clear SharedPreferences flag FIRST so disk evidence is never deleted
    // before the preference flag is confirmed cleared.
    try {
      final prefs = await SharedPreferences.getInstance();
      final removed = await prefs.remove(rollbackFailedFlagKey(userId));
      await prefs.reload();
      if (!removed && prefs.getBool(rollbackFailedFlagKey(userId)) == true) {
        return 'Failed to clear rollback-failure preference flag; preserving disk marker.';
      }
      if (prefs.getBool(rollbackFailedFlagKey(userId)) == true) {
        return 'Rollback-failure preference flag remained set after removal; preserving disk marker.';
      }
    } catch (e) {
      if (hadPriorFailure || hasAnyDiskMarker) {
        return 'Could not clear rollback-failure preference flag ($e); preserving disk marker.';
      }
      return null;
    }

    // 2. Delete disk marker + siblings SECOND.
    try {
      for (final f in [markerFile, bakFile, tmpFile]) {
        if (f.existsSync()) {
          f.deleteSync();
        }
      }
      if (markerFile.existsSync() || bakFile.existsSync()) {
        return 'Rollback-failure disk marker could not be removed after preference cleanup.';
      }
    } catch (e) {
      return 'Failed to delete rollback-failure disk marker: $e';
    }

    return null;
  }

  static void _deleteFileQuietly(File file) {
    try {
      if (file.existsSync()) {
        file.deleteSync();
      }
    } catch (_) {}
  }

  static void _cleanupDirectory(Directory? dir) {
    if (dir != null && dir.existsSync()) {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    }
  }
}

class _PriorRollbackInspection {
  final bool hadPriorFailure;
  final bool shouldAbort;
  final String? abortReason;
  final Set<int> priorBaseNotificationIds;
  final Set<int> priorAllAssociatedIds;
  final Set<int> priorNoteNotificationIds;

  const _PriorRollbackInspection({
    required this.hadPriorFailure,
    required this.shouldAbort,
    this.abortReason,
    this.priorBaseNotificationIds = const {},
    this.priorAllAssociatedIds = const {},
    this.priorNoteNotificationIds = const {},
  });
}
