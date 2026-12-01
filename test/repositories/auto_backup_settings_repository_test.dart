import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:quick_notes/models/auto_backup_config.dart';
import 'package:quick_notes/models/auto_backup_frequency.dart';
import 'package:quick_notes/repositories/auto_backup_settings_repository.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AutoBackupSettingsRepository repository;

  const userA = 'usr_alice_111';
  const userB = 'usr_bob_222';

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    repository = AutoBackupSettingsRepository();
  });

  group('AutoBackupSettingsRepository Tests', () {
    test('1. New user receives Off by default with clean initial state', () async {
      final config = await repository.getConfig(userA);

      expect(config.userId, equals(userA));
      expect(config.frequency, equals(AutoBackupFrequency.off));
      expect(config.isEnabled, isFalse);
      expect(config.enabledAt, isNull);
      expect(config.lastAttemptedAt, isNull);
      expect(config.lastSuccessfulAt, isNull);
      expect(config.status, equals(AutoBackupStatus.idle));
      expect(config.lastFailureReason, isNull);
      expect(config.lastSuccessfulBackupFilename, isNull);
    });

    test('2. User A settings are strictly independent of User B (Account Isolation)', () async {
      // Configure User A to Daily
      await repository.updateFrequency(userA, AutoBackupFrequency.daily);
      await repository.updateBackupStatus(
        userId: userA,
        status: AutoBackupStatus.success,
      );

      // User B should remain in default clean state
      final configB = await repository.getConfig(userB);
      expect(configB.userId, equals(userB));
      expect(configB.frequency, equals(AutoBackupFrequency.off));
      expect(configB.isEnabled, isFalse);
      expect(configB.status, equals(AutoBackupStatus.idle));

      // User A should retain its Daily configuration
      final configA = await repository.getConfig(userA);
      expect(configA.userId, equals(userA));
      expect(configA.frequency, equals(AutoBackupFrequency.daily));
      expect(configA.isEnabled, isTrue);
      expect(configA.status, equals(AutoBackupStatus.success));

      // Configure User B to Monthly
      await repository.updateFrequency(userB, AutoBackupFrequency.monthly);

      // Verify again that User A and User B maintain distinct configurations
      final updatedA = await repository.getConfig(userA);
      final updatedB = await repository.getConfig(userB);

      expect(updatedA.frequency, equals(AutoBackupFrequency.daily));
      expect(updatedB.frequency, equals(AutoBackupFrequency.monthly));
    });

    test('3. Daily frequency persists correctly', () async {
      final saved = await repository.updateFrequency(userA, AutoBackupFrequency.daily);
      expect(saved.frequency, equals(AutoBackupFrequency.daily));
      expect(saved.isEnabled, isTrue);
      expect(saved.enabledAt, isNotNull);

      final retrieved = await repository.getConfig(userA);
      expect(retrieved.frequency, equals(AutoBackupFrequency.daily));
      expect(retrieved.isEnabled, isTrue);
      expect(retrieved.enabledAt, equals(saved.enabledAt));
    });

    test('4. Weekly frequency persists correctly', () async {
      final saved = await repository.updateFrequency(userA, AutoBackupFrequency.weekly);
      expect(saved.frequency, equals(AutoBackupFrequency.weekly));
      expect(saved.isEnabled, isTrue);

      final retrieved = await repository.getConfig(userA);
      expect(retrieved.frequency, equals(AutoBackupFrequency.weekly));
      expect(retrieved.isEnabled, isTrue);
    });

    test('5. Monthly frequency persists correctly', () async {
      final saved = await repository.updateFrequency(userA, AutoBackupFrequency.monthly);
      expect(saved.frequency, equals(AutoBackupFrequency.monthly));
      expect(saved.isEnabled, isTrue);

      final retrieved = await repository.getConfig(userA);
      expect(retrieved.frequency, equals(AutoBackupFrequency.monthly));
      expect(retrieved.isEnabled, isTrue);
    });

    test('6. Off correctly disables automatic backup', () async {
      // First enable daily
      await repository.updateFrequency(userA, AutoBackupFrequency.daily);
      expect((await repository.getConfig(userA)).isEnabled, isTrue);

      // Now set to Off
      final disabled = await repository.updateFrequency(userA, AutoBackupFrequency.off);
      expect(disabled.frequency, equals(AutoBackupFrequency.off));
      expect(disabled.isEnabled, isFalse);

      final retrieved = await repository.getConfig(userA);
      expect(retrieved.frequency, equals(AutoBackupFrequency.off));
      expect(retrieved.isEnabled, isFalse);
    });

    test('7. Changing frequency preserves backup history and enablement timestamp', () async {
      // 1. Enable daily
      final initial = await repository.updateFrequency(userA, AutoBackupFrequency.daily);
      final originalEnabledAt = initial.enabledAt;

      // 2. Record a successful backup
      final successTime = DateTime.utc(2026, 11, 4, 15, 0, 0);
      await repository.updateLastSuccessfulAt(
        userId: userA,
        successfulAt: successTime,
        backupFilename: 'backup_user_a_001.qnb',
      );

      // 3. Change frequency Daily -> Weekly
      final switched = await repository.updateFrequency(userA, AutoBackupFrequency.weekly);

      expect(switched.frequency, equals(AutoBackupFrequency.weekly));
      expect(switched.isEnabled, isTrue);
      expect(switched.enabledAt, equals(originalEnabledAt));
      expect(switched.lastSuccessfulAt, equals(successTime));
      expect(switched.lastAttemptedAt, equals(successTime));
      expect(switched.lastSuccessfulBackupFilename, equals('backup_user_a_001.qnb'));
      expect(switched.status, equals(AutoBackupStatus.success));

      // 4. Change frequency Weekly -> Monthly
      final switchedMonthly = await repository.updateFrequency(userA, AutoBackupFrequency.monthly);
      expect(switchedMonthly.frequency, equals(AutoBackupFrequency.monthly));
      expect(switchedMonthly.lastSuccessfulAt, equals(successTime));
      expect(switchedMonthly.lastSuccessfulBackupFilename, equals('backup_user_a_001.qnb'));
    });

    test('8. Disabling and re-enabling preserves previous backup history and updates enabledAt', () async {
      // 1. Enable daily
      final firstEnabled = await repository.updateFrequency(userA, AutoBackupFrequency.daily);
      final firstEnabledAt = firstEnabled.enabledAt;

      // 2. Perform successful backup
      final successTime = DateTime.utc(2026, 11, 4, 16, 30, 0);
      await repository.updateLastSuccessfulAt(
        userId: userA,
        successfulAt: successTime,
        backupFilename: 'archive_001.qnb',
      );

      // 3. Disable Auto Backup (set to Off)
      final disabled = await repository.updateFrequency(userA, AutoBackupFrequency.off);
      expect(disabled.isEnabled, isFalse);
      expect(disabled.lastSuccessfulAt, equals(successTime));
      expect(disabled.lastSuccessfulBackupFilename, equals('archive_001.qnb'));

      // Wait a tiny bit to ensure new timestamp changes if needed
      await Future.delayed(const Duration(milliseconds: 10));

      // 4. Re-enable Auto Backup (set to Daily)
      final reEnabled = await repository.updateFrequency(userA, AutoBackupFrequency.daily);

      expect(reEnabled.isEnabled, isTrue);
      expect(reEnabled.frequency, equals(AutoBackupFrequency.daily));
      expect(reEnabled.lastSuccessfulAt, equals(successTime));
      expect(reEnabled.lastSuccessfulBackupFilename, equals('archive_001.qnb'));
      expect(reEnabled.enabledAt, isNotNull);
      expect(reEnabled.enabledAt!.isAfter(firstEnabledAt!), isTrue);
    });

    test('9. Malformed persisted JSON does not crash the application and falls back to default', () async {
      final prefs = await SharedPreferences.getInstance();
      final key = AutoBackupSettingsRepository.storageKeyForUser(userA);

      // Write corrupt string into SharedPreferences
      await prefs.setString(key, '{"not_valid_json: 1234, {corrupt}');

      final config = await repository.getConfig(userA);

      expect(config.userId, equals(userA));
      expect(config.frequency, equals(AutoBackupFrequency.off));
      expect(config.isEnabled, isFalse);
      expect(config.status, equals(AutoBackupStatus.idle));
    });

    test('10. Missing optional fields in JSON are handled safely with defaults', () async {
      final prefs = await SharedPreferences.getInstance();
      final key = AutoBackupSettingsRepository.storageKeyForUser(userA);

      // Write sparse JSON missing optional timestamps and status
      final sparseMap = {
        'userId': userA,
        'frequency': 'weekly',
      };
      await prefs.setString(key, jsonEncode(sparseMap));

      final config = await repository.getConfig(userA);

      expect(config.userId, equals(userA));
      expect(config.frequency, equals(AutoBackupFrequency.weekly));
      expect(config.isEnabled, isTrue);
      expect(config.enabledAt, isNull);
      expect(config.lastAttemptedAt, isNull);
      expect(config.lastSuccessfulAt, isNull);
      expect(config.status, equals(AutoBackupStatus.idle));
      expect(config.lastFailureReason, isNull);
      expect(config.lastSuccessfulBackupFilename, isNull);
    });

    test('11. Clearing User A configuration does not affect User B', () async {
      // Set configs for both users
      await repository.updateFrequency(userA, AutoBackupFrequency.daily);
      await repository.updateFrequency(userB, AutoBackupFrequency.weekly);

      expect(await repository.hasUserConfig(userA), isTrue);
      expect(await repository.hasUserConfig(userB), isTrue);

      // Clear User A
      final clearedA = await repository.clearUserConfig(userA);
      expect(clearedA, isTrue);

      // User A is now cleared
      expect(await repository.hasUserConfig(userA), isFalse);
      final configA = await repository.getConfig(userA);
      expect(configA.frequency, equals(AutoBackupFrequency.off));

      // User B is completely untouched
      expect(await repository.hasUserConfig(userB), isTrue);
      final configB = await repository.getConfig(userB);
      expect(configB.frequency, equals(AutoBackupFrequency.weekly));
      expect(configB.isEnabled, isTrue);
    });

    test('12. DateTime values survive serialization and deserialization', () async {
      final tEnabled = DateTime.utc(2026, 11, 4, 8, 30, 0);
      final tAttempted = DateTime.utc(2026, 11, 4, 9, 0, 0);
      final tSuccess = DateTime.utc(2026, 11, 4, 9, 2, 0);

      final config = AutoBackupConfig(
        userId: userA,
        frequency: AutoBackupFrequency.daily,
        enabledAt: tEnabled,
        lastAttemptedAt: tAttempted,
        lastSuccessfulAt: tSuccess,
        status: AutoBackupStatus.success,
        lastSuccessfulBackupFilename: 'quick_notes_backup_20261104_090200.qnb',
      );

      await repository.saveConfig(config);

      final retrieved = await repository.getConfig(userA);

      expect(retrieved.enabledAt, equals(tEnabled));
      expect(retrieved.enabledAt!.isUtc, isTrue);
      expect(retrieved.lastAttemptedAt, equals(tAttempted));
      expect(retrieved.lastAttemptedAt!.isUtc, isTrue);
      expect(retrieved.lastSuccessfulAt, equals(tSuccess));
      expect(retrieved.lastSuccessfulAt!.isUtc, isTrue);
    });

    test('13. Invalid frequency values fall back safely to Off', () async {
      final prefs = await SharedPreferences.getInstance();
      final key = AutoBackupSettingsRepository.storageKeyForUser(userA);

      final badMap = {
        'userId': userA,
        'frequency': 'every_two_minutes',
      };
      await prefs.setString(key, jsonEncode(badMap));

      final config = await repository.getConfig(userA);
      expect(config.frequency, equals(AutoBackupFrequency.off));
      expect(config.isEnabled, isFalse);
    });

    test('14. updateBackupStatus updates status and manages lastFailureReason cleanly', () async {
      // 1. Set failed status with sanitized reason
      await repository.updateBackupStatus(
        userId: userA,
        status: AutoBackupStatus.failed,
        failureReason: 'Exception: Failed to open C:\\Users\\test\\data.db',
      );

      var config = await repository.getConfig(userA);
      expect(config.status, equals(AutoBackupStatus.failed));
      expect(config.lastFailureReason, isNot(contains(r'C:\Users')));
      expect(config.lastFailureReason, contains('[path]'));

      // 2. Set success status -> automatically clears lastFailureReason
      await repository.updateBackupStatus(
        userId: userA,
        status: AutoBackupStatus.success,
      );

      config = await repository.getConfig(userA);
      expect(config.status, equals(AutoBackupStatus.success));
      expect(config.lastFailureReason, isNull);
    });

    test('15. updateLastAttemptedAt updates attempt timestamp without altering other fields', () async {
      await repository.updateFrequency(userA, AutoBackupFrequency.daily);
      final attemptTime = DateTime.utc(2026, 11, 4, 18, 0, 0);

      final updated = await repository.updateLastAttemptedAt(userA, attemptTime);
      expect(updated.lastAttemptedAt, equals(attemptTime));
      expect(updated.frequency, equals(AutoBackupFrequency.daily));

      final retrieved = await repository.getConfig(userA);
      expect(retrieved.lastAttemptedAt, equals(attemptTime));
    });

    test('16. Empty or invalid userId handling', () async {
      expect(() => repository.saveConfig(const AutoBackupConfig(userId: '')), throwsArgumentError);
      expect(() => repository.saveConfig(const AutoBackupConfig(userId: '   ')), throwsArgumentError);
      expect(() => AutoBackupSettingsRepository.storageKeyForUser(''), throwsArgumentError);

      final emptyConfig = await repository.getConfig('');
      expect(emptyConfig.userId, equals(''));
      expect(emptyConfig.frequency, equals(AutoBackupFrequency.off));

      final cleared = await repository.clearUserConfig('');
      expect(cleared, isFalse);
    });
  });
}

