import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../models/notification_action.dart';
import '../models/notification_payload.dart';
import '../models/notification_type.dart';
import '../models/reminder_schedule_result.dart';
import '../models/repeat_rule.dart';
import '../models/task_item.dart';
import '../models/task_status.dart';
import '../repositories/tasks_repository.dart';
import 'android_reminder_scheduler.dart';
import 'backup/backup_operation_lock.dart';
import 'backup/restore_engine.dart';
import 'clock_service.dart';
import 'database_exceptions.dart';
import 'database_service.dart';
import 'notification_id_manager.dart';
import 'reminder_scheduler.dart';
import 'session_manager.dart';
import 'task_engine.dart';

/// Top-level background isolate entry point required by flutter_local_notifications
@pragma('vm:entry-point')
void notificationTapBackground(
    NotificationResponse notificationResponse) async {
  WidgetsFlutterBinding.ensureInitialized();
  final future =
      NotificationActionHandler.handleBackgroundResponse(notificationResponse);
  NotificationActionHandler.lastBackgroundFuture = future;
  await future;
}

/// Diagnostic outcome status for background notification action processing.
enum BackgroundActionOutcomeStatus {
  executed,
  ignoredOpenAction,
  invalidPayload,
  unsupportedAction,
  missingSession,
  accountMismatch,
  restoreInProgress,
  restoreRollbackFailed,
  taskNotFound,
  duplicateOrNotActionable,
  exactAlarmDenied,
  schedulingFailed,
  databaseFailure,
  unexpectedError,
}

/// Structured outcome from [NotificationActionHandler.handleBackgroundResponseWithOutcome].
class BackgroundActionOutcome {
  final BackgroundActionOutcomeStatus status;
  final String? errorMessage;

  const BackgroundActionOutcome({
    required this.status,
    this.errorMessage,
  });

  bool get succeeded => status == BackgroundActionOutcomeStatus.executed;
}

/// Standalone handler managing notification actions and background execution adapters
class NotificationActionHandler {
  static final StreamController<NotificationPayload>
      _foregroundActionController =
      StreamController<NotificationPayload>.broadcast();

  static final StreamController<String> _backgroundSyncController =
      StreamController<String>.broadcast();

  static const String _dedupPrefsKey = 'bg_notif_action_dedup_v1';
  static const Duration _dedupWindow = Duration(minutes: 2);

  static NotificationPayload? _lastLaunchedPayload;
  static Future<void> _backgroundQueue = Future<void>.value();
  static final Map<String, Map<String, int>> _inMemoryDedup = {};

  static BackgroundActionOutcomeStatus? _lastBackgroundStatus;
  static String? _lastBackgroundError;

  @visibleForTesting
  static Future<void>? lastBackgroundFuture;

  @visibleForTesting
  static ClockService? clockOverride;

  @visibleForTesting
  static TasksRepository Function()? repositoryFactoryOverride;

  @visibleForTesting
  static ReminderScheduler Function()? schedulerFactoryOverride;

  @visibleForTesting
  static Directory? customDocumentsDirOverride;

  static BackgroundActionOutcomeStatus? get lastBackgroundStatus =>
      _lastBackgroundStatus;

  static String? get lastBackgroundError => _lastBackgroundError;

  /// Stream emitting task IDs whose SQLite state was updated by background actions.
  static Stream<String> get backgroundTaskSyncStream =>
      _backgroundSyncController.stream;

  static String? _lastForegroundDedupKey;
  static DateTime? _lastForegroundDedupAt;

  /// Resets static testability hooks and in-memory dedup state.
  @visibleForTesting
  static void resetForTesting() {
    _lastLaunchedPayload = null;
    _lastBackgroundStatus = null;
    _lastBackgroundError = null;
    lastBackgroundFuture = null;
    clockOverride = null;
    repositoryFactoryOverride = null;
    schedulerFactoryOverride = null;
    customDocumentsDirOverride = null;
    _backgroundQueue = Future<void>.value();
    _inMemoryDedup.clear();
    _lastForegroundDedupKey = null;
    _lastForegroundDedupAt = null;
  }

