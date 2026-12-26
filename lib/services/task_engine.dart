import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import '../models/notification_payload.dart';
import '../models/notification_type.dart';
import '../models/task_item.dart';
import '../models/reminder_mode.dart';
import '../models/reminder_schedule_result.dart';
import '../models/task_status.dart';
import '../models/repeat_rule.dart';
import '../models/recurrence_rule.dart';
import '../models/task_engine_state.dart';
import '../models/task_event.dart';
import '../repositories/tasks_repository.dart';
import 'backup/backup_operation_lock.dart';
import 'backup/restore_engine.dart';
import 'clock_service.dart';
import 'android_reminder_scheduler.dart';
import 'note_notification_id_store.dart';
import 'note_reminder_reconciler.dart';
import 'notification_id_manager.dart';
import 'reminder_scheduler.dart';
import 'recurrence_calculator.dart';
import 'session_manager.dart';

class EngineNotReadyException implements Exception {
  final String message;
  EngineNotReadyException([this.message = 'TaskEngine is not in ready state.']);

  @override
  String toString() => 'EngineNotReadyException: $message';
}

class RestoreInProgressException implements Exception {
  final String message;
  RestoreInProgressException([
    this.message =
        'TaskEngine operation blocked while backup or restore is in progress.',
  ]);

  @override
  String toString() => 'RestoreInProgressException: $message';
}

class RestoreRecoveryException implements Exception {
  final String message;
  RestoreRecoveryException(this.message);

  @override
  String toString() => 'RestoreRecoveryException: $message';
}

class RestoreRollbackFailedException implements Exception {
  final String message;
  RestoreRollbackFailedException([
    this.message =
        'Previous restore rollback failed. Task operations are blocked until recovery completes.',
  ]);

  @override
  String toString() => 'RestoreRollbackFailedException: $message';
}

class InvalidStateTransitionException implements Exception {
  final TaskStatus from;
  final TaskStatus to;
  InvalidStateTransitionException(this.from, this.to);

  @override
  String toString() =>
      'InvalidStateTransitionException: Cannot transition from $from to $to';
}

class TaskEngine {
  final TasksRepository _repository;
  final ClockService _clock;
  final ReminderScheduler _scheduler;
  final BackupOperationLock _backupLock;
  final Directory? _customDocumentsDir;
  final bool _allowBackgroundActionLock;
  final NoteReminderReconciler? _noteReminderReconciler;
  final Uuid _uuid = const Uuid();

  TaskEngineState _state = TaskEngineState.idle;
  List<TaskItem> _tasks = [];
  ReminderScheduleResult? _lastScheduleResult;
  bool _rollbackFailedBlocked = false;
  Future<void>? _activeSerialOp;
  final StreamController<TaskEvent> _eventController =
      StreamController<TaskEvent>.broadcast();

  TaskEngine({
    TasksRepository? repository,
    ClockService? clock,
    ReminderScheduler? scheduler,
    BackupOperationLock? backupLock,
    Directory? customDocumentsDir,
    bool allowBackgroundActionLock = false,
    NoteReminderReconciler? noteReminderReconciler,
  })  : _repository = repository ?? SqliteTasksRepository(),
        _clock = clock ?? const SystemClock(),
        _scheduler = scheduler ?? LoggingReminderScheduler(),
        _backupLock = backupLock ?? BackupOperationLock(),
        _customDocumentsDir = customDocumentsDir,
        _allowBackgroundActionLock = allowBackgroundActionLock,
        _noteReminderReconciler = noteReminderReconciler ??
            (scheduler is AndroidReminderScheduler
                ? NoteReminderReconciler(
                    scheduler: scheduler,
                    noteIdStore: NoteNotificationIdStore(
                      customDocumentsDir: customDocumentsDir,
                    ),
                    backupLock: backupLock,
                  )
                : null);

  TaskEngineState get state => _state;
  ClockService get clock => _clock;
  ReminderScheduler get scheduler => _scheduler;
  ReminderScheduleResult? get lastScheduleResult => _lastScheduleResult;
  Stream<TaskEvent> get eventStream => _eventController.stream;
  List<TaskItem> get tasks => List.unmodifiable(_tasks);

  Future<void> clearLocalState() {
    return _enqueueSerial(() async {
      _tasks.clear();
      _lastScheduleResult = null;
      if (_state != TaskEngineState.disposed) {
        _state = TaskEngineState.idle;
      }
    });
  }

  Future<T> _enqueueSerial<T>(Future<T> Function() action) async {
    final prev = _activeSerialOp;
    final gate = Completer<void>();
    _activeSerialOp = gate.future;
    try {
      if (prev != null) {
        await prev;
      }
      return await action();
    } finally {
      if (identical(_activeSerialOp, gate.future)) {
        _activeSerialOp = null;
      }
      if (!gate.isCompleted) {
        gate.complete();
      }
    }
  }

  Future<ReminderScheduleResult> _scheduleTaskReminder(
    TaskItem task, {
    bool preserveExistingOnFailure = false,
  }) async {
    final scheduler = _scheduler;
    if (scheduler is DetailedReminderScheduler) {
      return await scheduler.scheduleReminderDetailed(
        task,
        preserveExistingOnFailure: preserveExistingOnFailure,
      );
    }
    final success = await scheduler.scheduleReminder(task);
    return ReminderScheduleResult(
      status: success
          ? ReminderScheduleStatus.scheduled
          : ReminderScheduleStatus.platformFailure,
      exactAlarmGranted: success,
      notificationsEnabled: true,
      errorMessage: success ? null : 'Reminder scheduling failed.',
    );
  }

  TaskItem? getTaskById(String id) {
    for (final task in _tasks) {
      if (task.id == id) return task;
    }
    return null;
  }

  void _checkReady() {
    if (_rollbackFailedBlocked) {
      throw RestoreRollbackFailedException();
    }
    if (_state != TaskEngineState.ready) {
      throw EngineNotReadyException(
          'TaskEngine state is $_state. Call initialize() first.');
    }
  }

  bool get _isReentrantOuterLockHeld {
    if (_backupLock.isInRestoreCompletionCallback) {
      return true;
    }
    if (_allowBackgroundActionLock &&
        _backupLock.isLocked &&
        _backupLock.currentOperation == 'background_notification_action') {
      return true;
    }
    return false;
  }

  bool get _isLockHeldByOtherOperation {
    if (!_backupLock.isLocked) return false;
    if (_isReentrantOuterLockHeld) {
      return false;
    }
    if (_backupLock.currentOperation ==
        BackupOperationLock.taskMutationOperation) {
      return false;
    }
    return true;
  }

  bool get _isTestEnvironment {
    if (_isWidgetTestBinding) return true;
    try {
      return Platform.environment.containsKey('FLUTTER_TEST');
    } catch (_) {
      return false;
    }
  }

  File? _effectiveLockFileForEngine() {
    if (_backupLock.hasCustomLockFile) return null;
    if (_customDocumentsDir != null) {
      return File(
        p.join(
            _customDocumentsDir!.path, BackupOperationLock.defaultLockFileName),
      );
    }
    return null;
  }

