import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';

import '../models/note.dart';
import '../models/notification_payload.dart';
import '../models/notification_type.dart';
import '../repositories/notes_repository.dart';
import 'android_reminder_scheduler.dart';
import 'backup/backup_operation_lock.dart';
import 'note_notification_id_store.dart';
import 'session_manager.dart';

/// Outcome status for [NoteReminderReconciler.reconcileWithOutcome].
enum NoteReconcileStatus {
  reconciled,
  permissionDenied,
  blockedByLock,
  missingSession,
  failed,
}

/// Serialized, UI-independent reconciler for note-level OS reminders.
///
/// Coordinates with [AndroidReminderScheduler], [NoteNotificationIdStore],
/// [NotesRepository], and [BackupOperationLock] to keep OS note alarms
/// synchronized with SQLite across restores, rollbacks, crash recovery,
/// and account switches.
class NoteReminderReconciler {
  final NotesRepository _notesRepository;
  final AndroidReminderScheduler _scheduler;
  final NoteNotificationIdStore _noteIdStore;
  final SessionManager _sessionManager;
  final BackupOperationLock _backupLock;

  Future<void> _serialQueue = Future<void>.value();
  NoteReconcileStatus _lastStatus = NoteReconcileStatus.reconciled;

  NoteReconcileStatus get lastStatus => _lastStatus;

  NoteReminderReconciler({
    NotesRepository? notesRepository,
    AndroidReminderScheduler? scheduler,
    NoteNotificationIdStore? noteIdStore,
    SessionManager? sessionManager,
    BackupOperationLock? backupLock,
  })  : _notesRepository = notesRepository ?? SqliteNotesRepository(),
        _scheduler = scheduler ?? AndroidReminderScheduler(),
        _noteIdStore = noteIdStore ?? NoteNotificationIdStore(),
        _sessionManager = sessionManager ?? SessionManager(),
        _backupLock = backupLock ?? BackupOperationLock();

