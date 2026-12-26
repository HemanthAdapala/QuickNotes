import 'dart:async';
import 'package:flutter/material.dart';
import '../models/task_item.dart';
import '../models/reminder_mode.dart';
import '../models/reminder_schedule_result.dart';
import '../models/task_status.dart';
import '../models/notification_action.dart';
import '../models/notification_type.dart';
import '../services/notification_action_handler.dart';
import '../models/repeat_rule.dart';
import '../models/recurrence_rule.dart';
import '../models/task_engine_state.dart';
import '../services/backup/backup_operation_lock.dart';
import '../services/reminder_scheduler.dart';
import '../services/task_engine.dart';
import '../repositories/tasks_repository.dart';
import '../services/session_manager.dart';
import '../services/widget_data_adapter.dart';
import '../services/recurrence_calculator.dart';

class TasksProvider with ChangeNotifier, WidgetsBindingObserver {
  final TaskEngine _engine;
  StreamSubscription? _eventSubscription;
  Future<void>? _initFuture;
  bool _isLoading = false;
  ReminderPermissionStatus? _lastPermissionStatus;

  TasksProvider({TaskEngine? engine, TasksRepository? tasksRepository})
      : _engine = engine ?? TaskEngine(repository: tasksRepository) {
    WidgetsBinding.instance.addObserver(this);
    _initFuture = _initEngine();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      final sessionManager = SessionManager();
      if (sessionManager.isInitialized && !sessionManager.isLoggedIn) {
        return;
      }
      final lock = BackupOperationLock();
      if (lock.isLocked && !lock.isInRestoreCompletionCallback) {
        return;
      }
      refresh();
    }
  }

  Future<void> refresh() async {
    final lock = BackupOperationLock();
    if (lock.isLocked && !lock.isInRestoreCompletionCallback) {
      return;
    }
    await _ensureEngineReady();
    await _engine.reloadFromRepository();
    await _refreshPermissionStatusSilent();
    _updateWidgetData();
    notifyListeners();
  }

  Future<void> _refreshPermissionStatusSilent() async {
    final scheduler = _engine.scheduler;
    if (scheduler is DetailedReminderScheduler) {
      try {
        _lastPermissionStatus = await scheduler.checkPermissionStatus();
      } catch (_) {}
    } else {
      _lastPermissionStatus = const ReminderPermissionStatus(
        notificationsEnabled: true,
        exactAlarmsAllowed: true,
      );
    }
  }

  Future<ReminderPermissionStatus> checkReminderPermissions() async {
    await _refreshPermissionStatusSilent();
    final status = _lastPermissionStatus ??
        const ReminderPermissionStatus(
          notificationsEnabled: true,
          exactAlarmsAllowed: true,
        );
    notifyListeners();
    return status;
  }

  Future<bool> requestNotificationPermission() async {
    final scheduler = _engine.scheduler;
    if (scheduler is! DetailedReminderScheduler) return true;
    final granted = await scheduler.requestNotificationPermission();
    await _refreshPermissionStatusSilent();
    if (granted && _engine.state == TaskEngineState.ready) {
      await _engine.reconcileAlarmsWithScheduler();
      _updateWidgetData();
    }
    notifyListeners();
    return granted;
  }

  Future<bool> requestExactAlarmPermission() async {
    final scheduler = _engine.scheduler;
    if (scheduler is! DetailedReminderScheduler) return true;
    final granted = await scheduler.requestExactAlarmPermission();
    await _refreshPermissionStatusSilent();
    if (granted && _engine.state == TaskEngineState.ready) {
      await _engine.reconcileAlarmsWithScheduler();
      _updateWidgetData();
    }
    notifyListeners();
    return granted;
  }

  /// Cancels all scheduled task reminder alarms for the active user prior to
  /// clearing state on account switch or sign-out.
  Future<void> cancelAllScheduledReminders() async {
    for (final task in List<TaskItem>.from(_engine.tasks)) {
      try {
        await _engine.scheduler.cancelReminder(task.notificationId);
      } catch (_) {}
    }
  }

  /// Clears all user-scoped task state, resets [_initFuture] so the next
  /// session re-initializes from SQLite cleanly, and clears widget snapshots.
  Future<void> clearLocalState() async {
    await _eventSubscription?.cancel();
    _eventSubscription = null;
    _initFuture = null;
    _isLoading = false;
    _highlightedTaskId = null;
    _lastPermissionStatus = null;
    await _engine.clearLocalState();
    await WidgetDataAdapter.instance
        .clearSnapshot()
        .timeout(const Duration(milliseconds: 500), onTimeout: () => false);
    notifyListeners();
  }

  void _updateWidgetData() {
    try {
      WidgetDataAdapter.instance.sync(tasks: _engine.tasks);
    } catch (e) {
      debugPrint('Error updating widget data in TasksProvider: $e');
    }
  }

  TaskEngine get engine => _engine;
  List<TaskItem> get tasks => _engine.tasks;
  List<TaskItem> get activeTasks =>
      _engine.tasks.where((t) => !t.completed).toList();
  List<TaskItem> get completedTasks =>
      _engine.tasks.where((t) => t.completed).toList();
  List<TaskItem> get missedTasks =>
      _engine.tasks.where((t) => t.isMissed).toList();
  bool get isLoading => _isLoading;
  ReminderPermissionStatus? get lastPermissionStatus => _lastPermissionStatus;
  ReminderScheduleResult? get lastScheduleResult => _engine.lastScheduleResult;

  String? _highlightedTaskId;
  StreamSubscription? _foregroundActionSubscription;

  String? get highlightedTaskId => _highlightedTaskId;

  void setHighlightedTask(String? id) {
    _highlightedTaskId = id;
    notifyListeners();
  }

  Future<void> _initEngine() async {
    _isLoading = true;
    notifyListeners();

    try {
      await _engine.initialize();
      await _refreshPermissionStatusSilent();
      await _eventSubscription?.cancel();
      _eventSubscription = _engine.eventStream.listen((_) {
        _updateWidgetData();
        notifyListeners();
      });

      _updateWidgetData();

      _foregroundActionSubscription ??=
          NotificationActionHandler.foregroundStream.listen((payload) {
        if (payload.type != NotificationType.task) return;
        if (payload.action == NotificationAction.done) {
          toggleTaskCompletion(payload.taskId);
        } else if (payload.action == NotificationAction.snooze) {
          snoozeTask(payload.taskId, const Duration(minutes: 15));
        } else {
          setHighlightedTask(payload.taskId);
        }
      });

      final pendingPayload = NotificationActionHandler.consumeLastLaunchedPayload(
        type: NotificationType.task,
      );
      if (pendingPayload != null) {
        if (pendingPayload.action == NotificationAction.done) {
          toggleTaskCompletion(pendingPayload.taskId);
        } else if (pendingPayload.action == NotificationAction.snooze) {
          snoozeTask(pendingPayload.taskId, const Duration(minutes: 15));
        } else {
          setHighlightedTask(pendingPayload.taskId);
        }
      }
    } catch (e) {
      debugPrint('Error initializing TaskEngine in TasksProvider: $e');
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  Future<void> _ensureEngineReady() async {
    if (_engine.state != TaskEngineState.ready) {
      await (_initFuture ??= _initEngine());
    }
  }

  Future<void> loadTasks() async {
    if (_engine.state != TaskEngineState.ready) {
      await _ensureEngineReady();
    } else {
      await _engine.reconcileTaskStates();
      _updateWidgetData();
      notifyListeners();
    }
  }

  Future<ReminderScheduleResult> addTask({
    required String title,
    String description = '',
    String? folderId,
    String? categoryId,
    required DateTime dueDate,
    DateTime? startTime,
    DateTime? endTime,
    required String priority,
    DateTime? reminderTime,
    bool reminderEnabled = true,
    ReminderMode reminderMode = ReminderMode.alarm,
    RepeatRule repeatRule = RepeatRule.none,
    bool isRecurring = false,
    RecurrenceRule? recurrence,
    String? timezone,
  }) async {
    await _ensureEngineReady();
    try {
      await _engine.createTask(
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
        isRecurring: isRecurring || recurrence != null,
        recurrence: recurrence,
        timezone: timezone,
      );
      final result = _engine.lastScheduleResult ??
          const ReminderScheduleResult.notRequired();
      if (result.status != ReminderScheduleStatus.notRequired &&
          result.status != ReminderScheduleStatus.pastReminderTime) {
        _lastPermissionStatus = ReminderPermissionStatus(
          notificationsEnabled: result.notificationsEnabled,
          exactAlarmsAllowed: result.exactAlarmGranted,
        );
      }
      notifyListeners();
      return result;
    } catch (e) {
      debugPrint('Error adding task in TasksProvider: $e');
      rethrow;
    }
  }

  Future<void> toggleTaskCompletion(String id) async {
    await toggleTaskCompletionOnDate(id, DateTime.now());
  }

  Future<ReminderScheduleResult> updateTask(TaskItem updatedTask) async {
    await _ensureEngineReady();
    try {
      await _engine.updateTask(updatedTask);
      final result = _engine.lastScheduleResult ??
          const ReminderScheduleResult.notRequired();
      if (result.status != ReminderScheduleStatus.notRequired &&
          result.status != ReminderScheduleStatus.pastReminderTime) {
        _lastPermissionStatus = ReminderPermissionStatus(
          notificationsEnabled: result.notificationsEnabled,
          exactAlarmsAllowed: result.exactAlarmGranted,
        );
      }
      notifyListeners();
      return result;
    } catch (e) {
      debugPrint('Error updating task in TasksProvider: $e');
      rethrow;
    }
  }

  String _getBaseId(String id) {
    final parts = id.split('_');
    if (parts.length >= 3 && parts[0] == 'task') {
      return '${parts[0]}_${parts[1]}';
    }
    if (parts.length >= 2 && parts[0] != 'task') {
      return parts[0];
    }
    return id;
  }

  RecurrenceRule? _getEffectiveRecurrence(TaskItem task) {
    if (task.recurrence != null) return task.recurrence;
    switch (task.repeatRule) {
      case RepeatRule.daily:
        return const RecurrenceRule(type: RecurrenceType.daily);
      case RepeatRule.weekly:
        return const RecurrenceRule(type: RecurrenceType.weekly);
      case RepeatRule.monthly:
        return const RecurrenceRule(type: RecurrenceType.monthly);
      case RepeatRule.yearly:
        return const RecurrenceRule(type: RecurrenceType.yearly);
      default:
        return null;
    }
  }

  Future<void> deleteTask(String id) async {
    await _ensureEngineReady();
    try {
      final String realId = _getBaseId(id);
      await _engine.deleteTask(realId);
      notifyListeners();
    } catch (e) {
      debugPrint('Error deleting task in TasksProvider: $e');
      rethrow;
    }
  }

  Future<void> snoozeTask(String id, Duration duration) async {
    await _ensureEngineReady();
    try {
      await _engine.snoozeTask(id, duration);
      notifyListeners();
    } catch (e) {
      debugPrint('Error snoozing task in TasksProvider: $e');
      rethrow;
    }
  }

  Future<void> deleteTaskOccurrence(String id, DateTime date) async {
    await _ensureEngineReady();
    try {
      final String realId = _getBaseId(id);
      final taskIndex = _engine.tasks.indexWhere(
        (t) => t.id == realId || t.id == id || id.startsWith(t.id),
      );
      if (taskIndex == -1) {
        return;
      }
      final task = _engine.tasks[taskIndex];

      if (!task.isRecurring &&
          task.recurrence == null &&
          task.repeatRule == RepeatRule.none) {
        await _engine.deleteTask(realId);
      } else {
        final dateStr =
            '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';

        final RecurrenceRule baseRecurrence;
        if (task.recurrence != null) {
          baseRecurrence = task.recurrence!;
        } else {
          final RecurrenceType type = switch (task.repeatRule) {
            RepeatRule.daily => RecurrenceType.daily,
            RepeatRule.weekly => RecurrenceType.weekly,
            RepeatRule.monthly => RecurrenceType.monthly,
            RepeatRule.yearly => RecurrenceType.yearly,
            _ => RecurrenceType.daily,
          };
          baseRecurrence = RecurrenceRule(type: type, interval: 1);
        }

        final currentExcluded = List<String>.from(baseRecurrence.excludedDates);
        if (!currentExcluded.contains(dateStr)) {
          currentExcluded.add(dateStr);
        }

        final updatedRecurrence =
            baseRecurrence.copyWith(excludedDates: currentExcluded);

        final updatedCompletedDates = List<String>.from(task.completedDates)
          ..remove(dateStr);

        final updated = task.copyWith(
          isRecurring: true,
          recurrence: updatedRecurrence,
          completedDates: updatedCompletedDates,
          updatedAt: DateTime.now(),
        );
        await updateTask(updated);
      }
      notifyListeners();
    } catch (e) {
      debugPrint('Error deleting task occurrence in TasksProvider: $e');
      rethrow;
    }
  }

  /// Explicitly completes a task occurrence on [targetDate].
  ///
  /// This operation is idempotent: if [targetDate] is already completed, it remains
  /// completed and is NEVER toggled back to incomplete.
  Future<void> completeTaskOccurrence(String id, DateTime targetDate) async {
    await _ensureEngineReady();
    try {
      final String realId = _getBaseId(id);
      final task = _engine.tasks.firstWhere(
        (t) => t.id == realId || t.id == id || id.startsWith(t.id),
        orElse: () => _engine.tasks.firstWhere((t) => t.id.startsWith(realId)),
      );

      final bool isRecurring = (task.recurrence != null ||
              task.repeatRule != RepeatRule.none) &&
          task.isRecurring;

      if (!isRecurring) {
        if (!task.completed || task.status != TaskStatus.completed) {
          final now = DateTime.now();
          final updated = task.copyWith(
            completed: true,
            status: TaskStatus.completed,
            completedAt: now,
            updatedAt: now,
          );
          await updateTask(updated);
        }
      } else {
        final dateStr =
            '${targetDate.year}-${targetDate.month.toString().padLeft(2, '0')}-${targetDate.day.toString().padLeft(2, '0')}';
        final newDates = List<String>.from(task.completedDates);
        if (!newDates.contains(dateStr)) {
          newDates.add(dateStr);
          DateTime? newReminder = task.reminderTime;
          if (task.reminderTime != null) {
            final rule = _getEffectiveRecurrence(task);
            if (rule != null) {
              newReminder = RecurrenceCalculator.nextOccurrence(
                task.reminderTime!,
                rule,
                after: DateTime.now(),
              );
            }
          }

          final updated = task.copyWith(
            reminderTime: newReminder,
            completedDates: newDates,
            updatedAt: DateTime.now(),
          );
          await updateTask(updated);
        }
      }
      notifyListeners();
    } catch (e) {
      debugPrint('Error completing task occurrence in TasksProvider: $e');
      rethrow;
    }
  }

  /// Explicitly uncompletes a task occurrence on [targetDate].
  ///
  /// This operation is idempotent: if [targetDate] was completed, it is removed
  /// from [completedDates] (or marked waiting for non-recurring) and NEVER toggled back.
  Future<void> uncompleteTaskOccurrence(String id, DateTime targetDate) async {
    await _ensureEngineReady();
    try {
      final String realId = _getBaseId(id);
      final task = _engine.tasks.firstWhere(
        (t) => t.id == realId || t.id == id || id.startsWith(t.id),
        orElse: () => _engine.tasks.firstWhere((t) => t.id.startsWith(realId)),
      );

      final bool isRecurring = (task.recurrence != null ||
              task.repeatRule != RepeatRule.none) &&
          task.isRecurring;

      if (!isRecurring) {
        if (task.completed || task.status == TaskStatus.completed) {
          final now = DateTime.now();
          final updated = task.copyWith(
            completed: false,
            status: TaskStatus.waiting,
            clearCompletedAt: true,
            updatedAt: now,
          );
          await updateTask(updated);
        }
      } else {
        final dateStr =
            '${targetDate.year}-${targetDate.month.toString().padLeft(2, '0')}-${targetDate.day.toString().padLeft(2, '0')}';
        final newDates = List<String>.from(task.completedDates);
        if (newDates.contains(dateStr)) {
          newDates.remove(dateStr);
          final updated = task.copyWith(
            completedDates: newDates,
            status: TaskStatus.waiting,
            completed: false,
            updatedAt: DateTime.now(),
          );
          await updateTask(updated);
        }
      }
      notifyListeners();
    } catch (e) {
      debugPrint('Error uncompleting task occurrence in TasksProvider: $e');
      rethrow;
    }
  }

  Future<void> toggleTaskCompletionOnDate(
      String id, DateTime targetDate) async {
    await _ensureEngineReady();
    try {
      final String realId = _getBaseId(id);
      final task = _engine.tasks.firstWhere(
        (t) => t.id == realId || t.id == id || id.startsWith(t.id),
        orElse: () => _engine.tasks.firstWhere((t) => t.id.startsWith(realId)),
      );

      final bool isRecurring = (task.recurrence != null ||
              task.repeatRule != RepeatRule.none) &&
          task.isRecurring;

      if (!isRecurring) {
        await _engine.toggleCompletion(task.id);
      } else {
        final dateStr =
            '${targetDate.year}-${targetDate.month.toString().padLeft(2, '0')}-${targetDate.day.toString().padLeft(2, '0')}';
        final newDates = List<String>.from(task.completedDates);
        if (newDates.contains(dateStr)) {
          newDates.remove(dateStr);
          final updated = task.copyWith(
            completedDates: newDates,
            status: TaskStatus.waiting,
            completed: false,
            updatedAt: DateTime.now(),
          );
          await updateTask(updated);
        } else {
          newDates.add(dateStr);
          DateTime? newReminder = task.reminderTime;
          if (task.reminderTime != null) {
            final rule = _getEffectiveRecurrence(task);
            if (rule != null) {
              newReminder = RecurrenceCalculator.nextOccurrence(
                task.reminderTime!,
                rule,
                after: DateTime.now(),
              );
            }
          }

          final updated = task.copyWith(
            reminderTime: newReminder,
            completedDates: newDates,
            updatedAt: DateTime.now(),
          );
          await updateTask(updated);
        }
      }
      notifyListeners();
    } catch (e) {
      debugPrint('Error toggling task completion on date in TasksProvider: $e');
      rethrow;
    }
  }

  List<TaskItem> getTasksForDate(DateTime date) {
    final target = DateTime(date.year, date.month, date.day);
    final result = <TaskItem>[];

    for (final t in _engine.tasks) {
      final localDue = t.dueDate.toLocal();
      final taskStart = DateTime(localDue.year, localDue.month, localDue.day);

      if (!t.isRecurring &&
          t.recurrence == null &&
          t.repeatRule == RepeatRule.none) {
        if (taskStart.isAtSameMomentAs(target)) {
          result.add(t);
        }
        continue;
      }

      // Recurring task projection logic (up to 6 months horizon)
      final targetDateStr =
          '${target.year}-${target.month.toString().padLeft(2, '0')}-${target.day.toString().padLeft(2, '0')}';
      final bool isCompletedOnThisDay =
          t.completedDates.contains(targetDateStr);

      if (isCompletedOnThisDay) {
        result.add(t.copyWith(
          dueDate: DateTime(target.year, target.month, target.day,
              localDue.hour, localDue.minute),
          status: TaskStatus.completed,
        ));
        continue;
      }

      if (target.isBefore(taskStart)) continue;
      final daysDiff = target.difference(taskStart).inDays;
      if (daysDiff > 180) continue; // Maximum 6 months horizon

      final type = t.recurrence?.type;
      final interval = t.recurrence?.interval ?? 1;

      bool matches = false;
      if (type == RecurrenceType.daily || t.repeatRule == RepeatRule.daily) {
        matches = (daysDiff % interval) == 0;
      } else if (type == RecurrenceType.weekly ||
          t.repeatRule == RepeatRule.weekly) {
        matches = (daysDiff % (7 * interval)) == 0;
      } else if (type == RecurrenceType.monthly ||
          t.repeatRule == RepeatRule.monthly) {
        final monthsDiff = (target.year - taskStart.year) * 12 +
            (target.month - taskStart.month);
        final targetLastDay = DateTime(target.year, target.month + 1, 0).day;
        final expectedDay =
            taskStart.day > targetLastDay ? targetLastDay : taskStart.day;
        matches = (monthsDiff % interval == 0) && (target.day == expectedDay);
      } else if (type == RecurrenceType.yearly ||
          t.repeatRule == RepeatRule.yearly) {
        final yearsDiff = target.year - taskStart.year;
        final targetLastDay = DateTime(target.year, target.month + 1, 0).day;
        final expectedDay =
            taskStart.day > targetLastDay ? targetLastDay : taskStart.day;
        matches = (yearsDiff % interval == 0) &&
            (target.month == taskStart.month) &&
            (target.day == expectedDay);
      }

      if (matches) {
        final targetDateStr =
            '${target.year}-${target.month.toString().padLeft(2, '0')}-${target.day.toString().padLeft(2, '0')}';
        if (t.recurrence?.excludedDates.contains(targetDateStr) ?? false) {
          continue;
        }
        final bool isCompletedOnThisDay =
            t.completedDates.contains(targetDateStr);

        if (taskStart.isAtSameMomentAs(target)) {
          result.add(t.copyWith(
            status: isCompletedOnThisDay
                ? TaskStatus.completed
                : TaskStatus.waiting,
          ));
        } else {
          result.add(t.copyWith(
            dueDate: DateTime(target.year, target.month, target.day,
                localDue.hour, localDue.minute),
            status: isCompletedOnThisDay
                ? TaskStatus.completed
                : TaskStatus.waiting,
          ));
        }
      }
    }

    return result;
  }

  /// Returns completed tasks for the Home screen Completed filter.
  /// Includes completed one-time tasks and recurring tasks whose current occurrence is completed today.
  List<TaskItem> getCompletedTasksForFilter() {
    final now = _engine.clock.now;
    final todayStr =
        '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';

    final result = <TaskItem>[];
    final seenIds = <String>{};

    for (final t in _engine.tasks) {
      if (t.isDeleted || t.status == TaskStatus.archived) continue;

      final bool isRecurring = (t.recurrence != null ||
              t.repeatRule != RepeatRule.none) &&
          t.isRecurring;

      if (!isRecurring) {
        if (t.completed || t.status == TaskStatus.completed) {
          if (seenIds.add(t.id)) {
            result.add(t);
          }
        }
      } else {
        if (t.completedDates.contains(todayStr)) {
          if (seenIds.add(t.id)) {
            final localDue = t.dueDate.toLocal();
            final todayDue = DateTime(
              now.year,
              now.month,
              now.day,
              localDue.hour,
              localDue.minute,
            );
            result.add(t.copyWith(
              dueDate: todayDue,
              completed: true,
              status: TaskStatus.completed,
            ));
          }
        }
      }
    }

    return result;
  }

  List<TaskItem> getUncompletedTasksForFilter(String filter) {
    final now = _engine.clock.now;
    final today = DateTime(now.year, now.month, now.day);
    final todayEnd = DateTime(now.year, now.month, now.day, 23, 59, 59, 999);

    final daysUntilEndOfWeek = 7 - now.weekday;
    final weekEnd = DateTime(
        now.year, now.month, now.day + daysUntilEndOfWeek, 23, 59, 59, 999);

    final lastDayOfMonth = DateTime(now.year, now.month + 1, 0).day;
    final monthEnd =
        DateTime(now.year, now.month, lastDayOfMonth, 23, 59, 59, 999);

    final result = <TaskItem>[];

    for (final t in _engine.tasks) {
      final bool isRecurring = (t.recurrence != null ||
              t.repeatRule != RepeatRule.none) &&
          t.isRecurring;

      if (!isRecurring) {
        if (!t.completed && t.status != TaskStatus.completed) {
          final localDue = t.dueDate.toLocal();
          switch (filter) {
            case 'Missed':
              if (localDue.isBefore(today)) {
                result.add(t);
              }
              break;
            case 'Today':
              if ((localDue.isAfter(
                          today.subtract(const Duration(milliseconds: 1))) ||
                      localDue.isAtSameMomentAs(today)) &&
                  (localDue.isBefore(todayEnd) ||
                      localDue.isAtSameMomentAs(todayEnd))) {
                result.add(t);
              }
              break;
            case 'Weekly':
              if (localDue.isBefore(weekEnd) ||
                  localDue.isAtSameMomentAs(weekEnd)) {
                result.add(t);
              }
              break;
            case 'Monthly':
              if (localDue.isBefore(monthEnd) ||
                  localDue.isAtSameMomentAs(monthEnd)) {
                result.add(t);
              }
              break;
            case 'All':
            default:
              result.add(t);
              break;
          }
        }
        continue;
      }

      // Recurring Tasks logic
      if (filter == 'Missed') {
        final localDue = t.dueDate.toLocal();
        if (localDue.isBefore(today) && !t.completed) {
          result.add(t);
        }
        continue;
      }

      final DateTime maxHorizon;
      switch (filter) {
        case 'Today':
          maxHorizon = todayEnd;
          break;
        case 'Weekly':
          maxHorizon = weekEnd;
          break;
        case 'Monthly':
          maxHorizon = monthEnd;
          break;
        case 'All':
        default:
          maxHorizon = today.add(const Duration(days: 180));
          break;
      }

      final localDue = t.dueDate.toLocal();
      final taskStart = DateTime(localDue.year, localDue.month, localDue.day);
      final type = t.recurrence?.type;
      final interval = t.recurrence?.interval ?? 1;

      final scanStart = today.isAfter(taskStart) ? today : taskStart;
      int daysOffset = scanStart.difference(taskStart).inDays;

      for (int i = 0; i <= 180; i++) {
        final currentDay = taskStart.add(Duration(days: daysOffset + i));
        final currentDayEnd = DateTime(
            currentDay.year, currentDay.month, currentDay.day, 23, 59, 59, 999);

        if (currentDayEnd.isAfter(maxHorizon) && filter != 'All') break;

        final daysDiff = currentDay.difference(taskStart).inDays;
        bool matches = false;

        if (type == RecurrenceType.daily || t.repeatRule == RepeatRule.daily) {
          matches = (daysDiff % interval) == 0;
        } else if (type == RecurrenceType.weekly ||
            t.repeatRule == RepeatRule.weekly) {
          matches = (daysDiff % (7 * interval)) == 0;
        } else if (type == RecurrenceType.monthly ||
            t.repeatRule == RepeatRule.monthly) {
          final monthsDiff = (currentDay.year - taskStart.year) * 12 +
              (currentDay.month - taskStart.month);
          final targetLastDay =
              DateTime(currentDay.year, currentDay.month + 1, 0).day;
          final expectedDay =
              taskStart.day > targetLastDay ? targetLastDay : taskStart.day;
          matches =
              (monthsDiff % interval == 0) && (currentDay.day == expectedDay);
        } else if (type == RecurrenceType.yearly ||
            t.repeatRule == RepeatRule.yearly) {
          final yearsDiff = currentDay.year - taskStart.year;
          final targetLastDay =
              DateTime(currentDay.year, currentDay.month + 1, 0).day;
          final expectedDay =
              taskStart.day > targetLastDay ? targetLastDay : taskStart.day;
          matches = (yearsDiff % interval == 0) &&
              (currentDay.month == taskStart.month) &&
              (currentDay.day == expectedDay);
        }

        if (matches) {
          final dateStr =
              '${currentDay.year}-${currentDay.month.toString().padLeft(2, '0')}-${currentDay.day.toString().padLeft(2, '0')}';
          if (t.recurrence?.excludedDates.contains(dateStr) ?? false) {
            continue;
          }
          final isCompletedOnDay = t.completedDates.contains(dateStr);

          if (!isCompletedOnDay) {
            final projectedDue = DateTime(currentDay.year, currentDay.month,
                currentDay.day, localDue.hour, localDue.minute);
            result.add(t.copyWith(
              dueDate: projectedDue,
              status: TaskStatus.waiting,
            ));
            break; // Stop scanning further days for this task
          }
        }
      }
    }

    return result;
  }

  /// Seeding helper for QA Performance Stress Verification (Test 12.1)
  Future<void> seedTestTasks([int count = 55]) async {
    await _ensureEngineReady();
    final now = DateTime.now();

    final titles = [
      '⚡ Finalize Q3 System Architecture & Roadmap',
      '🛒 Buy Grocery Essentials & Weekly Supplies',
      '🏋️ Morning High-Intensity Interval Workout',
      '📞 Call Client Re: Mobile UI Design Review',
      '🚀 Launch Sprint 14 Production Deployment',
      '📖 Read Chapter 5 of Distributed Systems Patterns',
      '🎨 Refactor Liquid Glass Container Animations',
      '💼 Update Resume & Portfolio Highlights',
      '☕ Team Coffee Sync & Standup Alignment',
      '🧼 Clean Workspace & Organize Tech Accessories',
      '✈️ Book Flight Tickets & Hotel Reservations',
      '📊 Audit Monthly Subscription Expenses',
    ];

    final priorities = ['High', 'Medium', 'Low', 'None'];

    for (int i = 0; i < count; i++) {
      final titleIndex = i % titles.length;
      final priorityIndex = i % priorities.length;
      // Spread due dates across yesterday (-1), today (0), tomorrow (1), and next week (2..5)
      final dayOffset = (i % 7) - 1;
      final hourOffset = (8 + (i * 2)) % 24;

      final dueDate = DateTime(
        now.year,
        now.month,
        now.day + dayOffset,
        hourOffset,
        (i * 15) % 60,
      );

      await _engine.createTask(
        title: '${titles[titleIndex]} #$i',
        description:
            'Automated QA stress test task #$i generated for Test 12.1 rendering performance benchmark.',
        dueDate: dueDate,
        priority: priorities[priorityIndex],
        reminderMode: ReminderMode.off,
      );
    }
    notifyListeners();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _eventSubscription?.cancel();
    _foregroundActionSubscription?.cancel();
    super.dispose();
  }
}