  Future<T> _runWithBackupLockAndSerial<T>({
    required Future<T> Function() action,
    bool checkReadyBeforeLock = false,
    bool throwOnLockBusy = true,
    T Function()? onLockBusy,
  }) async {
    if (checkReadyBeforeLock) {
      _checkReady();
    } else if (_rollbackFailedBlocked) {
      throw RestoreRollbackFailedException();
    }

    if (_isReentrantOuterLockHeld) {
      return _enqueueSerial(action);
    }

    final skipFileLock = _isWidgetTestBinding &&
        _customDocumentsDir == null &&
        !_backupLock.hasCustomLockFile;
    final acquired = await _backupLock.acquire(
      operation: BackupOperationLock.taskMutationOperation,
      userId: SessionManager().activeUserId ?? 'unknown_user',
      lockFile: _effectiveLockFileForEngine(),
      skipFileLockInTest: skipFileLock,
      allowInMemoryFallbackInTest: _isTestEnvironment,
    );
    if (!acquired) {
      if (throwOnLockBusy) {
        throw RestoreInProgressException();
      }
      return onLockBusy!();
    }

    try {
      return await _enqueueSerial(action);
    } finally {
      await _backupLock.release();
    }
  }

  bool get _isWidgetTestBinding {
    try {
      final binding = WidgetsBinding.instance;
      if (!binding.runtimeType
          .toString()
          .contains('TestWidgetsFlutterBinding')) {
        return false;
      }
      // Only skip platform path_provider lookups inside an active testWidgets
      // FakeAsync frame (`inTest == true`), not in plain `test()` suites that
      // call `TestWidgetsFlutterBinding.ensureInitialized()` with mocked channels.
      return (binding as dynamic).inTest == true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _isGlobalLockHeldByOtherOperation() async {
    if (_isLockHeldByOtherOperation) return true;
    if (_isReentrantOuterLockHeld) {
      return false;
    }
    if (_backupLock.isLocked &&
        _backupLock.currentOperation ==
            BackupOperationLock.taskMutationOperation) {
      return false;
    }
    if (_isWidgetTestBinding &&
        _customDocumentsDir == null &&
        !_backupLock.hasCustomLockFile) {
      return false;
    }
    try {
      return await _backupLock.isLockedGlobally(
        lockFile: _effectiveLockFileForEngine(),
      );
    } on MissingPluginException {
      if (_isTestEnvironment) return false;
      rethrow;
    } on UnimplementedError {
      if (_isTestEnvironment) return false;
      rethrow;
    } on FlutterError {
      if (_isTestEnvironment) return false;
      rethrow;
    }
  }

  void _checkNoRestoreInProgressSync() {
    if (_rollbackFailedBlocked) {
      throw RestoreRollbackFailedException();
    }
    if (_isLockHeldByOtherOperation) {
      throw RestoreInProgressException();
    }
  }

  Future<void> _checkNoRestoreInProgress() async {
    if (_rollbackFailedBlocked) {
      throw RestoreRollbackFailedException();
    }
    if (await _isGlobalLockHeldByOtherOperation()) {
      throw RestoreInProgressException();
    }
  }

  Future<Directory?> _resolveDocumentsDirForRecovery({
    required bool requireResolution,
    required String failureReason,
  }) async {
    if (_customDocumentsDir != null) return _customDocumentsDir;
    if (_isWidgetTestBinding && !requireResolution) {
      return null;
    }
    try {
      return await getApplicationDocumentsDirectory();
    } on MissingPluginException {
      if (requireResolution) {
        throw RestoreRecoveryException(failureReason);
      }
      return null;
    } on UnimplementedError {
      if (requireResolution) {
        throw RestoreRecoveryException(failureReason);
      }
      return null;
    } on FlutterError {
      if (requireResolution) {
        throw RestoreRecoveryException(failureReason);
      }
      return null;
    } catch (e) {
      if (requireResolution) {
        throw RestoreRecoveryException('$failureReason ($e)');
      }
      return null;
    }
  }

  Future<void> _checkNoFailedRollback() async {
    final userId = SessionManager().activeUserId;
    if (userId == null || userId.isEmpty) {
      _rollbackFailedBlocked = false;
      return;
    }

    bool prefsFailed = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      prefsFailed =
          prefs.getBool(RestoreEngine.rollbackFailedFlagKey(userId)) == true;
    } catch (_) {}

    if (prefsFailed) {
      _rollbackFailedBlocked = true;
      _state = TaskEngineState.idle;
      _tasks.clear();
      throw RestoreRollbackFailedException();
    }

    final docsDir = await _resolveDocumentsDirForRecovery(
      requireResolution: false,
      failureReason: 'Documents directory unavailable for rollback check.',
    );
    if (docsDir != null) {
      final markerFile =
          File(RestoreEngine.rollbackFailedMarkerPathForUser(docsDir.path, userId));
      if (markerFile.existsSync()) {
        _rollbackFailedBlocked = true;
        _state = TaskEngineState.idle;
        _tasks.clear();
        throw RestoreRollbackFailedException();
      }
    }
    _rollbackFailedBlocked = false;
  }

  Future<File?> _resolveAndValidateRecoveryJournal() async {
    final userId = SessionManager().activeUserId;
    if (userId == null || userId.isEmpty) return null;

    bool prefsPending = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      prefsPending =
          prefs.getBool(RestoreEngine.recoveryPendingFlagKey(userId)) == true;
    } catch (_) {}

    final docsDir = await _resolveDocumentsDirForRecovery(
      requireResolution: prefsPending,
      failureReason:
          'Recovery pending flag is set for $userId, but documents directory is unavailable.',
    );
    if (docsDir == null) return null;

    final journalFile =
        File(RestoreEngine.recoveryJournalPathForUser(docsDir.path, userId));
    final bakFile = File('${journalFile.path}.bak');
    if (!journalFile.existsSync() && bakFile.existsSync()) {
      try {
        bakFile.renameSync(journalFile.path);
      } catch (_) {
        return bakFile;
      }
    }

    if (!journalFile.existsSync()) {
      if (prefsPending) {
        throw RestoreRecoveryException(
          'Inconsistent restore recovery state: pending flag is set for $userId, but recovery journal is missing.',
        );
      }
      return null;
    }

    // Validate journal contents strictly (fail closed on malformed or wrong user).
    try {
      final raw = jsonDecode(journalFile.readAsStringSync());
      if (raw is! Map) {
        throw RestoreRecoveryException('Malformed recovery journal: not a JSON map.');
      }
      if (raw['version'] != 1) {
        throw RestoreRecoveryException('Unsupported recovery journal version.');
      }
      if (raw['userId'] != userId) {
        throw RestoreRecoveryException(
          'Recovery journal owner mismatch; preserving evidence.',
        );
      }
      final stage = raw['stage'];
      if (stage != 'committing' && stage != 'committed') {
        throw RestoreRecoveryException('Invalid recovery journal stage: $stage');
      }
      final assoc = raw['oldAllAssociatedIds'];
      final base = raw['oldBaseNotificationIds'];
      if (assoc is! List || base is! List) {
        throw RestoreRecoveryException('Malformed recovery journal ID lists.');
      }
      for (final id in assoc) {
        if (id is! num) {
          throw RestoreRecoveryException('Malformed associated ID in recovery journal.');
        }
      }
      for (final id in base) {
        if (id is! num) {
          throw RestoreRecoveryException('Malformed base ID in recovery journal.');
        }
      }
      final noteIds = raw['oldNoteNotificationIds'];
      if (noteIds != null) {
        if (noteIds is! List) {
          throw RestoreRecoveryException(
              'Malformed note ID list in recovery journal.');
        }
        for (final id in noteIds) {
          if (id is! num) {
            throw RestoreRecoveryException(
                'Malformed note ID in recovery journal.');
          }
        }
      }
    } catch (e) {
      if (e is RestoreRecoveryException) rethrow;
      throw RestoreRecoveryException('Malformed recovery journal: $e');
    }

    return journalFile;
  }

