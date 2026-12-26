import 'package:flutter/foundation.dart';
import '../models/reminder_mode.dart';
import '../models/reminder_schedule_result.dart';
import '../models/task_item.dart';
import 'notification_id_manager.dart';

abstract class ReminderScheduler {
  Future<void> initialize();
  Future<bool> scheduleReminder(TaskItem task);
  Future<void> cancelReminder(int notificationId);
  Future<List<int>> getPendingNotificationIds();
}

/// Extended scheduler interface providing structured scheduling outcomes and
/// explicit foreground-only permission checks/requests without breaking
/// existing [ReminderScheduler] test doubles.
abstract interface class DetailedReminderScheduler
    implements ReminderScheduler {
  Future<ReminderScheduleResult> scheduleReminderDetailed(
    TaskItem task, {
    bool preserveExistingOnFailure = false,
  });
  Future<ReminderPermissionStatus> checkPermissionStatus();
  Future<bool> requestNotificationPermission();
  Future<bool> requestExactAlarmPermission();
}

/// Optional maintenance capabilities for schedulers that manage Android
/// notification channels and payload-aware orphan cleanup.
abstract interface class ReminderMaintenanceScheduler
    implements DetailedReminderScheduler {
  Future<bool> ensureAlarmChannelReady();
  Future<List<({int id, String? payload})>> getPendingNotificationPayloads();
  Future<bool> cancelReminderStrict(int notificationId);
  Future<bool> cleanupLegacyAlarmChannelV3();
}

class LoggingReminderScheduler implements DetailedReminderScheduler {
  bool _initialized = false;
  final List<String> logHistory = [];
  final Set<int> _pendingIds = {};
  bool exactAlarmsAllowed = true;
  bool notificationsEnabled = true;

  @override
  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;
    const msg = 'SCHEDULER [Initialize]: LoggingReminderScheduler initialized.';
    logHistory.add(msg);
    if (kDebugMode) {
      debugPrint(msg);
    }
  }

  @override
  Future<ReminderPermissionStatus> checkPermissionStatus() async {
    return ReminderPermissionStatus(
      notificationsEnabled: notificationsEnabled,
      exactAlarmsAllowed: exactAlarmsAllowed,
    );
  }

  @override
  Future<bool> requestNotificationPermission() async {
    notificationsEnabled = true;
    return true;
  }

  @override
  Future<bool> requestExactAlarmPermission() async {
    exactAlarmsAllowed = true;
    return true;
  }

  @override
  Future<ReminderScheduleResult> scheduleReminderDetailed(
    TaskItem task, {
    bool preserveExistingOnFailure = false,
  }) async {
    if (!task.reminderEnabled ||
        task.reminderMode == ReminderMode.off ||
        task.reminderTime == null) {
      return ReminderScheduleResult.notRequired(
        exactAlarmGranted: exactAlarmsAllowed,
        notificationsEnabled: notificationsEnabled,
      );
    }

    if (!exactAlarmsAllowed) {
      await cancelReminder(task.notificationId);
      return ReminderScheduleResult(
        status: ReminderScheduleStatus.exactAlarmPermissionDenied,
        exactAlarmGranted: false,
        notificationsEnabled: notificationsEnabled,
        errorMessage: 'Exact alarm permission is not granted.',
      );
    }

    _pendingIds.add(task.notificationId);
    final scheduledHorizons = <int>{};
    if (task.isRecurring &&
        task.recurrence != null &&
        task.recurrence!.interval > 1) {
      final h1 = NotificationIdManager.getHorizonId(task.notificationId, 1);
      final h2 = NotificationIdManager.getHorizonId(task.notificationId, 2);
      _pendingIds.add(h1);
      _pendingIds.add(h2);
      scheduledHorizons..add(h1)..add(h2);
    }
    for (final step in const [1, 2]) {
      final hId = NotificationIdManager.getHorizonId(task.notificationId, step);
      if (!scheduledHorizons.contains(hId)) {
        _pendingIds.remove(hId);
      }
    }
    final msg =
        'SCHEDULER [Schedule]: Task "${task.title}" (ID: ${task.id}, NotificationID: ${task.notificationId}) at ${task.reminderTime}';
    logHistory.add(msg);
    if (kDebugMode) {
      debugPrint(msg);
    }

    if (!notificationsEnabled) {
      return const ReminderScheduleResult(
        status: ReminderScheduleStatus.scheduledNotificationsBlocked,
        exactAlarmGranted: true,
        notificationsEnabled: false,
        errorMessage: 'Notifications are disabled.',
      );
    }

    return const ReminderScheduleResult(
      status: ReminderScheduleStatus.scheduled,
      exactAlarmGranted: true,
      notificationsEnabled: true,
    );
  }

  @override
  Future<bool> scheduleReminder(TaskItem task) async {
    final result = await scheduleReminderDetailed(task);
    return result.isScheduled;
  }

  @override
  Future<void> cancelReminder(int notificationId) async {
    for (final id
        in NotificationIdManager.getAllAssociatedIds(notificationId)) {
      _pendingIds.remove(id);
    }
    final msg = 'SCHEDULER [Cancel]: NotificationID $notificationId';
    logHistory.add(msg);
    if (kDebugMode) {
      debugPrint(msg);
    }
  }

  @override
  Future<List<int>> getPendingNotificationIds() async {
    return _pendingIds.toList();
  }
}