  /// Peeks the last launch payload without consuming it.
  static NotificationPayload? peekLastLaunchedPayload() =>
      _lastLaunchedPayload;

  /// Gets and consumes the last launch payload (useful for cold start launch handling).
  /// When [type] is specified, only consumes if the pending payload matches [type].
  static NotificationPayload? consumeLastLaunchedPayload({
    NotificationType? type,
  }) {
    final payload = _lastLaunchedPayload;
    if (payload == null) return null;
    if (type != null && payload.type != type) return null;
    _lastLaunchedPayload = null;
    return payload;
  }

  /// Stream emitting foreground payload taps for deep-linking
  static Stream<NotificationPayload> get foregroundStream =>
      _foregroundActionController.stream;

  /// Handles foreground notification taps
  static void handleForegroundResponse(NotificationResponse response) {
    final rawPayload = response.payload;
    final actionFromId = NotificationAction.fromString(response.actionId);

    var payload = NotificationPayload.tryDecode(rawPayload);
    if (payload != null && actionFromId != null) {
      payload = NotificationPayload(
        version: payload.version,
        type: payload.type,
        taskId: payload.taskId,
        noteId: payload.noteId,
        action: actionFromId,
        userId: payload.userId,
        notificationId: payload.notificationId,
      );
    } else if (payload == null &&
        response.actionId != null &&
        response.actionId!.isNotEmpty) {
      payload = NotificationPayload(
        taskId: response.actionId!,
        action: actionFromId ?? NotificationAction.open,
      );
    }

    if (payload == null) return;

    // Account ownership validation for user-scoped foreground payloads
    final activeUserId = SessionManager().activeUserId;
    if (payload.type == NotificationType.note) {
      if (payload.userId == null ||
          payload.userId!.isEmpty ||
          activeUserId == null ||
          activeUserId.isEmpty ||
          payload.userId != activeUserId) {
        return;
      }
    } else if (payload.userId != null &&
        payload.userId!.isNotEmpty &&
        activeUserId != null &&
        activeUserId.isNotEmpty &&
        payload.userId != activeUserId) {
      return;
    }

    // Duplicate tap protection
    final targetId = payload.type == NotificationType.note
        ? payload.targetNoteId
        : payload.taskId;
    final dedupKey =
        '${payload.type.toTypeString()}:$targetId:${payload.action?.toActionString() ?? 'open'}:${payload.notificationId ?? ''}';
    final now = DateTime.now();
    if (_lastForegroundDedupKey == dedupKey &&
        _lastForegroundDedupAt != null &&
        now.difference(_lastForegroundDedupAt!).inMilliseconds < 800) {
      return;
    }
    _lastForegroundDedupKey = dedupKey;
    _lastForegroundDedupAt = now;

    _lastLaunchedPayload = payload;
    if (kDebugMode) {
      debugPrint(
          'NOTIFICATION ACTION [Foreground]: ${payload.type.toTypeString()} $targetId, Action: ${payload.action?.toActionString()}');
    }
    _foregroundActionController.add(payload);
  }

  static Future<BackgroundActionOutcome> _enqueueBackground(
    Future<BackgroundActionOutcome> Function() work,
  ) {
    final completer = Completer<BackgroundActionOutcome>();
    _backgroundQueue = _backgroundQueue.then((_) async {
      try {
        completer.complete(await work());
      } catch (e) {
        completer.complete(
          BackgroundActionOutcome(
            status: BackgroundActionOutcomeStatus.unexpectedError,
            errorMessage: 'Unhandled background action failure: ${e.runtimeType}',
          ),
        );
      }
    });
    return completer.future;
  }

