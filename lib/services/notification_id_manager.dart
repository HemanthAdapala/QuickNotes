import '../models/recurrence_rule.dart';

/// Collision-safe notification ID manager providing strictly disjoint,
/// deterministic ID spaces for primary task alarms and custom-interval horizon alarms.
///
/// Disjoint Partitions (all within signed 32-bit int max: 2,147,483,647):
/// - Base Primary IDs: 1 .. 700,000,000
/// - Horizon Step 1:   700,000,001 .. 1,400,000,000  (baseId + 700,000,000)
/// - Horizon Step 2:   1,400,000,001 .. 2,100,000,000 (baseId + 1,400,000,000)
class NotificationIdManager {
  static const int maxBaseId = 700000000;
  static const int horizonOffset1 = 700000000;
  static const int horizonOffset2 = 1400000000;

  /// Returns the deterministic, collision-safe notification ID for horizon [step] (1 or 2).
  static int getHorizonId(int baseId, int step) {
    if (baseId > 0 && baseId <= maxBaseId) {
      return step == 1 ? baseId + horizonOffset1 : baseId + horizonOffset2;
    }
    // Safe deterministic fallback for legacy IDs > 700000000
    final hash = (baseId * 31 + step).abs();
    return 1400000000 + (hash % 747483647);
  }

  /// Returns all notification IDs owned by the task (primary and potential horizon alarms).
  static List<int> getAllAssociatedIds(int baseId) {
    return [
      baseId,
      getHorizonId(baseId, 1),
      getHorizonId(baseId, 2),
    ];
  }

  /// Returns the base primary ID given an associated ID, if within disjoint ranges.
  static int resolveBaseId(int id) {
    if (id > horizonOffset2 && id <= horizonOffset2 + maxBaseId) {
      return id - horizonOffset2;
    }
    if (id > horizonOffset1 && id <= horizonOffset1 + maxBaseId) {
      return id - horizonOffset1;
    }
    return id;
  }

  /// Mirrors `flutter_local_notifications`'s native
  /// `getNextFireDateMatchingDateTimeComponents` calculation in local wall-clock
  /// time to determine whether native `matchDateTimeComponents` (`interval == 1`)
  /// will fire on the same calendar date as [localScheduled].
  ///
  /// Returns `false` for `interval > 1` or when [localScheduled] is in a later
  /// cycle (e.g., today 9:00 AM scheduling tomorrow 2:00 PM), so callers use
  /// exact timestamp scheduling + horizon IDs instead of firing prematurely today.
  static bool usesNativeRecurrenceMatching(
    RecurrenceRule recurrence,
    DateTime localNow,
    DateTime localScheduled,
  ) {
    if (recurrence.interval != 1) {
      return false;
    }

    var nativeNext = DateTime(
      localNow.year,
      localNow.month,
      localNow.day,
      localScheduled.hour,
      localScheduled.minute,
      localScheduled.second,
      localScheduled.millisecond,
    );

    if (nativeNext.isBefore(localNow)) {
      nativeNext = DateTime(
        nativeNext.year,
        nativeNext.month,
        nativeNext.day + 1,
        nativeNext.hour,
        nativeNext.minute,
        nativeNext.second,
        nativeNext.millisecond,
      );
    }

    switch (recurrence.type) {
      case RecurrenceType.daily:
        break;
      case RecurrenceType.weekly:
        for (int i = 0; i < 14 && nativeNext.weekday != localScheduled.weekday; i++) {
          nativeNext = DateTime(
            nativeNext.year,
            nativeNext.month,
            nativeNext.day + 1,
            nativeNext.hour,
            nativeNext.minute,
            nativeNext.second,
            nativeNext.millisecond,
          );
        }
        break;
      case RecurrenceType.monthly:
        for (int i = 0; i < 64 && nativeNext.day != localScheduled.day; i++) {
          nativeNext = DateTime(
            nativeNext.year,
            nativeNext.month,
            nativeNext.day + 1,
            nativeNext.hour,
            nativeNext.minute,
            nativeNext.second,
            nativeNext.millisecond,
          );
        }
        break;
      case RecurrenceType.yearly:
        for (int i = 0;
            i < 1500 &&
                (nativeNext.month != localScheduled.month ||
                    nativeNext.day != localScheduled.day);
            i++) {
          nativeNext = DateTime(
            nativeNext.year,
            nativeNext.month,
            nativeNext.day + 1,
            nativeNext.hour,
            nativeNext.minute,
            nativeNext.second,
            nativeNext.millisecond,
          );
        }
        break;
    }

    return nativeNext.year == localScheduled.year &&
        nativeNext.month == localScheduled.month &&
        nativeNext.day == localScheduled.day;
  }
}
