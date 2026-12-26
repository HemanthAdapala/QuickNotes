/// Authoritative outcome statuses for scheduling a task reminder on Android.
enum ReminderScheduleStatus {
  /// Task does not require a reminder (disabled, mode is off, completed, or null time).
  notRequired,

  /// Exact alarm was accepted by the OS and notifications are enabled.
  scheduled,

  /// Exact alarm was accepted by the OS, but notification delivery is currently blocked.
  scheduledNotificationsBlocked,

  /// Exact-alarm permission is denied or revoked; no inexact fallback was scheduled.
  exactAlarmPermissionDenied,

  /// Reminder time is not in the future, so no OS alarm was scheduled.
  pastReminderTime,

  /// OS scheduling threw an unexpected platform error; no inexact fallback was scheduled.
  platformFailure,
}

/// Snapshot of the OS permission state required to schedule and display reminders.
class ReminderPermissionStatus {
  final bool notificationsEnabled;
  final bool exactAlarmsAllowed;

  const ReminderPermissionStatus({
    required this.notificationsEnabled,
    required this.exactAlarmsAllowed,
  });

  bool get canDeliverExactReminders =>
      notificationsEnabled && exactAlarmsAllowed;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ReminderPermissionStatus &&
          runtimeType == other.runtimeType &&
          notificationsEnabled == other.notificationsEnabled &&
          exactAlarmsAllowed == other.exactAlarmsAllowed;

  @override
  int get hashCode =>
      notificationsEnabled.hashCode ^ exactAlarmsAllowed.hashCode;
}

/// Structured result returned from reminder scheduling operations.
class ReminderScheduleResult {
  final ReminderScheduleStatus status;
  final bool exactAlarmGranted;
  final bool notificationsEnabled;
  final String? errorMessage;

  const ReminderScheduleResult({
    required this.status,
    required this.exactAlarmGranted,
    required this.notificationsEnabled,
    this.errorMessage,
  });

  const ReminderScheduleResult.notRequired({
    this.exactAlarmGranted = true,
    this.notificationsEnabled = true,
  })  : status = ReminderScheduleStatus.notRequired,
        errorMessage = null;

  /// Whether an exact OS alarm was actually scheduled.
  bool get isScheduled =>
      status == ReminderScheduleStatus.scheduled ||
      status == ReminderScheduleStatus.scheduledNotificationsBlocked;

  /// Whether both alarm scheduling and visible notification delivery are operational.
  bool get isFullyOperational => status == ReminderScheduleStatus.scheduled;

  bool get needsExactAlarmPermission =>
      status == ReminderScheduleStatus.exactAlarmPermissionDenied;

  bool get needsNotificationPermission =>
      status == ReminderScheduleStatus.scheduledNotificationsBlocked;

  bool get hasSchedulingFailure =>
      status == ReminderScheduleStatus.exactAlarmPermissionDenied ||
      status == ReminderScheduleStatus.platformFailure;
}