  /// Handles background notification action callbacks (runs in isolate when app is terminated/backgrounded)
  static Future<void> handleBackgroundResponse(
      NotificationResponse response) async {
    await handleBackgroundResponseWithOutcome(response);
  }

  /// Executes a background notification response sequentially and returns a
  /// structured diagnostic outcome without leaking sensitive user data.
  static Future<BackgroundActionOutcome> handleBackgroundResponseWithOutcome(
      NotificationResponse response) async {
    WidgetsFlutterBinding.ensureInitialized();

    final rawActionId = response.actionId?.trim();
    final actionFromId = NotificationAction.fromString(rawActionId);
    if (rawActionId != null &&
        rawActionId.isNotEmpty &&
        actionFromId == null) {
      const outcome = BackgroundActionOutcome(
        status: BackgroundActionOutcomeStatus.unsupportedAction,
        errorMessage: 'Unsupported notification action ID.',
      );
      _recordOutcome(outcome);
      debugPrint('NOTIFICATION ACTION [Background]: Unsupported action ID.');
      return outcome;
    }

    var payload = NotificationPayload.tryDecode(response.payload);
    if (payload != null && payload.type == NotificationType.note) {
      const outcome = BackgroundActionOutcome(
        status: BackgroundActionOutcomeStatus.invalidPayload,
        errorMessage: 'Note notifications cannot execute background task actions.',
      );
      _recordOutcome(outcome);
      return outcome;
    }
    if (payload != null && actionFromId != null) {
      payload = NotificationPayload(
        version: payload.version,
        type: payload.type,
        taskId: payload.taskId,
        noteId: payload.noteId,
        action: actionFromId,
        userId: payload.userId,
        notificationId: payload.notificationId,
      );
    }

    if (payload == null || payload.taskId.isEmpty) {
      const outcome = BackgroundActionOutcome(
        status: BackgroundActionOutcomeStatus.invalidPayload,
        errorMessage: 'Missing or invalid notification payload.',
      );
      _recordOutcome(outcome);
      debugPrint(
          'NOTIFICATION ACTION [Background]: Missing or invalid payload. Ignoring.');
      return outcome;
    }

    final action = payload.action ?? actionFromId ?? NotificationAction.open;

    // Only process background actions (Done / Snooze). Open action is handled when app comes to foreground.
    if (action == NotificationAction.open) {
      const outcome = BackgroundActionOutcome(
        status: BackgroundActionOutcomeStatus.ignoredOpenAction,
      );
      _recordOutcome(outcome);
      return outcome;
    }

    final outcome = await _enqueueBackground(
      () => _processBackgroundAction(
        payload!,
        action,
        responseNotificationId: response.id,
      ),
    );
    _recordOutcome(outcome);
    return outcome;
  }

  static void _recordOutcome(BackgroundActionOutcome outcome) {
    _lastBackgroundStatus = outcome.status;
    _lastBackgroundError = outcome.errorMessage;
  }

