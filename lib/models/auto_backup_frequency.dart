/// AutoBackupFrequency — User-facing frequency options for automated backups.
///
/// Principles:
/// - Avoids hardcoding scheduling behavior as fixed Duration values.
/// - Calendar-based scheduling logic computes exact next calendar occurrences.
/// - Safe fallback to [AutoBackupFrequency.off] on unknown or malformed persisted values.
enum AutoBackupFrequency {
  off,
  daily,
  weekly,
  monthly;

  /// User-friendly display label.
  String get label {
    switch (this) {
      case AutoBackupFrequency.off:
        return 'Off';
      case AutoBackupFrequency.daily:
        return 'Daily';
      case AutoBackupFrequency.weekly:
        return 'Weekly';
      case AutoBackupFrequency.monthly:
        return 'Monthly';
    }
  }

  /// Informative descriptive text.
  String get description {
    switch (this) {
      case AutoBackupFrequency.off:
        return 'Automatic backup is turned off';
      case AutoBackupFrequency.daily:
        return 'Creates a backup once every day';
      case AutoBackupFrequency.weekly:
        return 'Creates a backup once every week';
      case AutoBackupFrequency.monthly:
        return 'Creates a backup once every month';
    }
  }

  /// Whether automatic backups are enabled.
  bool get isEnabled => this != AutoBackupFrequency.off;

  /// Whether automatic backups are disabled.
  bool get isOff => this == AutoBackupFrequency.off;

  /// Serializes the frequency to a stable, lowercase storage string.
  String toValue() => name;

  /// Computes the next scheduled calendar execution timestamp from a reference time.
  ///
  /// Calendar Rules:
  /// - Daily: Same local clock time on the next calendar day.
  /// - Weekly: Same local clock time 7 calendar days later.
  /// - Monthly: Same local clock time on the corresponding day of the next calendar month,
  ///   clamping to the last valid day of that month when necessary (e.g. Jan 31 -> Feb 28/29).
  ///
  /// Throws [StateError] if called when frequency is [off].
  DateTime computeNextSchedule(DateTime from) {
    if (this == AutoBackupFrequency.off) {
      throw StateError('Cannot compute next schedule for frequency "off"');
    }

    final isUtc = from.isUtc;

    switch (this) {
      case AutoBackupFrequency.daily:
        return isUtc
            ? DateTime.utc(
                from.year,
                from.month,
                from.day + 1,
                from.hour,
                from.minute,
                from.second,
                from.millisecond,
                from.microsecond,
              )
            : DateTime(
                from.year,
                from.month,
                from.day + 1,
                from.hour,
                from.minute,
                from.second,
                from.millisecond,
                from.microsecond,
              );

      case AutoBackupFrequency.weekly:
        return isUtc
            ? DateTime.utc(
                from.year,
                from.month,
                from.day + 7,
                from.hour,
                from.minute,
                from.second,
                from.millisecond,
                from.microsecond,
              )
            : DateTime(
                from.year,
                from.month,
                from.day + 7,
                from.hour,
                from.minute,
                from.second,
                from.millisecond,
                from.microsecond,
              );

      case AutoBackupFrequency.monthly:
        int nextYear = from.year;
        int nextMonth = from.month + 1;
        if (nextMonth > 12) {
          nextYear += 1;
          nextMonth = 1;
        }

        // Determine max valid days in target month by checking day 0 of month + 1
        final daysInNextMonth = DateTime.utc(nextYear, nextMonth + 1, 0).day;
        final targetDay = from.day > daysInNextMonth ? daysInNextMonth : from.day;

        return isUtc
            ? DateTime.utc(
                nextYear,
                nextMonth,
                targetDay,
                from.hour,
                from.minute,
                from.second,
                from.millisecond,
                from.microsecond,
              )
            : DateTime(
                nextYear,
                nextMonth,
                targetDay,
                from.hour,
                from.minute,
                from.second,
                from.millisecond,
                from.microsecond,
              );

      case AutoBackupFrequency.off:
        throw StateError('Cannot compute next schedule for frequency "off"');
    }
  }
}

/// Extension providing safe deserialization and helpers for [AutoBackupFrequency].
extension AutoBackupFrequencyExtension on AutoBackupFrequency {
  /// Deserializes a string value to [AutoBackupFrequency].
  ///
  /// Falls back safely to [AutoBackupFrequency.off] if the input is null,
  /// empty, or an unknown/unsupported value.
  static AutoBackupFrequency fromValue(String? value) {
    if (value == null || value.trim().isEmpty) {
      return AutoBackupFrequency.off;
    }

    switch (value.trim().toLowerCase()) {
      case 'daily':
        return AutoBackupFrequency.daily;
      case 'weekly':
        return AutoBackupFrequency.weekly;
      case 'monthly':
        return AutoBackupFrequency.monthly;
      case 'off':
      default:
        return AutoBackupFrequency.off;
    }
  }
}

