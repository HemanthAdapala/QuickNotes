import 'package:flutter_test/flutter_test.dart';
import 'package:quick_notes/models/auto_backup_config.dart';
import 'package:quick_notes/models/auto_backup_frequency.dart';

void main() {
  group('AutoBackupStatus Tests', () {
    test('1. Status values serialize to stable strings and have labels', () {
      expect(AutoBackupStatus.idle.toValue(), equals('idle'));
      expect(AutoBackupStatus.scheduled.toValue(), equals('scheduled'));
      expect(AutoBackupStatus.inProgress.toValue(), equals('in_progress'));
      expect(AutoBackupStatus.success.toValue(), equals('success'));
      expect(AutoBackupStatus.failed.toValue(), equals('failed'));
      expect(AutoBackupStatus.reauthRequired.toValue(), equals('reauth_required'));

      expect(AutoBackupStatus.idle.label, equals('Idle'));
      expect(AutoBackupStatus.scheduled.label, equals('Scheduled'));
      expect(AutoBackupStatus.inProgress.label, equals('In Progress'));
      expect(AutoBackupStatus.success.label, equals('Success'));
      expect(AutoBackupStatus.failed.label, equals('Failed'));
      expect(AutoBackupStatus.reauthRequired.label, equals('Re-authentication Required'));
    });

    test('2. Status fromValue parses valid and case-insensitive strings', () {
      expect(AutoBackupStatus.fromValue('idle'), equals(AutoBackupStatus.idle));
      expect(AutoBackupStatus.fromValue('SCHEDULED'), equals(AutoBackupStatus.scheduled));
      expect(AutoBackupStatus.fromValue('in_progress'), equals(AutoBackupStatus.inProgress));
      expect(AutoBackupStatus.fromValue('inprogress'), equals(AutoBackupStatus.inProgress));
      expect(AutoBackupStatus.fromValue('success'), equals(AutoBackupStatus.success));
      expect(AutoBackupStatus.fromValue('failed'), equals(AutoBackupStatus.failed));
      expect(AutoBackupStatus.fromValue('reauth_required'), equals(AutoBackupStatus.reauthRequired));
      expect(AutoBackupStatus.fromValue('reauthrequired'), equals(AutoBackupStatus.reauthRequired));
    });

    test('3. Status fromValue safely defaults to idle on null or unrecognized values', () {
      expect(AutoBackupStatus.fromValue(null), equals(AutoBackupStatus.idle));
      expect(AutoBackupStatus.fromValue(''), equals(AutoBackupStatus.idle));
      expect(AutoBackupStatus.fromValue('unknown'), equals(AutoBackupStatus.idle));
      expect(AutoBackupStatus.fromValue('123'), equals(AutoBackupStatus.idle));
    });
  });

  group('AutoBackupConfig Model Tests', () {
    test('1. initial() creates expected clean default state for a new user', () {
      final config = AutoBackupConfig.initial('usr_test_123');

      expect(config.userId, equals('usr_test_123'));
      expect(config.frequency, equals(AutoBackupFrequency.off));
      expect(config.isEnabled, isFalse);
      expect(config.enabledAt, isNull);
      expect(config.lastAttemptedAt, isNull);
      expect(config.lastSuccessfulAt, isNull);
      expect(config.status, equals(AutoBackupStatus.idle));
      expect(config.lastFailureReason, isNull);
      expect(config.lastSuccessfulBackupFilename, isNull);
    });

    test('2. toJson and fromJson round-trip perfectly preserves all fields and UTC DateTimes', () {
      final enabledAt = DateTime.utc(2026, 11, 4, 12, 0, 0);
      final lastAttemptedAt = DateTime.utc(2026, 11, 4, 13, 0, 0);
      final lastSuccessfulAt = DateTime.utc(2026, 11, 4, 13, 1, 0);

      final original = AutoBackupConfig(
        userId: 'usr_alice_456',
        frequency: AutoBackupFrequency.daily,
        enabledAt: enabledAt,
        lastAttemptedAt: lastAttemptedAt,
        lastSuccessfulAt: lastSuccessfulAt,
        status: AutoBackupStatus.success,
        lastFailureReason: null,
        lastSuccessfulBackupFilename: 'quick_notes_backup_20261104_130100.qnb',
      );

      final json = original.toJson();
      expect(json['userId'], equals('usr_alice_456'));
      expect(json['frequency'], equals('daily'));
      expect(json['isEnabled'], isTrue);
      expect(json['enabledAt'], equals('2026-11-04T12:00:00.000Z'));
      expect(json['lastAttemptedAt'], equals('2026-11-04T13:00:00.000Z'));
      expect(json['lastSuccessfulAt'], equals('2026-11-04T13:01:00.000Z'));
      expect(json['status'], equals('success'));
      expect(json['lastSuccessfulBackupFilename'], equals('quick_notes_backup_20261104_130100.qnb'));

      final restored = AutoBackupConfig.fromJson(json);
      expect(restored, equals(original));
      expect(restored.enabledAt?.isUtc, isTrue);
      expect(restored.lastAttemptedAt?.isUtc, isTrue);
      expect(restored.lastSuccessfulAt?.isUtc, isTrue);
    });

    test('3. fromJson safely handles missing and null fields with resilient defaults', () {
      final minimalJson = <String, dynamic>{
        'userId': 'usr_minimal',
      };

      final config = AutoBackupConfig.fromJson(minimalJson);

      expect(config.userId, equals('usr_minimal'));
      expect(config.frequency, equals(AutoBackupFrequency.off));
      expect(config.isEnabled, isFalse);
      expect(config.enabledAt, isNull);
      expect(config.lastAttemptedAt, isNull);
      expect(config.lastSuccessfulAt, isNull);
      expect(config.status, equals(AutoBackupStatus.idle));
      expect(config.lastFailureReason, isNull);
      expect(config.lastSuccessfulBackupFilename, isNull);
    });

    test('4. fromJson handles malformed frequency and status by falling back safely', () {
      final badJson = <String, dynamic>{
        'userId': 'usr_bad_fields',
        'frequency': 'nonexistent_frequency',
        'status': 'corrupt_status_xyz',
        'enabledAt': 'invalid-date-string',
      };

      final config = AutoBackupConfig.fromJson(badJson);

      expect(config.userId, equals('usr_bad_fields'));
      expect(config.frequency, equals(AutoBackupFrequency.off));
      expect(config.status, equals(AutoBackupStatus.idle));
      expect(config.enabledAt, isNull);
    });

    test('5. sanitizeFailureReason masks paths, strips prefixes and credential terms', () {
      expect(AutoBackupConfig.sanitizeFailureReason(null), isNull);
      expect(AutoBackupConfig.sanitizeFailureReason(''), isNull);
      expect(AutoBackupConfig.sanitizeFailureReason('   '), isNull);

      // Prefix removal
      expect(
        AutoBackupConfig.sanitizeFailureReason('Exception: Socket connection timed out'),
        equals('Socket connection timed out'),
      );
      expect(
        AutoBackupConfig.sanitizeFailureReason('Error: Database is locked'),
        equals('Database is locked'),
      );

      // Path masking
      const posixPathError = 'Cannot open /data/user/0/com.quicknotes.app/databases/quick_notes.db for writing';
      final sanitizedPosix = AutoBackupConfig.sanitizeFailureReason(posixPathError);
      expect(sanitizedPosix, isNot(contains('/data/user/0')));
      expect(sanitizedPosix, contains('[path]'));

      const winPathError = r'Cannot read C:\Users\heman\Documents\backup.qnb';
      final sanitizedWin = AutoBackupConfig.sanitizeFailureReason(winPathError);
      expect(sanitizedWin, isNot(contains(r'C:\Users')));
      expect(sanitizedWin, contains('[path]'));

      // Credential term stripping
      expect(
        AutoBackupConfig.sanitizeFailureReason('Invalid Bearer token provided'),
        equals('Authentication error occurred. Please reconnect your account.'),
      );
      expect(
        AutoBackupConfig.sanitizeFailureReason('Failed to read auth_access_token secret'),
        equals('Authentication error occurred. Please reconnect your account.'),
      );
    });

    test('6. copyWith works properly with field replacements and clear flags', () {
      final initial = AutoBackupConfig.initial('usr_copy_test');

      final enabled = initial.copyWith(
        frequency: AutoBackupFrequency.weekly,
        enabledAt: DateTime.utc(2026, 11, 4, 10, 0, 0),
        status: AutoBackupStatus.scheduled,
      );

      expect(enabled.frequency, equals(AutoBackupFrequency.weekly));
      expect(enabled.isEnabled, isTrue);
      expect(enabled.enabledAt, equals(DateTime.utc(2026, 11, 4, 10, 0, 0)));
      expect(enabled.status, equals(AutoBackupStatus.scheduled));

      final cleared = enabled.copyWith(
        clearEnabledAt: true,
        frequency: AutoBackupFrequency.off,
      );

      expect(cleared.frequency, equals(AutoBackupFrequency.off));
      expect(cleared.isEnabled, isFalse);
      expect(cleared.enabledAt, isNull);
      expect(cleared.status, equals(AutoBackupStatus.scheduled));
    });

    test('7. Equality, hashCode and toString behave deterministically', () {
      const a = AutoBackupConfig(userId: 'u1', frequency: AutoBackupFrequency.daily);
      const b = AutoBackupConfig(userId: 'u1', frequency: AutoBackupFrequency.daily);
      const c = AutoBackupConfig(userId: 'u2', frequency: AutoBackupFrequency.daily);

      expect(a, equals(b));
      expect(a.hashCode, equals(b.hashCode));
      expect(a, isNot(equals(c)));
      expect(a.toString(), contains('AutoBackupConfig'));
    });
  });
}