  static Future<BackgroundActionOutcome> _processBackgroundAction(
    NotificationPayload payload,
    NotificationAction action, {
    int? responseNotificationId,
  }) async {
    // 1. Reload persisted session identity from disk before touching SQLite.
    final sessionManager = SessionManager();
    String? activeUserId;
    bool isLoggedIn = false;
    try {
      await sessionManager.reload();
      activeUserId = sessionManager.activeUserId;
      isLoggedIn = sessionManager.isLoggedIn;
    } catch (e) {
      debugPrint(
          'NOTIFICATION ACTION [Background]: Session recovery failed (${e.runtimeType}).');
      return BackgroundActionOutcome(
        status: BackgroundActionOutcomeStatus.missingSession,
        errorMessage: 'Session recovery failed (${e.runtimeType}).',
      );
    }

    if (!isLoggedIn || activeUserId == null || activeUserId.isEmpty) {
      debugPrint(
          'NOTIFICATION ACTION [Background]: Missing active session; aborting safely.');
      return const BackgroundActionOutcome(
        status: BackgroundActionOutcomeStatus.missingSession,
        errorMessage: 'No active session available for background action.',
      );
    }

    if (payload.userId != null &&
        payload.userId!.isNotEmpty &&
        payload.userId != activeUserId) {
      debugPrint(
          'NOTIFICATION ACTION [Background]: Account mismatch; ignoring stale notification.');
      return const BackgroundActionOutcome(
        status: BackgroundActionOutcomeStatus.accountMismatch,
        errorMessage: 'Notification owner does not match active session.',
      );
    }

    final lock = BackupOperationLock();
    bool acquiredLock = false;
    try {
      acquiredLock = await lock.acquire(
        operation: 'background_notification_action',
        userId: activeUserId,
      );
    } catch (e) {
      debugPrint(
          'NOTIFICATION ACTION [Background]: Lock acquisition failed (${e.runtimeType}).');
      if (lock.isLocked) {
        return const BackgroundActionOutcome(
          status: BackgroundActionOutcomeStatus.restoreInProgress,
          errorMessage:
              'Backup or restore is currently in progress; action deferred.',
        );
      }
      return BackgroundActionOutcome(
        status: BackgroundActionOutcomeStatus.databaseFailure,
        errorMessage:
            'Coordination lock verification failed (${e.runtimeType}).',
      );
    }

    if (!acquiredLock) {
      debugPrint(
          'NOTIFICATION ACTION [Background]: Backup/restore lock is held; deferring action safely.');
      return const BackgroundActionOutcome(
        status: BackgroundActionOutcomeStatus.restoreInProgress,
        errorMessage:
            'Backup or restore is currently in progress; action deferred.',
      );
    }

    try {
      return await _processBackgroundActionLocked(
        payload,
        action,
        activeUserId: activeUserId,
        lock: lock,
        responseNotificationId: responseNotificationId,
      );
    } finally {
      if (acquiredLock) {
        await lock.release();
      }
    }
  }

  static Future<BackgroundActionOutcome> _processBackgroundActionLocked(
    NotificationPayload payload,
    NotificationAction action, {
    required String activeUserId,
    required BackupOperationLock lock,
    int? responseNotificationId,
  }) async {
    bool prefsPending = false;
    bool prefsRollbackFailed = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      prefsPending =
          prefs.getBool(RestoreEngine.recoveryPendingFlagKey(activeUserId)) ==
              true;
      prefsRollbackFailed =
          prefs.getBool(RestoreEngine.rollbackFailedFlagKey(activeUserId)) ==
              true;
    } catch (_) {}

    if (prefsRollbackFailed) {
      return const BackgroundActionOutcome(
        status: BackgroundActionOutcomeStatus.restoreRollbackFailed,
        errorMessage:
            'Previous restore rollback failed; background task actions are blocked until recovery completes.',
      );
    }

    Directory? docsDir = customDocumentsDirOverride;
    if (docsDir == null) {
      try {
        docsDir = await getApplicationDocumentsDirectory();
      } on MissingPluginException {
        if (prefsPending) {
          return const BackgroundActionOutcome(
            status: BackgroundActionOutcomeStatus.databaseFailure,
            errorMessage:
                'Recovery pending flag is set, but documents directory is unavailable.',
          );
        }
      } on UnimplementedError {
        if (prefsPending) {
          return const BackgroundActionOutcome(
            status: BackgroundActionOutcomeStatus.databaseFailure,
            errorMessage:
                'Recovery pending flag is set, but documents directory is unavailable.',
          );
        }
      } catch (e) {
        return BackgroundActionOutcome(
          status: BackgroundActionOutcomeStatus.databaseFailure,
          errorMessage: 'Documents directory resolution failed (${e.runtimeType}).',
        );
      }
    }

