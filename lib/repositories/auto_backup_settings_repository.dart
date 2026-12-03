import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/auto_backup_config.dart';
import '../models/auto_backup_frequency.dart';

/// AutoBackupSettingsRepository — Persistent repository for user-scoped Auto Backup settings.
///
/// Guarantees:
/// 1. STRICT USER ISOLATION: Configurations are stored per-user using isolated keys (`autobackup_<userId>_config`).
/// 2. ZERO CROSS-ACCOUNT CONTAMINATION: No shared global auto-backup configuration; switching users never leaks settings.
/// 3. RESILIENT FALLBACKS: Corrupted or missing configurations safely resolve to default [AutoBackupConfig.initial] without crashing.
/// 4. IMMUTABILITY & AUDITABILITY: Clean transition helpers for enabling, modifying, and disabling frequencies while preserving backup history.
class AutoBackupSettingsRepository {
  SharedPreferences? _prefs;

  AutoBackupSettingsRepository({SharedPreferences? prefs}) : _prefs = prefs;

  static const String _keyPrefix = 'autobackup_';
  static const String _keySuffix = '_config';
  static const String _cloudIdsSuffix = '_cloud_file_ids';

  /// Resolves the isolated SharedPreferences key for a specific user ID.
  static String storageKeyForUser(String userId) {
    final trimmed = userId.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError('userId cannot be empty when resolving storage key');
    }
    return '$_keyPrefix$trimmed$_keySuffix';
  }

  Future<SharedPreferences> _getPrefs() async {
    _prefs ??= await SharedPreferences.getInstance();
    return _prefs!;
  }

  /// Forces reloading underlying [SharedPreferences] from disk so background
  /// isolates observe schedule/frequency updates written by another isolate.
  Future<void> reload() async {
    final prefs = await _getPrefs();
    await prefs.reload();
  }

  /// Retrieves the Auto Backup configuration for [userId].
  ///
  /// Returns a clean default [AutoBackupConfig.initial] if:
  /// - The user has no saved configuration (new user).
  /// - The persisted JSON string is malformed or corrupted.
  /// - [userId] is invalid.
  Future<AutoBackupConfig> getConfig(
    String userId, {
    bool reload = false,
  }) async {
    final trimmedId = userId.trim();
    if (trimmedId.isEmpty) {
      return AutoBackupConfig.initial(userId);
    }

    try {
      final prefs = await _getPrefs();
      if (reload) {
        await prefs.reload();
      }
      final key = storageKeyForUser(trimmedId);
      final rawJson = prefs.getString(key);

      if (rawJson == null || rawJson.trim().isEmpty) {
        return AutoBackupConfig.initial(trimmedId);
      }

      final dynamic decoded = jsonDecode(rawJson);
      if (decoded is! Map<String, dynamic>) {
        return AutoBackupConfig.initial(trimmedId);
      }

      final config = AutoBackupConfig.fromJson(decoded);

      // Enforce that the configuration strictly belongs to the requested userId
      if (config.userId != trimmedId) {
        return config.copyWith(userId: trimmedId);
      }

      return config;
    } catch (_) {
      // Safe fallback on any JSON decode or type error
      return AutoBackupConfig.initial(trimmedId);
    }
  }

  /// Persists the complete [config] for its associated user.
  Future<bool> saveConfig(AutoBackupConfig config) async {
    final trimmedId = config.userId.trim();
    if (trimmedId.isEmpty) {
      throw ArgumentError('Cannot save AutoBackupConfig with empty userId');
    }

    final prefs = await _getPrefs();
    final key = storageKeyForUser(trimmedId);
    final jsonStr = config.toJsonString();
    return await prefs.setString(key, jsonStr);
  }

  /// Updates the Auto Backup frequency for [userId] adhering to state transition rules:
  ///
  /// - **Enable (Off -> Daily/Weekly/Monthly)**: Persists frequency, records current UTC [enabledAt], preserves history.
  /// - **Change (Daily <-> Weekly <-> Monthly)**: Updates frequency, preserves [enabledAt] and historical backup timestamps.
  /// - **Disable (Daily/Weekly/Monthly -> Off)**: Sets frequency to [off], preserves history, timestamps, and status.
  /// - **Re-enable (Off -> Daily/Weekly/Monthly)**: Sets new [enabledAt], preserves historical timestamps.
  Future<AutoBackupConfig> updateFrequency(
    String userId,
    AutoBackupFrequency newFrequency,
  ) async {
    final current = await getConfig(userId);

    if (current.frequency == newFrequency) {
      return current;
    }

    final nowUtc = DateTime.now().toUtc();
    AutoBackupConfig updated;

    if (newFrequency == AutoBackupFrequency.off) {
      // Disabling Auto Backup:
      // Turn off schedule, but preserve history and last status for auditability
      updated = current.copyWith(
        frequency: AutoBackupFrequency.off,
      );
    } else if (current.frequency == AutoBackupFrequency.off) {
      // Enabling or Re-enabling Auto Backup:
      // Record new enablement timestamp and reset status if currently inProgress
      updated = current.copyWith(
        frequency: newFrequency,
        enabledAt: nowUtc,
        status: current.status == AutoBackupStatus.inProgress
            ? AutoBackupStatus.idle
            : current.status,
      );
    } else {
      // Changing frequency between active options:
      // Preserve existing enabledAt and backup history
      updated = current.copyWith(
        frequency: newFrequency,
      );
    }

    await saveConfig(updated);
    return updated;
  }

  /// Updates the backup execution [status] and optional [failureReason] for [userId].
  ///
  /// If [status] is [AutoBackupStatus.success], any existing [lastFailureReason] is cleared.
  Future<AutoBackupConfig> updateBackupStatus({
    required String userId,
    required AutoBackupStatus status,
    String? failureReason,
  }) async {
    final current = await getConfig(userId);
    final updated = current.copyWith(
      status: status,
      lastFailureReason: failureReason,
      clearLastFailureReason: status == AutoBackupStatus.success,
    );
    await saveConfig(updated);
    return updated;
  }

  /// Records an attempted backup execution timestamp for [userId].
  Future<AutoBackupConfig> updateLastAttemptedAt(
    String userId,
    DateTime attemptedAt,
  ) async {
    final current = await getConfig(userId);
    final updated = current.copyWith(
      lastAttemptedAt: attemptedAt.toUtc(),
    );
    await saveConfig(updated);
    return updated;
  }

  /// Records a successful backup execution for [userId], updating:
  /// - [lastSuccessfulAt] and [lastAttemptedAt]
  /// - [status] to [AutoBackupStatus.success]
  /// - [lastSuccessfulBackupFilename]
  /// - Clears any previous [lastFailureReason]
  Future<AutoBackupConfig> updateLastSuccessfulAt({
    required String userId,
    required DateTime successfulAt,
    String? backupFilename,
  }) async {
    final current = await getConfig(userId);
    final updated = current.copyWith(
      lastSuccessfulAt: successfulAt.toUtc(),
      lastAttemptedAt: successfulAt.toUtc(),
      status: AutoBackupStatus.success,
      clearLastFailureReason: true,
      lastSuccessfulBackupFilename:
          backupFilename ?? current.lastSuccessfulBackupFilename,
    );
    await saveConfig(updated);
    return updated;
  }

  /// Clears the Auto Backup configuration for [userId] without affecting other users.
  Future<bool> clearUserConfig(String userId) async {
    final trimmedId = userId.trim();
    if (trimmedId.isEmpty) return false;

    final prefs = await _getPrefs();
    final key = storageKeyForUser(trimmedId);
    final cloudKey = '$_keyPrefix$trimmedId$_cloudIdsSuffix';
    await prefs.remove(cloudKey);
    return await prefs.remove(key);
  }

  /// Checks whether a stored configuration exists for [userId].
  Future<bool> hasUserConfig(String userId) async {
    final trimmedId = userId.trim();
    if (trimmedId.isEmpty) return false;

    final prefs = await _getPrefs();
    final key = storageKeyForUser(trimmedId);
    return prefs.containsKey(key);
  }

  /// Records an automated cloud backup remote file ID for [userId].
  Future<bool> recordAutomatedCloudBackupId(
    String userId,
    String remoteFileId,
  ) async {
    final trimmedId = userId.trim();
    final trimmedFileId = remoteFileId.trim();
    if (trimmedId.isEmpty || trimmedFileId.isEmpty) return false;

    final prefs = await _getPrefs();
    final key = '$_keyPrefix$trimmedId$_cloudIdsSuffix';
    final list = prefs.getStringList(key) ?? <String>[];
    if (!list.contains(trimmedFileId)) {
      list.add(trimmedFileId);
      return await prefs.setStringList(key, list);
    }
    return true;
  }

  /// Retrieves the list of automated cloud backup remote file IDs for [userId].
  Future<List<String>> getAutomatedCloudBackupIds(String userId) async {
    final trimmedId = userId.trim();
    if (trimmedId.isEmpty) return const [];

    final prefs = await _getPrefs();
    final key = '$_keyPrefix$trimmedId$_cloudIdsSuffix';
    return prefs.getStringList(key) ?? const [];
  }

  /// Removes an automated cloud backup remote file ID for [userId].
  Future<bool> removeAutomatedCloudBackupId(
    String userId,
    String remoteFileId,
  ) async {
    final trimmedId = userId.trim();
    final trimmedFileId = remoteFileId.trim();
    if (trimmedId.isEmpty || trimmedFileId.isEmpty) return false;

    final prefs = await _getPrefs();
    final key = '$_keyPrefix$trimmedId$_cloudIdsSuffix';
    final list = prefs.getStringList(key) ?? <String>[];
    if (list.remove(trimmedFileId)) {
      return await prefs.setStringList(key, list);
    }
    return false;
  }
}

