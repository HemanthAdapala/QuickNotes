import 'package:flutter_test/flutter_test.dart';
import 'package:quick_notes/models/auto_backup_frequency.dart';

void main() {
  group('AutoBackupFrequency Model Tests', () {
    test('1. Labels and descriptions are defined for all enum values', () {
      expect(AutoBackupFrequency.off.label, equals('Off'));
      expect(AutoBackupFrequency.daily.label, equals('Daily'));
      expect(AutoBackupFrequency.weekly.label, equals('Weekly'));
      expect(AutoBackupFrequency.monthly.label, equals('Monthly'));

      expect(AutoBackupFrequency.off.description, contains('turned off'));
      expect(AutoBackupFrequency.daily.description, contains('every day'));
      expect(AutoBackupFrequency.weekly.description, contains('every week'));
      expect(AutoBackupFrequency.monthly.description, contains('every month'));
    });

    test('2. isEnabled and isOff properties report correct boolean states', () {
      expect(AutoBackupFrequency.off.isEnabled, isFalse);
      expect(AutoBackupFrequency.off.isOff, isTrue);

      expect(AutoBackupFrequency.daily.isEnabled, isTrue);
      expect(AutoBackupFrequency.daily.isOff, isFalse);

      expect(AutoBackupFrequency.weekly.isEnabled, isTrue);
      expect(AutoBackupFrequency.weekly.isOff, isFalse);

      expect(AutoBackupFrequency.monthly.isEnabled, isTrue);
      expect(AutoBackupFrequency.monthly.isOff, isFalse);
    });

    test('3. toValue produces expected string representation', () {
      expect(AutoBackupFrequency.off.toValue(), equals('off'));
      expect(AutoBackupFrequency.daily.toValue(), equals('daily'));
      expect(AutoBackupFrequency.weekly.toValue(), equals('weekly'));
      expect(AutoBackupFrequency.monthly.toValue(), equals('monthly'));
    });

    test('4. fromValue safely parses valid, case-insensitive and trimmed strings', () {
      expect(AutoBackupFrequencyExtension.fromValue('daily'), equals(AutoBackupFrequency.daily));
      expect(AutoBackupFrequencyExtension.fromValue('DAILY'), equals(AutoBackupFrequency.daily));
      expect(AutoBackupFrequencyExtension.fromValue('  weekly  '), equals(AutoBackupFrequency.weekly));
      expect(AutoBackupFrequencyExtension.fromValue('Monthly'), equals(AutoBackupFrequency.monthly));
      expect(AutoBackupFrequencyExtension.fromValue('off'), equals(AutoBackupFrequency.off));
    });

    test('5. fromValue safely falls back to AutoBackupFrequency.off on invalid or null values', () {
      expect(AutoBackupFrequencyExtension.fromValue(null), equals(AutoBackupFrequency.off));
      expect(AutoBackupFrequencyExtension.fromValue(''), equals(AutoBackupFrequency.off));
      expect(AutoBackupFrequencyExtension.fromValue('   '), equals(AutoBackupFrequency.off));
      expect(AutoBackupFrequencyExtension.fromValue('hourly'), equals(AutoBackupFrequency.off));
      expect(AutoBackupFrequencyExtension.fromValue('bi-weekly'), equals(AutoBackupFrequency.off));
      expect(AutoBackupFrequencyExtension.fromValue('12345'), equals(AutoBackupFrequency.off));
      expect(AutoBackupFrequencyExtension.fromValue('unknown_value'), equals(AutoBackupFrequency.off));
    });

    test('6. computeNextSchedule for Daily advances exactly 1 calendar day preserving time', () {
      final start = DateTime(2026, 3, 31, 14, 30, 45);
      final next = AutoBackupFrequency.daily.computeNextSchedule(start);

      expect(next.year, equals(2026));
      expect(next.month, equals(4));
      expect(next.day, equals(1));
      expect(next.hour, equals(14));
      expect(next.minute, equals(30));
      expect(next.second, equals(45));
      expect(next.isUtc, equals(start.isUtc));
    });

    test('7. computeNextSchedule for Weekly advances exactly 7 calendar days preserving time', () {
      final start = DateTime(2026, 3, 28, 10, 15, 0);
      final next = AutoBackupFrequency.weekly.computeNextSchedule(start);

      expect(next.year, equals(2026));
      expect(next.month, equals(4));
      expect(next.day, equals(4));
      expect(next.hour, equals(10));
      expect(next.minute, equals(15));
      expect(next.second, equals(0));
    });

    test('8. computeNextSchedule for Monthly clamps day to last day of target month (Jan 31 -> Feb 28 in common year)', () {
      final start = DateTime(2025, 1, 31, 9, 0, 0); // 2025 is not a leap year
      final next = AutoBackupFrequency.monthly.computeNextSchedule(start);

      expect(next.year, equals(2025));
      expect(next.month, equals(2));
      expect(next.day, equals(28));
      expect(next.hour, equals(9));
      expect(next.minute, equals(0));
    });

    test('9. computeNextSchedule for Monthly clamps day to Feb 29 in leap year (Jan 31 -> Feb 29 in 2024)', () {
      final start = DateTime(2024, 1, 31, 9, 0, 0); // 2024 is a leap year
      final next = AutoBackupFrequency.monthly.computeNextSchedule(start);

      expect(next.year, equals(2024));
      expect(next.month, equals(2));
      expect(next.day, equals(29));
      expect(next.hour, equals(9));
      expect(next.minute, equals(0));
    });

    test('10. computeNextSchedule for Monthly wraps year correctly (Dec 15 -> Jan 15)', () {
      final start = DateTime.utc(2026, 12, 15, 23, 59, 59);
      final next = AutoBackupFrequency.monthly.computeNextSchedule(start);

      expect(next.year, equals(2027));
      expect(next.month, equals(1));
      expect(next.day, equals(15));
      expect(next.hour, equals(23));
      expect(next.minute, equals(59));
      expect(next.second, equals(59));
      expect(next.isUtc, isTrue);
    });

    test('11. computeNextSchedule throws StateError when called on Off', () {
      expect(
        () => AutoBackupFrequency.off.computeNextSchedule(DateTime.now()),
        throwsStateError,
      );
    });
  });
}

