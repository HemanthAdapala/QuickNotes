import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import '../../models/reminder_schedule_result.dart';
import '../../providers/tasks_provider.dart';

/// Compact contextual banner rendered inside task creation/editing reminder
/// sections when OS exact-alarm or notification permissions are missing.
class ReminderPermissionBanner extends StatelessWidget {
  final ReminderPermissionStatus permissionStatus;
  final VoidCallback onGrantExactAlarm;
  final VoidCallback onGrantNotifications;

  const ReminderPermissionBanner({
    super.key,
    required this.permissionStatus,
    required this.onGrantExactAlarm,
    required this.onGrantNotifications,
  });

  @override
  Widget build(BuildContext context) {
    if (permissionStatus.canDeliverExactReminders) {
      return const SizedBox.shrink();
    }

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bool missingExact = !permissionStatus.exactAlarmsAllowed;
    final Color accent =
        missingExact ? const Color(0xFFFF9500) : const Color(0xFFFF453A);
    final String message = missingExact
        ? 'Exact alarm access is required for on-time reminders.'
        : 'Notifications are disabled — alarms will fire without a visible alert.';
    final String actionLabel = missingExact ? 'Allow' : 'Enable';

    return Container(
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: isDark ? 0.16 : 0.12),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: accent.withValues(alpha: 0.38),
          width: 1,
        ),
      ),
      child: Row(
        children: [
          Icon(
            missingExact
                ? Icons.alarm_off_rounded
                : Icons.notifications_off_rounded,
            size: 18,
            color: accent,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: GoogleFonts.inter(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: isDark ? Colors.white : const Color(0xFF333333),
              ),
            ),
          ),
          const SizedBox(width: 8),
          TextButton(
            onPressed: missingExact ? onGrantExactAlarm : onGrantNotifications,
            style: TextButton.styleFrom(
              foregroundColor: accent,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: Text(
              actionLabel,
              style: GoogleFonts.inter(
                fontSize: 12,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Builds a truthful SnackBar reflecting the actual OS scheduling result.
SnackBar buildTaskSaveOutcomeSnackBar({
  required DateTime dueDateTime,
  required bool isEditing,
  required ReminderScheduleResult scheduleResult,
  TasksProvider? tasksProvider,
}) {
  final now = DateTime.now();
  final localDue = dueDateTime.toLocal();
  final todayStart = DateTime(now.year, now.month, now.day);
  final dueStart = DateTime(localDue.year, localDue.month, localDue.day);
  final verb = isEditing ? 'updated' : 'saved';

  if (scheduleResult.status ==
      ReminderScheduleStatus.exactAlarmPermissionDenied) {
    return SnackBar(
      content: Text(
        'Task $verb, but exact reminder could not be scheduled — allow Alarms & reminders in Settings.',
        style: GoogleFonts.inter(
          color: Colors.white,
          fontWeight: FontWeight.w500,
        ),
      ),
      duration: const Duration(seconds: 4),
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      backgroundColor: const Color(0xFFE67E00),
      action: tasksProvider != null
          ? SnackBarAction(
              label: 'Settings',
              textColor: Colors.white,
              onPressed: () {
                tasksProvider.requestExactAlarmPermission();
              },
            )
          : null,
    );
  }

  if (scheduleResult.status ==
      ReminderScheduleStatus.scheduledNotificationsBlocked) {
    return SnackBar(
      content: Text(
        'Task $verb and exact alarm set, but notifications are disabled — alerts will not appear.',
        style: GoogleFonts.inter(
          color: Colors.white,
          fontWeight: FontWeight.w500,
        ),
      ),
      duration: const Duration(seconds: 4),
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      backgroundColor: const Color(0xFFE67E00),
      action: tasksProvider != null
          ? SnackBarAction(
              label: 'Enable',
              textColor: Colors.white,
              onPressed: () {
                tasksProvider.requestNotificationPermission();
              },
            )
          : null,
    );
  }

  if (scheduleResult.status == ReminderScheduleStatus.platformFailure) {
    return SnackBar(
      content: Text(
        'Task $verb, but the reminder could not be scheduled.',
        style: GoogleFonts.inter(
          color: Colors.white,
          fontWeight: FontWeight.w500,
        ),
      ),
      duration: const Duration(seconds: 4),
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      backgroundColor: const Color(0xFFFF453A),
    );
  }

  final String toastMsg;
  if (dueStart.isBefore(todayStart)) {
    toastMsg = '🎉 Task $verb in Missed Tasks';
  } else if (dueStart.isAtSameMomentAs(todayStart)) {
    toastMsg = "🎉 Task $verb in Today's Tasks";
  } else {
    final diffDays = dueStart.difference(todayStart).inDays;
    if (diffDays <= 7) {
      toastMsg = '🎉 Task $verb in Weekly Tasks';
    } else {
      toastMsg = '🎉 Task $verb in Monthly Tasks';
    }
  }

  return SnackBar(
    content: Text(
      toastMsg,
      style: GoogleFonts.inter(
        color: Colors.white,
        fontWeight: FontWeight.w500,
      ),
    ),
    duration: const Duration(seconds: 2),
    behavior: SnackBarBehavior.floating,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
    backgroundColor: const Color(0xFF0088FF),
  );
}