    bool hasPendingJournal = false;
    if (docsDir != null) {
      final rollbackMarker = File(
        RestoreEngine.rollbackFailedMarkerPathForUser(docsDir.path, activeUserId),
      );
      if (rollbackMarker.existsSync()) {
        return const BackgroundActionOutcome(
          status: BackgroundActionOutcomeStatus.restoreRollbackFailed,
          errorMessage:
              'Previous restore rollback failed; background task actions are blocked until recovery completes.',
        );
      }

      final journalFile = File(
        RestoreEngine.recoveryJournalPathForUser(docsDir.path, activeUserId),
      );
      final bakFile = File('${journalFile.path}.bak');
      hasPendingJournal = journalFile.existsSync() || bakFile.existsSync();
      if (prefsPending && !hasPendingJournal) {
        return const BackgroundActionOutcome(
          status: BackgroundActionOutcomeStatus.databaseFailure,
          errorMessage:
              'Inconsistent restore recovery state: pending flag is set, but recovery journal is missing.',
        );
      }
    } else if (prefsPending) {
      return const BackgroundActionOutcome(
        status: BackgroundActionOutcomeStatus.databaseFailure,
        errorMessage:
            'Recovery pending flag is set, but documents directory could not be verified.',
      );
    }

    // 2. Initialize FFI if running on desktop test/runtime targets.
    try {
      if (!kIsWeb &&
          (defaultTargetPlatform == TargetPlatform.windows ||
              defaultTargetPlatform == TargetPlatform.linux)) {
        sqfliteFfiInit();
        databaseFactory = databaseFactoryFfi;
      }
    } catch (e) {
      debugPrint(
          'NOTIFICATION ACTION [Background]: SQLite FFI setup failed (${e.runtimeType}).');
      return BackgroundActionOutcome(
        status: BackgroundActionOutcomeStatus.databaseFailure,
        errorMessage: 'SQLite FFI setup failed (${e.runtimeType}).',
      );
    }

    // 3. Initialize repository / database cleanly before creating TaskEngine.
    late final TasksRepository repo;
    if (repositoryFactoryOverride != null) {
      try {
        repo = repositoryFactoryOverride!();
      } catch (e) {
        debugPrint(
            'NOTIFICATION ACTION [Background]: Repository initialization failed (${e.runtimeType}).');
        return BackgroundActionOutcome(
          status: BackgroundActionOutcomeStatus.databaseFailure,
          errorMessage:
              'Repository initialization failed (${e.runtimeType}).',
        );
      }
    } else {
      try {
        await DatabaseService.instance.database;
        repo = SqliteTasksRepository(dbService: DatabaseService.instance);
      } catch (e) {
        debugPrint(
            'NOTIFICATION ACTION [Background]: Database initialization failed (${e.runtimeType}).');
        return BackgroundActionOutcome(
          status: BackgroundActionOutcomeStatus.databaseFailure,
          errorMessage: 'Database initialization failed (${e.runtimeType}).',
        );
      }
    }

    final scheduler =
        schedulerFactoryOverride?.call() ?? AndroidReminderScheduler();
    final engine = TaskEngine(
      repository: repo,
      clock: clockOverride ?? const SystemClock(),
      scheduler: scheduler,
      backupLock: lock,
      customDocumentsDir: docsDir,
      allowBackgroundActionLock: true,
    );

    try {
      if (hasPendingJournal) {
        await engine.initialize();
      } else {
        await engine.initializeForBackground();
      }
    } on RestoreRollbackFailedException catch (e) {
      return BackgroundActionOutcome(
        status: BackgroundActionOutcomeStatus.restoreRollbackFailed,
        errorMessage: e.message,
      );
    } on RestoreRecoveryException catch (e) {
      return BackgroundActionOutcome(
        status: BackgroundActionOutcomeStatus.databaseFailure,
        errorMessage: e.message,
      );
    } on OwnershipException {
      debugPrint(
          'NOTIFICATION ACTION [Background]: Session ownership validation failed.');
      return const BackgroundActionOutcome(
        status: BackgroundActionOutcomeStatus.missingSession,
        errorMessage: 'Session ownership validation failed.',
      );
    } catch (e) {
      debugPrint(
          'NOTIFICATION ACTION [Background]: Engine initialization failed (${e.runtimeType}).');
      return BackgroundActionOutcome(
        status: BackgroundActionOutcomeStatus.databaseFailure,
        errorMessage: 'TaskEngine initialization failed (${e.runtimeType}).',
      );
    }