  Future<bool> _cancelPendingRecoveryJournalAlarms(File journalFile) async {
    try {
      final raw = jsonDecode(journalFile.readAsStringSync());
      if (raw is! Map) return false;
      final assocIds = (raw['oldAllAssociatedIds'] as List)
          .map((e) => (e as num).toInt())
          .where((id) => id > 0)
          .toSet();
      final baseIds = (raw['oldBaseNotificationIds'] as List)
          .map((e) => (e as num).toInt())
          .where((id) => id > 0)
          .toSet();

      bool allCancelled = true;
      final scheduler = _scheduler;
      if (scheduler is ReminderMaintenanceScheduler) {
        for (final id in assocIds) {
          final ok = await scheduler.cancelReminderStrict(id);
          if (!ok) allCancelled = false;
        }
      } else {
        for (final baseId in baseIds) {
          await scheduler.cancelReminder(baseId);
        }
      }
      return allCancelled;
    } catch (e) {
      debugPrint('Error cancelling pre-restore alarms from recovery journal: $e');
      return false;
    }
  }

  List<int> _extractNoteIdsFromRecoveryJournal(File journalFile) {
    try {
      final raw = jsonDecode(journalFile.readAsStringSync());
      if (raw is! Map) return const [];
      final noteIds = raw['oldNoteNotificationIds'];
      if (noteIds is! List) return const [];
      return noteIds
          .whereType<num>()
          .map((e) => e.toInt())
          .where((id) => id > 0)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  Future<void> _deleteRecoveryJournalQuietly(
    File? journalFile, {
    String? userId,
  }) async {
    // Clear SharedPreferences pending flag FIRST so an interruption between
    // preference removal and disk deletion never leaves pending==true with a
    // missing journal (fail-closed false positive).
    final resolvedUserId = userId ?? SessionManager().activeUserId;
    if (resolvedUserId != null && resolvedUserId.isNotEmpty) {
      try {
        final prefs = await SharedPreferences.getInstance();
        final removed =
            await prefs.remove(RestoreEngine.recoveryPendingFlagKey(resolvedUserId));
        if (!removed) {
          return;
        }
      } catch (_) {
        return;
      }
    }
    if (journalFile != null) {
      for (final candidate in [
        journalFile,
        File('${journalFile.path}.bak'),
        File('${journalFile.path}.tmp'),
      ]) {
        try {
          if (candidate.existsSync()) {
            candidate.deleteSync();
          }
        } catch (_) {}
      }
    }
  }

  /// Single entry point for engine startup
  Future<void> initialize() {
    if (_state == TaskEngineState.ready) {
      return Future<void>.value();
    }
    return _runWithBackupLockAndSerial(
      action: () async {
        if (_state == TaskEngineState.ready) {
          return;
        }

        _state = TaskEngineState.initializing;

        try {
          await _checkNoFailedRollback();
          if (await _isGlobalLockHeldByOtherOperation()) {
            throw RestoreInProgressException();
          }
          await _scheduler.initialize();
          final recoveryJournal = await _resolveAndValidateRecoveryJournal();
          bool recoveryAlarmsCancelled = true;
          if (recoveryJournal != null) {
            recoveryAlarmsCancelled =
                await _cancelPendingRecoveryJournalAlarms(recoveryJournal);
          }
          _tasks = await _repository.getTasks();
          await _reconcileTaskStatesLocked();

          final now = _clock.now;

          // Startup Reconciliation: Generate missing next occurrence for completed recurring tasks
          for (final task in List<TaskItem>.from(_tasks)) {
            if (task.isRecurring && task.completed) {
              await _generateNextOccurrence(task, now);
            }
          }

          // Reconcile and reschedule active future reminders cleanly onto v4
          final reconciledOk = await _reconcileAlarmsWithSchedulerLocked();
          final noteReconciler = _noteReminderReconciler;
          final noteReconciledOk = noteReconciler == null
              ? true
              : await noteReconciler.reconcileForActiveUser(
                  additionalCancelIds: recoveryJournal == null
                      ? const []
                      : _extractNoteIdsFromRecoveryJournal(recoveryJournal),
                  nowOverride: _clock.now,
                );
          if (recoveryJournal != null &&
              recoveryAlarmsCancelled &&
              reconciledOk &&
              noteReconciledOk) {
            await _deleteRecoveryJournalQuietly(recoveryJournal);
          }

          _state = TaskEngineState.ready;
        } catch (e) {
          debugPrint('Error initializing TaskEngine: $e');
          _state = TaskEngineState.idle;
          rethrow;
        }
      },
    );
  }

  /// Minimal background-isolate initialization: initializes the scheduler
  /// without permission prompts and loads active-user tasks without mutating
  /// unrelated tasks or pre-rolling recurring reminders prior to the action.
  Future<void> initializeForBackground() {
    if (_state == TaskEngineState.ready) {
      return Future<void>.value();
    }
    return _runWithBackupLockAndSerial(
      action: () async {
        if (_state == TaskEngineState.ready) {
          return;
        }

        _state = TaskEngineState.initializing;

        try {
          await _checkNoFailedRollback();
          if (await _isGlobalLockHeldByOtherOperation()) {
            throw RestoreInProgressException();
          }
          final recoveryJournal = await _resolveAndValidateRecoveryJournal();
          if (recoveryJournal != null) {
            throw RestoreRecoveryException(
              'Pending restore recovery journal must be resolved before background access.',
            );
          }
          try {
            await _scheduler.initialize();
          } catch (e) {
            debugPrint('Error initializing ReminderScheduler in background: $e');
          }
          _tasks = await _repository.getTasks();
          _state = TaskEngineState.ready;
        } catch (e) {
          debugPrint('Error initializing TaskEngine in background: $e');
          _state = TaskEngineState.idle;
          rethrow;
        }
      },
    );
  }

  /// Reloads tasks from SQLite repository and reconciles state (e.g. when app resumes)
  Future<void> reloadFromRepository() {
    return _runWithBackupLockAndSerial(
      throwOnLockBusy: false,
      onLockBusy: () {},
      action: () async {
        if (_state == TaskEngineState.disposed) return;
        await _checkNoFailedRollback();
        if (await _isGlobalLockHeldByOtherOperation()) return;
        final scheduler = _scheduler;
        if (scheduler is AndroidReminderScheduler) {
          scheduler.refreshLocalTimezone(nowOverride: _clock.now);
        }
        final recoveryJournal = await _resolveAndValidateRecoveryJournal();
        bool recoveryAlarmsCancelled = true;
        if (recoveryJournal != null) {
          recoveryAlarmsCancelled =
              await _cancelPendingRecoveryJournalAlarms(recoveryJournal);
        }
        _tasks = await _repository.getTasks();
        await _reconcileTaskStatesLocked();
        final now = _clock.now;

        for (final task in List<TaskItem>.from(_tasks)) {
          if (task.isRecurring && task.completed) {
            await _generateNextOccurrence(task, now);
          }
        }

        // Reconcile and restore any missing or force-stopped future alarms upon resume
        final reconciledOk = await _reconcileAlarmsWithSchedulerLocked();
        final noteReconciler = _noteReminderReconciler;
        final noteReconciledOk = noteReconciler == null
            ? true
            : await noteReconciler.reconcileForActiveUser(
                additionalCancelIds: recoveryJournal == null
                    ? const []
                    : _extractNoteIdsFromRecoveryJournal(recoveryJournal),
                nowOverride: _clock.now,
              );
        if (recoveryJournal != null &&
            recoveryAlarmsCancelled &&
            reconciledOk &&
            noteReconciledOk) {
          await _deleteRecoveryJournalQuietly(recoveryJournal);
        }
      },
    );
  }

  /// Reconciles persisted task states with registered OS alarms, scheduling
  /// active future reminders in-place onto `quick_notes_alarm_channel_v4`
  /// (or `quick_notes_notification_channel_v3` for standard notifications),
  /// cleaning inactive/orphaned entries, and enforcing truthful task statuses.
  Future<void> reconcileAlarmsWithScheduler() {
    return _runWithBackupLockAndSerial(
      throwOnLockBusy: false,
      onLockBusy: () {},
      action: () async {
        if (_state == TaskEngineState.disposed) return;
        await _checkNoFailedRollback();
        if (await _isGlobalLockHeldByOtherOperation()) return;
        final scheduler = _scheduler;
        if (scheduler is AndroidReminderScheduler) {
          scheduler.refreshLocalTimezone(nowOverride: _clock.now);
        }
        await _reconcileAlarmsWithSchedulerLocked();
      },
    );
  }

  Set<int> _expectedAssociatedIdsForTask(TaskItem task, DateTime now) {
    final ids = <int>{task.notificationId};
    if (task.isRecurring &&
        task.recurrence != null &&
        task.reminderTime != null) {
      final rec = task.recurrence!;
      final needsHorizons =
          !NotificationIdManager.usesNativeRecurrenceMatching(
        rec,
        now.toLocal(),
        task.reminderTime!.toLocal(),
      );
      if (needsHorizons) {
        DateTime nextCandidate = task.reminderTime!.toUtc();
        for (int step = 1; step <= 2; step++) {
          final nextStep =
              RecurrenceCalculator.nextOccurrence(nextCandidate, rec);
          if (nextStep == null) break;
          nextCandidate = nextStep;
          if (nextCandidate.toUtc().isAfter(now)) {
            ids.add(
                NotificationIdManager.getHorizonId(task.notificationId, step));
          }
        }
      }
    }
    return ids;
  }

  bool _isActiveFutureReminder(TaskItem task, DateTime now) {
    return !task.completed &&
        task.status != TaskStatus.archived &&
        task.status != TaskStatus.cancelled &&
        task.reminderEnabled &&
        task.reminderMode != ReminderMode.off &&
        task.reminderTime != null &&
        task.reminderTime!.isAfter(now);
  }

  Future<Set<String>> _repairInvalidOrDuplicateNotificationIdsLocked() async {
    final seenIds = <int>{};
    if (_repository is ReservedNotificationIdRepository) {
      try {
        final reserved =
            await (_repository as ReservedNotificationIdRepository)
                .getReservedNotificationIds();
        seenIds.addAll(reserved);
      } catch (e) {
        debugPrint('Error querying reserved notification IDs: $e');
      }
    }

    final unrepairableTaskIds = <String>{};
    for (int i = 0; i < _tasks.length; i++) {
      final task = _tasks[i];
      final isInvalid = task.notificationId <= 0 ||
          task.notificationId > NotificationIdManager.maxBaseId;
      final isDuplicate = !isInvalid && seenIds.contains(task.notificationId);
      if (!isInvalid && !isDuplicate) {
        seenIds.add(task.notificationId);
        continue;
      }

      try {
        int newId = 0;
        for (int attempt = 0; attempt < 20; attempt++) {
          final candidate = await _repository.generateUniqueNotificationId();
          if (candidate > 0 &&
              candidate <= NotificationIdManager.maxBaseId &&
              !seenIds.contains(candidate)) {
            newId = candidate;
            break;
          }
        }
        if (newId <= 0) {
          unrepairableTaskIds.add(task.id);
          continue;
        }
        final repaired = task.copyWith(
          notificationId: newId,
          updatedAt: _clock.now,
        );
        await _repository.updateTask(repaired);
        _tasks[i] = repaired;
        seenIds.add(newId);
      } catch (e) {
        debugPrint('Failed to repair notificationId for task ${task.id}: $e');
        unrepairableTaskIds.add(task.id);
      }
    }
    return unrepairableTaskIds;
  }

  Future<bool> _reconcileAlarmsWithSchedulerLocked() async {
    final unrepairableTaskIds =
        await _repairInvalidOrDuplicateNotificationIdsLocked();

    final scheduler = _scheduler;
    final List<({int id, String? payload})> pendingPayloads;
    final Set<int> pendingSet;
    try {
      if (scheduler is ReminderMaintenanceScheduler) {
        pendingPayloads = await scheduler.getPendingNotificationPayloads();
        pendingSet = pendingPayloads.map((e) => e.id).toSet();
      } else {
        pendingPayloads = const [];
        pendingSet = (await scheduler.getPendingNotificationIds()).toSet();
      }
    } catch (e) {
      debugPrint('Error getting pending notification IDs: $e');
      return false;
    }

    ReminderPermissionStatus? permStatus;
    if (scheduler is DetailedReminderScheduler) {
      try {
        permStatus = await scheduler.checkPermissionStatus();
      } catch (_) {}
    }

    // 1. Clean up completed, archived, cancelled, or disabled reminders first.
    await _cancelInactiveTaskAlarms(pendingSet);

    // 2. Purge any orphaned task reminder entries (deleted/other-user tasks or
    // legacy v3 orphans) while sparing unrelated NotesProvider reminders.
    final nowSnapshot = _clock.now;
    final expectedActiveIds = <int>{};
    for (final task in _tasks) {
      if (_isActiveFutureReminder(task, nowSnapshot)) {
        expectedActiveIds.addAll(_expectedAssociatedIdsForTask(task, nowSnapshot));
      }
    }

    if (scheduler is ReminderMaintenanceScheduler) {
      for (final entry in pendingPayloads) {
        if (expectedActiveIds.contains(entry.id)) {
          continue;
        }
        final payload = NotificationPayload.tryDecode(entry.payload);
        if (payload != null &&
            payload.type == NotificationType.task &&
            payload.taskId.isNotEmpty) {
          final cancelled = await scheduler.cancelReminderStrict(entry.id);
          if (cancelled) {
            pendingSet.remove(entry.id);
          }
        }
      }
    }

    // 3. Enforce Gate 1 exact-alarm refusal: never fall back to inexact, cancel
    // stale entries, downgrade scheduled -> waiting, and keep legacy v3 intact.
    if (permStatus != null && !permStatus.exactAlarmsAllowed) {
      await _downgradeFutureRemindersOnExactDenial(_clock.now, pendingSet);
      return true;
    }

    // 4. Ensure target v4 alarm channel exists before scheduling.
    if (scheduler is ReminderMaintenanceScheduler) {
      final v4Ready = await scheduler.ensureAlarmChannelReady();
      if (!v4Ready) {
        return false;
      }
    }

    // 5. Unconditionally schedule/replace all active future reminders in-place
    // (recovers from force-stop/upgrade/stale v3 entries without pre-cancelling).
    final expectedAlarmIds = <int>{};
    bool allAlarmScheduled = true;

    for (int i = 0; i < _tasks.length; i++) {
      final task = _tasks[i];
      if (task.completed ||
          task.status == TaskStatus.archived ||
          task.status == TaskStatus.cancelled ||
          !task.reminderEnabled ||
          task.reminderMode == ReminderMode.off ||
          task.reminderTime == null) {
        continue;
      }

      final currentNow = _clock.now;
      if (unrepairableTaskIds.contains(task.id) ||
          task.notificationId <= 0 ||
          task.notificationId > NotificationIdManager.maxBaseId) {
        if (task.reminderMode == ReminderMode.alarm) {
          allAlarmScheduled = false;
        }
        _lastScheduleResult = ReminderScheduleResult(
          status: ReminderScheduleStatus.platformFailure,
          exactAlarmGranted: permStatus?.exactAlarmsAllowed ?? true,
          notificationsEnabled: permStatus?.notificationsEnabled ?? true,
          errorMessage: 'Failed to allocate a valid unique notification ID.',
        );
        if (task.status == TaskStatus.scheduled) {
          await _downgradeScheduledToWaiting(i, task, currentNow);
        }
        continue;
      }
      if (!task.reminderTime!.isAfter(currentNow)) {
        if (task.status == TaskStatus.scheduled) {
          await _downgradeScheduledToWaiting(i, task, currentNow);
        }
        continue;
      }

      final result = await _scheduleTaskReminder(
        task,
        preserveExistingOnFailure: true,
      );
      _lastScheduleResult = result;

      if (result.isScheduled) {
        if (task.reminderMode == ReminderMode.alarm) {
          expectedAlarmIds.addAll(_expectedAssociatedIdsForTask(task, currentNow));
        }
        await _promoteWaitingToScheduled(i, task, currentNow);
      } else {
        if (task.reminderMode == ReminderMode.alarm) {
          allAlarmScheduled = false;
        }
        if (task.status == TaskStatus.scheduled) {
          await _downgradeScheduledToWaiting(i, task, currentNow);
        }
        if (result.status == ReminderScheduleStatus.exactAlarmPermissionDenied) {
          await _downgradeFutureRemindersOnExactDenial(currentNow, pendingSet);
          return false;
        }
      }
    }

    // 6. Verify all expected base + horizon alarm IDs exist in OS cache before
    // deleting any obsolete v3 channel on pre-release/developer devices.
    if (scheduler is ReminderMaintenanceScheduler && allAlarmScheduled) {
      if (expectedAlarmIds.isNotEmpty) {
        final verifiedIds = (await scheduler.getPendingNotificationIds()).toSet();
        for (final expectedId in expectedAlarmIds) {
          if (!verifiedIds.contains(expectedId)) {
            return false;
          }
        }
      }
      await scheduler.cleanupLegacyAlarmChannelV3();
    }
    return allAlarmScheduled;
  }

  Future<void> _promoteWaitingToScheduled(
    int index,
    TaskItem task,
    DateTime now,
  ) async {
    if (_tasks[index].status == TaskStatus.waiting) {
      final promoted = _tasks[index].copyWith(
        status: TaskStatus.scheduled,
        updatedAt: now,
      );
      _tasks[index] = promoted;
      await _repository.updateTask(promoted);
    }
  }

  Future<void> _downgradeScheduledToWaiting(
    int index,
    TaskItem task,
    DateTime now,
  ) async {
    if (_tasks[index].status == TaskStatus.scheduled) {
      final downgraded = _tasks[index].copyWith(
        status: TaskStatus.waiting,
        updatedAt: now,
      );
      _tasks[index] = downgraded;
      await _repository.updateTask(downgraded);
    }
  }

  Future<void> _cancelInactiveTaskAlarms(Set<int> pendingSet) async {
    for (int i = 0; i < _tasks.length; i++) {
      final task = _tasks[i];
      if (task.completed ||
          task.status == TaskStatus.archived ||
          task.status == TaskStatus.cancelled ||
          !task.reminderEnabled ||
          task.reminderMode == ReminderMode.off ||
          task.reminderTime == null) {
        if (task.notificationId <= 0) continue;
        final associated =
            NotificationIdManager.getAllAssociatedIds(task.notificationId);
        if (associated.any(pendingSet.contains)) {
          await _scheduler.cancelReminder(task.notificationId);
          pendingSet.removeAll(associated);
        }
      }
    }
  }

  Future<void> _downgradeFutureRemindersOnExactDenial(
    DateTime now,
    Set<int> pendingSet,
  ) async {
    for (int i = 0; i < _tasks.length; i++) {
      final task = _tasks[i];
      final isFutureReminder = !task.completed &&
          task.status != TaskStatus.archived &&
          task.status != TaskStatus.cancelled &&
          task.reminderEnabled &&
          task.reminderMode != ReminderMode.off &&
          task.reminderTime != null &&
          task.reminderTime!.isAfter(now);
      if (!isFutureReminder) continue;

      if (task.notificationId > 0) {
        final associated =
            NotificationIdManager.getAllAssociatedIds(task.notificationId);
        if (associated.any(pendingSet.contains) ||
            task.status == TaskStatus.scheduled) {
          await _scheduler.cancelReminder(task.notificationId);
          pendingSet.removeAll(associated);
        }
      }
      if (task.status == TaskStatus.scheduled) {
        await _downgradeScheduledToWaiting(i, task, now);
      }
    }
  }

  /// Scans and reconciles task states based on clock, due dates, and reminders
  Future<List<TaskItem>> reconcileTaskStates() {
    return _runWithBackupLockAndSerial(
      throwOnLockBusy: false,
      onLockBusy: () => List<TaskItem>.from(_tasks),
      action: () async {
        if (_state == TaskEngineState.disposed || _rollbackFailedBlocked) {
          return <TaskItem>[];
        }
        if (await _isGlobalLockHeldByOtherOperation()) {
          return List<TaskItem>.from(_tasks);
        }
        return await _reconcileTaskStatesLocked();
      },
    );
  }

  Future<List<TaskItem>> _reconcileTaskStatesLocked() async {
    final now = _clock.now;
    final List<TaskItem> updatedList = [];

    for (int i = 0; i < _tasks.length; i++) {
      final task = _tasks[i];

      if (task.completed ||
          task.status == TaskStatus.archived ||
          task.status == TaskStatus.cancelled) {
        continue;
      }

      // A task with an active reminder in the future cannot be considered missed yet
      final isReminderActiveInFuture = task.reminderEnabled &&
          task.reminderTime != null &&
          task.reminderTime!.isAfter(now);
      if (isReminderActiveInFuture) {
        continue;
      }

      // For recurring tasks: apply catch-up policy to reminderTime without stranding series in missed status
      final bool isRecurring = (task.recurrence != null ||
              task.repeatRule != RepeatRule.none) &&
          task.isRecurring;

      if (isRecurring) {
        if (task.reminderEnabled &&
            task.reminderTime != null &&
            now.isAfter(task.reminderTime!)) {
          final rule = task.recurrence ??
              (task.repeatRule == RepeatRule.weekly
                  ? const RecurrenceRule(type: RecurrenceType.weekly)
                  : task.repeatRule == RepeatRule.monthly
                      ? const RecurrenceRule(type: RecurrenceType.monthly)
                      : const RecurrenceRule(type: RecurrenceType.daily));

          final nextReminder = RecurrenceCalculator.nextOccurrence(
            task.reminderTime!,
            rule,
            after: now,
          );

          if (nextReminder != null && nextReminder != task.reminderTime) {
            final rolledTask = task.copyWith(
              reminderTime: nextReminder,
              status: TaskStatus.waiting,
              updatedAt: now,
            );
            _tasks[i] = rolledTask;
            await _repository.updateTask(rolledTask);
            if (rolledTask.reminderEnabled &&
                rolledTask.reminderTime!.isAfter(now)) {
              _lastScheduleResult = await _scheduleTaskReminder(rolledTask);
            }
            updatedList.add(rolledTask);
          }
        }
        continue;
      }

      // For non-recurring tasks: only transition to missed if DUE DATE has elapsed
      final isDueDateMissed = now.isAfter(task.dueDate);

      if (isDueDateMissed && task.status != TaskStatus.missed) {
        final missedTask = task.copyWith(
          status: TaskStatus.missed,
          updatedAt: now,
        );
        _tasks[i] = missedTask;
        await _repository.updateTask(missedTask);
        updatedList.add(missedTask);
        if (kDebugMode) {
          debugPrint(
              'TASK ENGINE [Reconcile]: Task "${missedTask.title}" (ID: ${missedTask.id}) transitioned to TaskStatus.missed.');
        }
      }
    }

    if (updatedList.isNotEmpty) {
      _eventController.add(TasksReconciledEvent(
        eventId: _uuid.v4(),
        reconciledTasks: updatedList,
        timestamp: now,
      ));
    }

    return updatedList;
  }

  /// Creates a new task and schedules reminder if enabled.
  /// Supports passing a full [TaskItem] object (`task: item`) OR named parameters (`title: '...'`).
  Future<TaskItem> createTask({
    TaskItem? task,
    String? title,
    String description = '',
    String? folderId,
    String? categoryId,
    DateTime? dueDate,
    DateTime? startTime,
    DateTime? endTime,
    String priority = 'None',
    DateTime? reminderTime,
    bool reminderEnabled = true,
    ReminderMode reminderMode = ReminderMode.alarm,
    RepeatRule repeatRule = RepeatRule.none,
    bool isRecurring = false,
    RecurrenceRule? recurrence,
    String? recurringSeriesId,
    String? timezone,
  }) {
    _checkReady();
    _checkNoRestoreInProgressSync();
    return _runWithBackupLockAndSerial(
      checkReadyBeforeLock: true,
      action: () async {
        _checkReady();
        await _checkNoRestoreInProgress();
        return _createTaskLocked(
        task: task,
        title: title,
        description: description,
        folderId: folderId,
        categoryId: categoryId,
        dueDate: dueDate,
        startTime: startTime,
        endTime: endTime,
        priority: priority,
        reminderTime: reminderTime,
        reminderEnabled: reminderEnabled,
        reminderMode: reminderMode,
        repeatRule: repeatRule,
        isRecurring: isRecurring,
        recurrence: recurrence,
        recurringSeriesId: recurringSeriesId,
        timezone: timezone,
      );
    });
  }

  Future<TaskItem> _createTaskLocked({
    TaskItem? task,
    String? title,
    String description = '',
    String? folderId,
    String? categoryId,
    DateTime? dueDate,
    DateTime? startTime,
    DateTime? endTime,
    String priority = 'None',
    DateTime? reminderTime,
    bool reminderEnabled = true,
    ReminderMode reminderMode = ReminderMode.alarm,
    RepeatRule repeatRule = RepeatRule.none,
    bool isRecurring = false,
    RecurrenceRule? recurrence,
    String? recurringSeriesId,
    String? timezone,
  }) async {
    final now = _clock.now;

    TaskItem newTask;
    if (task != null) {
      final seriesId = task.isRecurring
          ? (task.recurringSeriesId ?? _uuid.v4())
          : task.recurringSeriesId;
      newTask = task.copyWith(
        dueDate: task.dueDate.toUtc(),
        startTime: task.startTime?.toUtc(),
        endTime: task.endTime?.toUtc(),
        reminderTime: task.reminderTime?.toUtc(),
        createdAt: now,
        updatedAt: now,
        recurringSeriesId: seriesId,
      );
    } else {
      final String resolvedTitle = title ?? '';
      if (resolvedTitle.isEmpty && task == null) {
        throw ArgumentError('createTask requires a TaskItem or title string.');
      }
      final notificationId = await _repository.generateUniqueNotificationId();
      final isReminderActive = reminderEnabled &&
          reminderMode != ReminderMode.off &&
          reminderTime != null;
      final isFutureReminder =
          isReminderActive && reminderTime.toUtc().isAfter(now);
      final initialStatus =
          isFutureReminder ? TaskStatus.scheduled : TaskStatus.waiting;
      final seriesId = (isRecurring || recurrence != null)
          ? (recurringSeriesId ?? _uuid.v4())
          : recurringSeriesId;

      newTask = TaskItem(
        id: _uuid.v4(),
        title: resolvedTitle,
        description: description,
        folderId: folderId,
        categoryId: categoryId,
        dueDate: (dueDate ?? now).toUtc(),
        startTime: startTime?.toUtc(),
        endTime: endTime?.toUtc(),
        priority: priority,
        status: initialStatus,
        createdAt: now,
        updatedAt: now,
        reminderEnabled: isReminderActive,
        reminderMode: isReminderActive ? reminderMode : ReminderMode.off,
        reminderTime: isReminderActive ? reminderTime.toUtc() : null,
        notificationId: notificationId,
        repeatRule: repeatRule,
        isRecurring: isRecurring || recurrence != null,
        recurrence: recurrence,
        recurringSeriesId: seriesId,
        timezone: timezone,
      );
    }

    ReminderScheduleResult scheduleResult =
        const ReminderScheduleResult.notRequired();
    final bool shouldAttemptSchedule = newTask.reminderEnabled &&
        newTask.reminderMode != ReminderMode.off &&
        newTask.reminderTime != null &&
        !newTask.completed;

    if (shouldAttemptSchedule) {
      if (newTask.reminderTime!.isAfter(now)) {
        scheduleResult = await _scheduleTaskReminder(newTask);
        if (scheduleResult.isScheduled) {
          if (newTask.status != TaskStatus.scheduled) {
            newTask = newTask.copyWith(status: TaskStatus.scheduled);
          }
        } else if (newTask.status == TaskStatus.scheduled) {
          newTask = newTask.copyWith(status: TaskStatus.waiting);
        }
      } else {
        scheduleResult = const ReminderScheduleResult(
          status: ReminderScheduleStatus.pastReminderTime,
          exactAlarmGranted: true,
          notificationsEnabled: true,
          errorMessage: 'Reminder time is in the past.',
        );
        if (newTask.status == TaskStatus.scheduled) {
          newTask = newTask.copyWith(status: TaskStatus.waiting);
        }
      }
    } else if (!newTask.completed && newTask.status == TaskStatus.scheduled) {
      newTask = newTask.copyWith(status: TaskStatus.waiting);
    }
    _lastScheduleResult = scheduleResult;

    try {
      await _repository.insertTask(newTask);
    } catch (_) {
      if (scheduleResult.isScheduled) {
        await _scheduler.cancelReminder(newTask.notificationId);
      }
      rethrow;
    }
    _tasks.insert(0, newTask);

    _eventController.add(TaskCreatedEvent(
      eventId: _uuid.v4(),
      task: newTask,
      timestamp: now,
    ));

    return newTask;
  }

  Future<TaskItem> updateTask(TaskItem updatedTask) {
    _checkReady();
    _checkNoRestoreInProgressSync();
    return _runWithBackupLockAndSerial(
      checkReadyBeforeLock: true,
      action: () async {
        _checkReady();
        await _checkNoRestoreInProgress();
        return _updateTaskLocked(updatedTask);
      },
    );
  }

  Future<TaskItem> _updateTaskLocked(TaskItem updatedTask) async {
    final index = _tasks.indexWhere((t) => t.id == updatedTask.id);
    if (index == -1) {
      throw ArgumentError('Task with ID ${updatedTask.id} not found.');
    }

    final oldTask = _tasks[index];
    final now = _clock.now;

    // Normalize date and time fields to UTC
    final normalizedDueDate = updatedTask.dueDate.toUtc();
    final normalizedStartTime = updatedTask.startTime?.toUtc();
    final normalizedEndTime = updatedTask.endTime?.toUtc();
    final normalizedReminderTime = updatedTask.reminderTime?.toUtc();

    final bool hasFutureReminder = updatedTask.reminderEnabled &&
        updatedTask.reminderMode != ReminderMode.off &&
        normalizedReminderTime != null &&
        !updatedTask.completed &&
        normalizedReminderTime.isAfter(now);

    // If task was missed, but rescheduled into the future, restore to scheduled/waiting
    var resolvedStatus = updatedTask.status;
    if (oldTask.status == TaskStatus.missed &&
        updatedTask.status == TaskStatus.missed &&
        !updatedTask.completed) {
      final isFutureDue = normalizedDueDate.isAfter(now);
      if (hasFutureReminder || isFutureDue) {
        resolvedStatus =
            hasFutureReminder ? TaskStatus.scheduled : TaskStatus.waiting;
      }
    }

    // Validate state machine transition before scheduling
    if (!oldTask.status.canTransitionTo(resolvedStatus)) {
      throw InvalidStateTransitionException(oldTask.status, resolvedStatus);
    }

    var finalUpdatedTask = updatedTask.copyWith(
      dueDate: normalizedDueDate,
      startTime: normalizedStartTime,
      endTime: normalizedEndTime,
      reminderTime: normalizedReminderTime,
      status: resolvedStatus,
      updatedAt: now,
    );

    // Reschedule or cancel reminder if completed, reopened, time/mode changed,
    // or retrying a previously unscheduled waiting task with an active future reminder.
    final wasCompleted = !oldTask.completed && finalUpdatedTask.completed;
    final wasReopened = oldTask.completed && !finalUpdatedTask.completed;
    final timeChanged = oldTask.reminderTime != finalUpdatedTask.reminderTime ||
        oldTask.dueDate != finalUpdatedTask.dueDate ||
        oldTask.reminderEnabled != finalUpdatedTask.reminderEnabled ||
        oldTask.reminderMode != finalUpdatedTask.reminderMode;
    final retryPendingSchedule = !finalUpdatedTask.completed &&
        oldTask.status == TaskStatus.waiting &&
        finalUpdatedTask.status == TaskStatus.scheduled &&
        hasFutureReminder;

    ReminderScheduleResult scheduleResult =
        const ReminderScheduleResult.notRequired();

    if (wasCompleted || wasReopened || timeChanged || retryPendingSchedule) {
      if (finalUpdatedTask.reminderEnabled &&
          finalUpdatedTask.reminderMode != ReminderMode.off &&
          finalUpdatedTask.reminderTime != null &&
          !finalUpdatedTask.completed) {
        if (finalUpdatedTask.reminderTime!.isAfter(now)) {
          scheduleResult = await _scheduleTaskReminder(
            finalUpdatedTask,
            preserveExistingOnFailure: true,
          );
          if (!scheduleResult.isScheduled &&
              finalUpdatedTask.status == TaskStatus.scheduled) {
            finalUpdatedTask =
                finalUpdatedTask.copyWith(status: TaskStatus.waiting);
          }
          if (scheduleResult.isScheduled &&
              oldTask.notificationId != finalUpdatedTask.notificationId) {
            await _scheduler.cancelReminder(oldTask.notificationId);
          }
        } else {
          await _scheduler.cancelReminder(oldTask.notificationId);
          scheduleResult = const ReminderScheduleResult(
            status: ReminderScheduleStatus.pastReminderTime,
            exactAlarmGranted: true,
            notificationsEnabled: true,
            errorMessage: 'Reminder time is in the past.',
          );
          if (finalUpdatedTask.status == TaskStatus.scheduled) {
            finalUpdatedTask =
                finalUpdatedTask.copyWith(status: TaskStatus.waiting);
          }
        }
      } else {
        await _scheduler.cancelReminder(oldTask.notificationId);
        if (!finalUpdatedTask.completed &&
            finalUpdatedTask.status == TaskStatus.scheduled) {
          finalUpdatedTask =
              finalUpdatedTask.copyWith(status: TaskStatus.waiting);
        }
      }
    } else if (!finalUpdatedTask.completed &&
        finalUpdatedTask.status == TaskStatus.scheduled &&
        (!finalUpdatedTask.reminderEnabled ||
            finalUpdatedTask.reminderMode == ReminderMode.off ||
            finalUpdatedTask.reminderTime == null ||
            !finalUpdatedTask.reminderTime!.isAfter(now))) {
      await _scheduler.cancelReminder(oldTask.notificationId);
      finalUpdatedTask = finalUpdatedTask.copyWith(status: TaskStatus.waiting);
      if (finalUpdatedTask.reminderEnabled &&
          finalUpdatedTask.reminderMode != ReminderMode.off &&
          finalUpdatedTask.reminderTime != null &&
          !finalUpdatedTask.reminderTime!.isAfter(now)) {
        scheduleResult = const ReminderScheduleResult(
          status: ReminderScheduleStatus.pastReminderTime,
          exactAlarmGranted: true,
          notificationsEnabled: true,
          errorMessage: 'Reminder time is in the past.',
        );
      }
    }

    _lastScheduleResult = scheduleResult;

    _tasks[index] = finalUpdatedTask;
    await _repository.updateTask(finalUpdatedTask);

    _eventController.add(TaskUpdatedEvent(
      eventId: _uuid.v4(),
      oldTask: oldTask,
      newTask: finalUpdatedTask,
      timestamp: now,
    ));

    return finalUpdatedTask;
  }

  Future<TaskItem> toggleCompletion(String id) {
    _checkReady();
    _checkNoRestoreInProgressSync();
    return _runWithBackupLockAndSerial(
      checkReadyBeforeLock: true,
      action: () async {
        _checkReady();
        await _checkNoRestoreInProgress();
        return _toggleCompletionLocked(id);
      },
    );
  }

  Future<TaskItem> _toggleCompletionLocked(String id) async {
    final index = _tasks.indexWhere((t) => t.id == id);
    if (index == -1) {
      throw ArgumentError('Task with ID $id not found.');
    }

    final oldTask = _tasks[index];
    final now = _clock.now;

    // If completing an active recurring task: roll forward reminderTime and record completion in-place
    final bool isRecurring = (oldTask.recurrence != null ||
            oldTask.repeatRule != RepeatRule.none) &&
        oldTask.isRecurring;

    if (!oldTask.completed && isRecurring) {
      final localNow = now.toLocal();
      final dateStr =
          '${localNow.year}-${localNow.month.toString().padLeft(2, '0')}-${localNow.day.toString().padLeft(2, '0')}';
      final updatedCompletedDates = List<String>.from(oldTask.completedDates);
      if (!updatedCompletedDates.contains(dateStr)) {
        updatedCompletedDates.add(dateStr);
      }

      final seriesId = oldTask.recurringSeriesId ?? _uuid.v4();
      final seriesCount =
          _tasks.where((t) => t.recurringSeriesId == seriesId).length;

      final rule = oldTask.recurrence ??
          (oldTask.repeatRule == RepeatRule.weekly
              ? const RecurrenceRule(type: RecurrenceType.weekly)
              : oldTask.repeatRule == RepeatRule.monthly
                  ? const RecurrenceRule(type: RecurrenceType.monthly)
                  : const RecurrenceRule(type: RecurrenceType.daily));

      final nextReminder = oldTask.reminderTime != null
          ? RecurrenceCalculator.nextOccurrence(
              oldTask.reminderTime!,
              rule,
              after: now,
              currentOccurrenceCount: seriesCount,
            )
          : null;

      final rolledTask = oldTask.copyWith(
        reminderTime: nextReminder,
        status: TaskStatus.waiting,
        completedDates: updatedCompletedDates,
        updatedAt: now,
        recurringSeriesId: seriesId,
      );

      _tasks[index] = rolledTask;
      await _repository.updateTask(rolledTask);

      await _scheduler.cancelReminder(oldTask.notificationId);
      if (rolledTask.reminderEnabled &&
          rolledTask.reminderTime != null &&
          rolledTask.reminderTime!.isAfter(now)) {
        _lastScheduleResult = await _scheduleTaskReminder(rolledTask);
      } else {
        _lastScheduleResult = const ReminderScheduleResult.notRequired();
      }

      _eventController.add(TaskCompletedEvent(
        eventId: _uuid.v4(),
        task: rolledTask,
        timestamp: now,
      ));
      return rolledTask;
    }

    final TaskStatus newStatus =
        oldTask.completed ? TaskStatus.waiting : TaskStatus.completed;
    final DateTime? newCompletedAt =
        newStatus == TaskStatus.completed ? now : null;

    final seriesId = oldTask.isRecurring
        ? (oldTask.recurringSeriesId ?? _uuid.v4())
        : oldTask.recurringSeriesId;

    final updatedTask = oldTask.copyWith(
      status: newStatus,
      completedAt: newCompletedAt,
      clearCompletedAt: newCompletedAt == null,
      updatedAt: now,
      recurringSeriesId: seriesId,
    );

    _tasks[index] = updatedTask;
    await _repository.updateTask(updatedTask);

    if (updatedTask.completed) {
      await _scheduler.cancelReminder(updatedTask.notificationId);
      _lastScheduleResult = const ReminderScheduleResult.notRequired();
    } else if (updatedTask.reminderEnabled &&
        updatedTask.reminderTime != null &&
        updatedTask.reminderTime!.isAfter(now)) {
      _lastScheduleResult = await _scheduleTaskReminder(updatedTask);
    } else {
      _lastScheduleResult = const ReminderScheduleResult.notRequired();
    }

    _eventController.add(TaskCompletedEvent(
      eventId: _uuid.v4(),
      task: updatedTask,
      timestamp: now,
    ));

    return updatedTask;
  }

  /// Generates the next occurrence for a recurring task if not already generated
  Future<TaskItem?> _generateNextOccurrence(
      TaskItem completedTask, DateTime now) async {
    if (!completedTask.isRecurring || completedTask.recurrence == null) {
      return null;
    }

    final seriesId = completedTask.recurringSeriesId ?? _uuid.v4();

    // Idempotency check: Ensure no active non-completed task exists in this recurring series
    final hasActiveChild = _tasks.any((t) =>
        !t.completed &&
        t.id != completedTask.id &&
        t.recurringSeriesId == seriesId);

    if (hasActiveChild) {
      return null;
    }

    final seriesCount =
        _tasks.where((t) => t.recurringSeriesId == seriesId).length;

    final nextDueDate = RecurrenceCalculator.nextOccurrence(
      completedTask.dueDate,
      completedTask.recurrence!,
      after: now,
      currentOccurrenceCount: seriesCount,
    );

    if (nextDueDate == null) {
      return null;
    }

    DateTime? nextReminderTime;
    if (completedTask.reminderTime != null) {
      nextReminderTime = RecurrenceCalculator.nextOccurrence(
        completedTask.reminderTime!,
        completedTask.recurrence!,
        after: now,
        currentOccurrenceCount: seriesCount,
      );
    }

    final String nextId = _uuid.v4();
    final int nextNotificationId =
        await _repository.generateUniqueNotificationId();

    final nextTask = completedTask.copyWith(
      id: nextId,
      status: TaskStatus.waiting,
      completed: false,
      createdAt: now,
      updatedAt: now,
      completedAt: null,
      clearCompletedAt: true,
      dueDate: nextDueDate,
      reminderTime: nextReminderTime,
      reminderEnabled: nextReminderTime != null,
      notificationId: nextNotificationId,
      recurringSeriesId: seriesId,
    );

    _tasks.insert(0, nextTask);
    await _repository.insertTask(nextTask);

    if (nextTask.reminderEnabled &&
        nextTask.reminderTime != null &&
        nextTask.reminderTime!.isAfter(now)) {
      _lastScheduleResult = await _scheduleTaskReminder(nextTask);
    }

    _eventController.add(TaskCreatedEvent(
      eventId: _uuid.v4(),
      task: nextTask,
      timestamp: now,
    ));

    return nextTask;
  }

  Future<void> deleteTask(String id) {
    _checkReady();
    _checkNoRestoreInProgressSync();
    return _runWithBackupLockAndSerial(
      checkReadyBeforeLock: true,
      action: () async {
        _checkReady();
        await _checkNoRestoreInProgress();
        await _deleteTaskLocked(id);
      },
    );
  }

  Future<void> _deleteTaskLocked(String id) async {
    final index = _tasks.indexWhere((t) => t.id == id);
    if (index == -1) return;

    final removedTask = _tasks.removeAt(index);
    final now = _clock.now;

    await _repository.deleteTask(id);
    await _scheduler.cancelReminder(removedTask.notificationId);

    _eventController.add(TaskDeletedEvent(
      eventId: _uuid.v4(),
      taskId: id,
      notificationId: removedTask.notificationId,
      timestamp: now,
    ));
  }

  Future<TaskItem> snoozeTask(String id, Duration snoozeDuration) {
    _checkReady();
    _checkNoRestoreInProgressSync();
    return _runWithBackupLockAndSerial(
      checkReadyBeforeLock: true,
      action: () async {
        _checkReady();
        await _checkNoRestoreInProgress();
        return _snoozeTaskLocked(id, snoozeDuration);
      },
    );
  }

  Future<TaskItem> _snoozeTaskLocked(String id, Duration snoozeDuration) async {
    final index = _tasks.indexWhere((t) => t.id == id);
    if (index == -1) {
      throw ArgumentError('Task with ID $id not found.');
    }

    final oldTask = _tasks[index];
    final now = _clock.now;
    final newReminderTime = now.add(snoozeDuration);

    final snoozedTask = oldTask.copyWith(
      status: TaskStatus.waiting,
      reminderEnabled: true,
      reminderTime: newReminderTime,
      updatedAt: now,
    );

    _tasks[index] = snoozedTask;
    await _repository.updateTask(snoozedTask);

    await _scheduler.cancelReminder(oldTask.notificationId);
    _lastScheduleResult = await _scheduleTaskReminder(snoozedTask);

    _eventController.add(ReminderSnoozedEvent(
      eventId: _uuid.v4(),
      task: snoozedTask,
      newReminderTime: newReminderTime,
      timestamp: now,
    ));

    return snoozedTask;
  }

  Future<void> dispose() async {
    _state = TaskEngineState.disposed;
    await _eventController.close();
  }
}