  Future<T> _enqueueSerial<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _serialQueue = _serialQueue.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  static bool _isSupportedPlatform() {
    if (kIsWeb) return false;
    try {
      if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
        return Platform.environment.containsKey('FLUTTER_TEST');
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _isBlockedByBackupLock() async {
    if (_backupLock.isLocked) {
      if (_backupLock.isInRestoreCompletionCallback ||
          _backupLock.currentOperation == 'manual_restore' ||
          _backupLock.currentOperation == 'first_run_restore' ||
          _backupLock.currentOperation == 'background_notification_action' ||
          _backupLock.currentOperation ==
              BackupOperationLock.taskMutationOperation ||
          _backupLock.currentOperation ==
              BackupOperationLock.noteMutationOperation) {
        return false;
      }
      return true;
    }
    try {
      return await _backupLock.isLockedGlobally();
    } catch (_) {
      return true;
    }
  }

  /// Reconciles active user's OS note reminders against SQLite and returns
  /// a structured [NoteReconcileStatus].
  Future<NoteReconcileStatus> reconcileWithOutcome({
    List<int> additionalCancelIds = const [],
    DateTime? nowOverride,
  }) {
    return _enqueueSerial(() async {
      if (!_isSupportedPlatform()) {
        _lastStatus = NoteReconcileStatus.reconciled;
        return _lastStatus;
      }

      if (await _isBlockedByBackupLock()) {
        _lastStatus = NoteReconcileStatus.blockedByLock;
        return _lastStatus;
      }

      final userId = _sessionManager.activeUserId ?? '';
      if (userId.isEmpty) {
        _lastStatus = NoteReconcileStatus.missingSession;
        return _lastStatus;
      }

      try {
        await _scheduler.initialize();
        _scheduler.refreshLocalTimezone(nowOverride: nowOverride);

        final now = nowOverride ?? DateTime.now();
        final activeNotes = await _notesRepository.getNotes();
        final eligibleNotes = activeNotes.where((n) {
          if (n.isDeleted || n.reminderTime == null) return false;
          return n.reminderTime!.isAfter(now);
        }).toList();

        final expectedById = <int, Note>{};
        final eligibleNoteIds = <String>{};
        for (final note in eligibleNotes) {
          eligibleNoteIds.add(note.id);
          final nid = await _noteIdStore.getOrAllocateId(
            userId: userId,
            noteId: note.id,
          );
          expectedById[nid] = note;
        }

        // Inspect pending OS notifications to cancel stale note alarms owned by
        // this user while protecting task alarms and other accounts' alarms.
        final pendingEntries = await _scheduler.getPendingNotificationPayloads();
        final pendingTaskIds = <int>{};
        for (final entry in pendingEntries) {
          final decoded = NotificationPayload.tryDecode(entry.payload);
          if (decoded == null) continue;
          if (decoded.type == NotificationType.task) {
            pendingTaskIds.add(entry.id);
            continue;
          }
          if (decoded.type == NotificationType.note &&
              decoded.userId == userId) {
            final expectedNote = expectedById[entry.id];
            if (expectedNote == null ||
                expectedNote.id != decoded.targetNoteId) {
              await _scheduler.cancelNoteReminder(entry.id);
            }
          }
        }

        // Cancel any pre-restore / journaled note notification IDs safely.
        for (final rawId in additionalCancelIds) {
          if (rawId <= 0) continue;
          if (rawId >= NoteNotificationIdStore.minNoteId ||
              !pendingTaskIds.contains(rawId)) {
            if (!expectedById.containsKey(rawId)) {
              await _scheduler.cancelNoteReminder(rawId);
            }
          }
        }

        // Cancel any persisted mapped IDs for this user that are no longer
        // eligible (e.g. trashed, cleared, past-due), without deleting mappings.
        final allMappings = await _noteIdStore.getAllMappings(userId: userId);
        for (final entry in allMappings.entries) {
          if (!eligibleNoteIds.contains(entry.key) &&
              !expectedById.containsKey(entry.value)) {
            await _scheduler.cancelNoteReminder(entry.value);
          }
        }

        // Non-interactive permission check (no prompts, no inexact fallback).
        final permStatus = await _scheduler.checkPermissionStatus();
        if (!permStatus.notificationsEnabled ||
            !permStatus.exactAlarmsAllowed) {
          _lastStatus = NoteReconcileStatus.permissionDenied;
          return _lastStatus;
        }

        // Schedule all eligible future note reminders.
        for (final entry in expectedById.entries) {
          final note = entry.value;
          if (!note.reminderTime!.isAfter(DateTime.now())) {
            continue;
          }
          final scheduled = await _scheduler.scheduleNoteReminder(
            notificationId: entry.key,
            noteId: note.id,
            userId: userId,
            title: note.isLocked ? 'Locked Note' : note.title,
            body: note.isLocked ? 'Locked note reminder' : note.content,
            scheduledDate: note.reminderTime!,
            isLocked: note.isLocked,
          );
          if (!scheduled) {
            _lastStatus = NoteReconcileStatus.failed;
            return _lastStatus;
          }
        }

        _lastStatus = NoteReconcileStatus.reconciled;
        return _lastStatus;
      } catch (e) {
        debugPrint('NoteReminderReconciler.reconcileForActiveUser error: $e');
        _lastStatus = NoteReconcileStatus.failed;
        return _lastStatus;
      }
    });
  }

  /// Reconciles active user's OS note reminders against SQLite.
  ///
  /// Returns `true` if reconciliation completed cleanly (or safely skipped
  /// scheduling due to denied OS permissions with stale alarms cancelled),
  /// and `false` if blocked by a conflicting lock, missing session, or an
  /// OS/repository failure (so recovery evidence is preserved).
  Future<bool> reconcileForActiveUser({
    List<int> additionalCancelIds = const [],
    DateTime? nowOverride,
  }) async {
    final status = await reconcileWithOutcome(
      additionalCancelIds: additionalCancelIds,
      nowOverride: nowOverride,
    );
    return status == NoteReconcileStatus.reconciled ||
        status == NoteReconcileStatus.permissionDenied;
  }

  /// Cancels all OS note reminders belonging to [userId] using both the
  /// persistent [NoteNotificationIdStore] and pending OS payloads, ensuring
  /// trashed or unloaded notes are cancelled without touching task alarms
  /// or other accounts.
  Future<void> cancelAllForUser(String userId) {
    return _enqueueSerial(() async {
      if (!_isSupportedPlatform()) return;
      if (userId.isEmpty) return;

      await _scheduler.initialize();

      final mappings = await _noteIdStore.getAllMappings(userId: userId);
      for (final nid in mappings.values) {
        await _scheduler.cancelNoteReminder(nid);
      }

      try {
        final pendingEntries = await _scheduler.getPendingNotificationPayloads();
        for (final entry in pendingEntries) {
          final decoded = NotificationPayload.tryDecode(entry.payload);
          if (decoded != null &&
              decoded.type == NotificationType.note &&
              decoded.userId == userId) {
            await _scheduler.cancelNoteReminder(entry.id);
          }
        }
      } catch (_) {}
    });
  }
}