    try {
      final outcome = await _executeWithOutcome(
        engine,
        payload.taskId,
        action,
        activeUserId: activeUserId,
        responseNotificationId: responseNotificationId,
        payloadNotificationId: payload.notificationId,
      );
      if (outcome.succeeded) {
        _backgroundSyncController.add(payload.taskId);
      }
      return outcome;
    } on OwnershipException {
      debugPrint(
          'NOTIFICATION ACTION [Background]: Ownership violation rejected.');
      return const BackgroundActionOutcome(
        status: BackgroundActionOutcomeStatus.accountMismatch,
        errorMessage: 'Task ownership validation failed.',
      );
    } catch (e) {
      debugPrint(
          'NOTIFICATION ACTION [Background]: Unexpected failure (${e.runtimeType}).');
      return BackgroundActionOutcome(
        status: BackgroundActionOutcomeStatus.unexpectedError,
        errorMessage: 'Background execution failed (${e.runtimeType}).',
      );
    }
  }

  /// Pure state-based idempotent action execution logic
  static Future<bool> executeActionWithIdempotency(
    TaskEngine engine,
    String taskId,
    NotificationAction action, {
    Duration snoozeDuration = const Duration(minutes: 15),
  }) async {
    final outcome = await _executeWithOutcome(
      engine,
      taskId,
      action,
      snoozeDuration: snoozeDuration,
    );
    _recordOutcome(outcome);
    return outcome.succeeded;
  }

  static Future<BackgroundActionOutcome> _executeWithOutcome(
    TaskEngine engine,
    String taskId,
    NotificationAction action, {
    Duration snoozeDuration = const Duration(minutes: 15),
    String? activeUserId,
    int? responseNotificationId,
    int? payloadNotificationId,
  }) async {
    final task = engine.getTaskById(taskId);
    if (task == null) {
      if (kDebugMode) {
        debugPrint(
            'NOTIFICATION ACTION [Idempotency Guard]: Task $taskId not found for active user. Skipping.');
      }
      return const BackgroundActionOutcome(
        status: BackgroundActionOutcomeStatus.taskNotFound,
        errorMessage: 'Task not found for active user.',
      );
    }

    if (activeUserId != null &&
        task.userId != null &&
        task.userId!.isNotEmpty &&
        task.userId != activeUserId) {
      return const BackgroundActionOutcome(
        status: BackgroundActionOutcomeStatus.accountMismatch,
        errorMessage: 'Task ownership validation failed.',
      );
    }

    if (responseNotificationId != null) {
      final resolvedResponseId =
          NotificationIdManager.resolveBaseId(responseNotificationId);
      if (resolvedResponseId <= 0 ||
          resolvedResponseId != task.notificationId) {
        return const BackgroundActionOutcome(
          status: BackgroundActionOutcomeStatus.duplicateOrNotActionable,
          errorMessage: 'Notification ID does not match active task.',
        );
      }
    }

    if (payloadNotificationId != null) {
      final resolvedPayloadId =
          NotificationIdManager.resolveBaseId(payloadNotificationId);
      if (resolvedPayloadId <= 0 || resolvedPayloadId != task.notificationId) {
        return const BackgroundActionOutcome(
          status: BackgroundActionOutcomeStatus.duplicateOrNotActionable,
          errorMessage: 'Payload notification ID does not match active task.',
        );
      }
    }

    final now = engine.clock.now;

    switch (action) {
      case NotificationAction.done:
        if (task.completed || task.status == TaskStatus.completed) {
          if (kDebugMode) {
            debugPrint(
                'NOTIFICATION ACTION [Idempotency Guard]: Task $taskId already completed. Skipping.');
          }
          return const BackgroundActionOutcome(
            status: BackgroundActionOutcomeStatus.duplicateOrNotActionable,
          );
        }

        final bool isRecurring = (task.recurrence != null ||
                task.repeatRule != RepeatRule.none) &&
            task.isRecurring;
        if (isRecurring) {
          final localNow = now.toLocal();
          final todayStr =
              '${localNow.year}-${localNow.month.toString().padLeft(2, '0')}-${localNow.day.toString().padLeft(2, '0')}';
          final alreadyCompletedToday =
              task.completedDates.contains(todayStr) &&
                  task.reminderTime != null &&
                  task.reminderTime!.isAfter(now);
          final isDuplicate = alreadyCompletedToday ||
              await _isRecentDuplicate(
                task: task,
                action: action,
                now: now,
              );
          if (isDuplicate) {
            if (kDebugMode) {
              debugPrint(
                  'NOTIFICATION ACTION [Idempotency Guard]: Recurring task $taskId already completed for current occurrence. Skipping.');
            }
            return const BackgroundActionOutcome(
              status: BackgroundActionOutcomeStatus.duplicateOrNotActionable,
            );
          }
        }

        final updatedTask = await engine.toggleCompletion(taskId);
        await _recordDedupExecution(
          task: updatedTask,
          action: action,
          now: now,
        );

        final schedResult = engine.lastScheduleResult;
        if (isRecurring &&
            updatedTask.reminderEnabled &&
            updatedTask.reminderTime != null &&
            updatedTask.reminderTime!.isAfter(now) &&
            schedResult != null &&
            !schedResult.isScheduled) {
          final status = schedResult.status ==
                  ReminderScheduleStatus.exactAlarmPermissionDenied
              ? BackgroundActionOutcomeStatus.exactAlarmDenied
              : BackgroundActionOutcomeStatus.schedulingFailed;
          debugPrint(
              'NOTIFICATION ACTION [Background]: Recurring task $taskId completion persisted, but next occurrence scheduling failed ($status).');
          return BackgroundActionOutcome(
            status: status,
            errorMessage: schedResult.errorMessage ??
                'Next recurring reminder scheduling failed.',
          );
        }

        if (kDebugMode) {
          debugPrint(
              'NOTIFICATION ACTION [Execution]: Task $taskId marked done.');
        }
        return const BackgroundActionOutcome(
          status: BackgroundActionOutcomeStatus.executed,
        );

      case NotificationAction.snooze:
        if (task.completed ||
            task.status == TaskStatus.completed ||
            task.status == TaskStatus.archived ||
            task.status == TaskStatus.cancelled ||
            task.isDeleted) {
          if (kDebugMode) {
            debugPrint(
                'NOTIFICATION ACTION [Idempotency Guard]: Task $taskId cannot be snoozed in state ${task.status}. Skipping.');
          }
          return const BackgroundActionOutcome(
            status: BackgroundActionOutcomeStatus.duplicateOrNotActionable,
          );
        }

        final duplicateSnooze = task.reminderTime != null &&
            task.reminderTime!.isAfter(now) &&
            await _isRecentDuplicate(
              task: task,
              action: action,
              now: now,
            );
        if (duplicateSnooze) {
          if (kDebugMode) {
            debugPrint(
                'NOTIFICATION ACTION [Idempotency Guard]: Duplicate snooze for task $taskId ignored.');
          }
          return const BackgroundActionOutcome(
            status: BackgroundActionOutcomeStatus.duplicateOrNotActionable,
          );
        }

        final snoozedTask = await engine.snoozeTask(taskId, snoozeDuration);
        final schedResult = engine.lastScheduleResult;
        if (schedResult != null && !schedResult.isScheduled) {
          final status = schedResult.status ==
                  ReminderScheduleStatus.exactAlarmPermissionDenied
              ? BackgroundActionOutcomeStatus.exactAlarmDenied
              : BackgroundActionOutcomeStatus.schedulingFailed;
          debugPrint(
              'NOTIFICATION ACTION [Background]: Snooze persisted for task $taskId, but exact alarm scheduling failed ($status).');
          return BackgroundActionOutcome(
            status: status,
            errorMessage:
                schedResult.errorMessage ?? 'Exact reminder scheduling failed.',
          );
        }

        await _recordDedupExecution(
          task: snoozedTask,
          action: action,
          now: now,
        );

        if (kDebugMode) {
          debugPrint(
              'NOTIFICATION ACTION [Execution]: Task $taskId snoozed for $snoozeDuration.');
        }
        return const BackgroundActionOutcome(
          status: BackgroundActionOutcomeStatus.executed,
        );

      case NotificationAction.open:
        return const BackgroundActionOutcome(
          status: BackgroundActionOutcomeStatus.ignoredOpenAction,
        );
    }
  }

  static String _dedupKey(TaskItem task, NotificationAction action) =>
      '${task.userId}|${task.id}|${action.toActionString()}';

  static Future<bool> _isRecentDuplicate({
    required TaskItem task,
    required NotificationAction action,
    required DateTime now,
  }) async {
    final key = _dedupKey(task, action);
    final taskReminderMs =
        task.reminderTime?.toUtc().millisecondsSinceEpoch ?? -1;

    Map<String, int>? record = _inMemoryDedup[key];
    if (record == null) {
      final prefsMap = await _readDedupPrefs();
      record = prefsMap[key];
    }
    if (record == null) return false;

    final recordedReminderMs = record['reminderTimeMs'];
    final recordedAtMs = record['recordedAtMs'];
    if (recordedReminderMs == null || recordedAtMs == null) return false;
    if (recordedReminderMs != taskReminderMs) return false;

    final recordedAt =
        DateTime.fromMillisecondsSinceEpoch(recordedAtMs, isUtc: true);
    return now.difference(recordedAt).abs() < _dedupWindow;
  }

  static Future<void> _recordDedupExecution({
    required TaskItem task,
    required NotificationAction action,
    required DateTime now,
  }) async {
    final key = _dedupKey(task, action);
    final entry = <String, int>{
      'reminderTimeMs':
          task.reminderTime?.toUtc().millisecondsSinceEpoch ?? -1,
      'recordedAtMs': now.toUtc().millisecondsSinceEpoch,
    };
    _inMemoryDedup[key] = entry;
    await _writeDedupPrefs(key, entry, now.toUtc());
  }

  static Future<Map<String, Map<String, int>>> _readDedupPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final raw = prefs.getString(_dedupPrefsKey);
      if (raw == null || raw.isEmpty) return {};
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      final result = <String, Map<String, int>>{};
      for (final entry in decoded.entries) {
        final v = entry.value;
        if (v is Map &&
            v['reminderTimeMs'] is int &&
            v['recordedAtMs'] is int) {
          result[entry.key.toString()] = {
            'reminderTimeMs': v['reminderTimeMs'] as int,
            'recordedAtMs': v['recordedAtMs'] as int,
          };
        }
      }
      return result;
    } catch (_) {
      return {};
    }
  }

  static Future<void> _writeDedupPrefs(
    String key,
    Map<String, int> entry,
    DateTime nowUtc,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final existing = await _readDedupPrefs();
      final cutoffMs = nowUtc.subtract(_dedupWindow).millisecondsSinceEpoch;
      existing.removeWhere(
          (_, v) => (v['recordedAtMs'] ?? 0) < cutoffMs);
      existing[key] = entry;
      await prefs.setString(_dedupPrefsKey, jsonEncode(existing));
    } catch (_) {
      // Pure unit tests may run without SharedPreferences channel; in-memory dedup remains active.
    }
  }
}
