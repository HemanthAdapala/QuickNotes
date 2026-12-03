import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:workmanager/workmanager.dart';

import '../../models/session_type.dart';
import '../../repositories/auto_backup_settings_repository.dart';
import '../session_manager.dart';
import 'auto_backup_coordinator.dart';

/// Top-level task name identifier for automated backup background jobs.
const String autoBackupTaskName = 'com.quicknotes.app.autobackup.task';

/// Background task tag used for grouping and canceling.
const String autoBackupTaskTag = 'quick_notes_autobackup';

/// Abstract adapter interface for background scheduling (enables isolated unit testing).
abstract class BackgroundWorkScheduler {
  Future<void> initialize(Function callbackDispatcher);

  Future<void> registerOneOffTask(
    String uniqueName,
    String taskName, {
    String? tag,
    ExistingWorkPolicy? existingWorkPolicy,
    Duration? initialDelay,
    Constraints? constraints,
    BackoffPolicy? backoffPolicy,
    Duration? backoffPolicyDelay,
    Map<String, dynamic>? inputData,
  });

  Future<void> cancelByUniqueName(String uniqueName);

  Future<void> cancelAll();

  Future<bool> isScheduledByUniqueName(String uniqueName);
}

/// Production implementation of [BackgroundWorkScheduler] backed by [Workmanager].
class WorkmanagerPlatformScheduler implements BackgroundWorkScheduler {
  final Workmanager _workmanager = Workmanager();

  @override
  Future<void> initialize(Function callbackDispatcher) {
    return _workmanager.initialize(callbackDispatcher);
  }

  @override
  Future<void> registerOneOffTask(
    String uniqueName,
    String taskName, {
    String? tag,
    ExistingWorkPolicy? existingWorkPolicy,
    Duration? initialDelay,
    Constraints? constraints,
    BackoffPolicy? backoffPolicy,
    Duration? backoffPolicyDelay,
    Map<String, dynamic>? inputData,
  }) {
    return _workmanager.registerOneOffTask(
      uniqueName,
      taskName,
      tag: tag,
      existingWorkPolicy: existingWorkPolicy ?? ExistingWorkPolicy.replace,
      initialDelay: initialDelay ?? Duration.zero,
      constraints: constraints,
      backoffPolicy: backoffPolicy ?? BackoffPolicy.exponential,
      backoffPolicyDelay: backoffPolicyDelay ?? const Duration(minutes: 15),
      inputData: inputData,
    );
  }

  @override
  Future<void> cancelByUniqueName(String uniqueName) {
    return _workmanager.cancelByUniqueName(uniqueName);
  }

  @override
  Future<void> cancelAll() {
    return _workmanager.cancelAll();
  }

  @override
  Future<bool> isScheduledByUniqueName(String uniqueName) async {
    try {
      return await _workmanager.isScheduledByUniqueName(uniqueName);
    } catch (_) {
      return false;
    }
  }
}

/// Top-level callback dispatcher for WorkManager execution.
///
/// Must be annotated with `@pragma('vm:entry-point')` so the Dart AOT compiler
/// does not tree-shake this entrypoint when invoked from background isolates.
@pragma('vm:entry-point')
void autoBackupCallbackDispatcher() {
  Workmanager().executeTask((taskName, inputData) async {
    return await executeAutoBackupTask(
      taskName: taskName,
      inputData: inputData,
    );
  });
}

/// Background task execution logic invoked by the background isolate.
///
/// Guarantees:
/// 1. Dynamic active session resolution at execution time (never blindly trusts scheduled user ID).
/// 2. Aborts safely on session mismatch (prevents cross-account data leakage).
/// 3. Automatically reschedules the next calendar backup upon confirmed success.
/// 4. Differentiates retryable failures (returns `false` for WorkManager exponential backoff)
///    from non-retryable failures (returns `true` to prevent battery-draining loops).
@pragma('vm:entry-point')
Future<bool> executeAutoBackupTask({
  required String taskName,
  Map<String, dynamic>? inputData,
  AutoBackupCoordinator? coordinator,
  SessionManager? sessionManager,
  AutoBackupSettingsRepository? settingsRepository,
  AutoBackupScheduler? scheduler,
}) async {
  WidgetsFlutterBinding.ensureInitialized();

  try {
    final sessManager = sessionManager ?? SessionManager();
    await sessManager.reload();

    // 1. Resolve current active user dynamically from freshly reloaded state
    final activeUserId = sessManager.activeUserId;
    if (activeUserId == null || activeUserId.trim().isEmpty) {
      // No active session: complete work cleanly without infinite retries
      return true;
    }

    // 2. Validate against scheduled user payload if present
    final scheduledUserId = inputData?['userId'] as String?;
    if (scheduledUserId != null &&
        scheduledUserId.trim().isNotEmpty &&
        scheduledUserId.trim() != activeUserId.trim()) {
      // User has switched accounts since scheduling: abort to avoid cross-user backup
      return true;
    }

    // 3. Delegate execution strictly to AutoBackupCoordinator
    final effectiveSettingsRepo =
        settingsRepository ?? AutoBackupSettingsRepository();
    await effectiveSettingsRepo.reload();

    final coord = coordinator ??
        AutoBackupCoordinator(
          sessionManager: sessManager,
          settingsRepository: effectiveSettingsRepo,
        );
    final result = await coord.runBackupIfDue(targetUserId: activeUserId);

    if (result.isSuccess) {
      // Successfully backed up: recalculate calendar schedule and register next occurrence
      final sched = scheduler ??
          AutoBackupScheduler(
            sessionManager: sessManager,
            settingsRepository: effectiveSettingsRepo,
          );
      await sched.scheduleForUser(activeUserId);
      return true;
    } else if (result.isReauthRequired) {
      // Re-authentication or missing/revoked Google identity: do not spin in background retry loop
      return true;
    } else if (result.isLocked) {
      // Another operation is currently running: do not fight for the lock
      return true;
    } else if (result.isSkipped) {
      // Not due, frequency is disabled, or active user no longer exists: complete safely
      return true;
    } else {
      // Non-retryable permanent environmental / identity errors: do not loop infinitely in background
      final err = result.error?.toLowerCase() ?? '';
      if (err.contains('disk space') ||
          err.contains('insufficient disk') ||
          err.contains('no longer exists') ||
          err.contains('identity mismatch') ||
          err.contains('missing google identity')) {
        return true;
      }

      // Recoverable error (e.g. temporary network error on cloud upload or Play Services hiccup):
      // Return false to let WorkManager apply its exponential backoff retry policy
      return false;
    }
  } catch (_) {
    // Unexpected error: return false for retry
    return false;
  }
}

/// AutoBackupScheduler — Manages background task scheduling independently of execution.
///
/// Responsibilities:
/// 1. Reads user-scoped [AutoBackupConfig] and verifies frequency is enabled.
/// 2. Calculates exact calendar-aware execution windows (Daily, Weekly, Monthly).
/// 3. Registers platform background tasks via [Workmanager] with appropriate network/battery constraints.
/// 4. Cancels obsolete background jobs when frequency is set to Off or user changes.
/// 5. Never executes backups directly; coordinates strictly with [AutoBackupCoordinator].
class AutoBackupScheduler {
  final AutoBackupSettingsRepository _settingsRepository;
  final SessionManager _sessionManager;
  final BackgroundWorkScheduler _scheduler;
  final bool? _isAndroid;

  bool get isAndroid =>
      _isAndroid ??
      (!kIsWeb && defaultTargetPlatform == TargetPlatform.android);

  bool _isInitialized = false;

  bool get isInitialized => _isInitialized;

  AutoBackupScheduler({
    AutoBackupSettingsRepository? settingsRepository,
    SessionManager? sessionManager,
    BackgroundWorkScheduler? scheduler,
    bool? isAndroid,
  })  : _settingsRepository =
            settingsRepository ?? AutoBackupSettingsRepository(),
        _sessionManager = sessionManager ?? SessionManager(),
        _scheduler = scheduler ?? WorkmanagerPlatformScheduler(),
        _isAndroid = isAndroid;

  /// Resolves the unique task name for a user.
  static String uniqueTaskNameForUser(String userId) =>
      'autobackup_${userId.trim()}_task';

  /// Initializes the background work manager plugin.
  ///
  /// Safely no-ops outside of Android.
  Future<void> initialize({Function? customCallbackDispatcher}) async {
    if (!isAndroid || _isInitialized) return;
    try {
      await _scheduler.initialize(
        customCallbackDispatcher ?? autoBackupCallbackDispatcher,
      );
      _isInitialized = true;
    } catch (_) {
      // Fault tolerance: initialization errors do not crash startup
    }
  }

  /// Calculates the next calendar execution date and schedules a one-off background task.
  ///
  /// Returns `true` if scheduled, `false` if user is disabled or invalid.
  /// Safely no-ops and returns `false` outside of Android.
  Future<bool> scheduleForUser(String userId) async {
    if (!isAndroid) return false;
    final trimmedId = userId.trim();
    if (trimmedId.isEmpty) return false;

    final config = await _settingsRepository.getConfig(trimmedId);
    if (!config.isEnabled) {
      await cancelForUser(trimmedId);
      return false;
    }

    final nowUtc = DateTime.now().toUtc();
    final referenceTime = config.lastSuccessfulAt ?? config.enabledAt ?? nowUtc;

    DateTime nextScheduled;
    try {
      nextScheduled = config.frequency.computeNextSchedule(referenceTime);
    } catch (_) {
      return false;
    }

    // Determine initial delay
    Duration initialDelay;
    if (nextScheduled.isBefore(nowUtc)) {
      initialDelay = Duration.zero;
    } else {
      initialDelay = nextScheduled.difference(nowUtc);
    }

    // Apply network constraints: Google Drive requires internet, local offline does not
    final isGoogle = _sessionManager.activeSessionType == SessionType.google;
    final constraints = Constraints(
      networkType: isGoogle ? NetworkType.connected : NetworkType.notRequired,
      requiresBatteryNotLow: true,
      requiresStorageNotLow: true,
    );

    final uniqueName = uniqueTaskNameForUser(trimmedId);

    try {
      await _scheduler.registerOneOffTask(
        uniqueName,
        autoBackupTaskName,
        tag: autoBackupTaskTag,
        existingWorkPolicy: ExistingWorkPolicy.replace,
        initialDelay: initialDelay,
        constraints: constraints,
        backoffPolicy: BackoffPolicy.exponential,
        backoffPolicyDelay: const Duration(minutes: 15),
        inputData: {'userId': trimmedId},
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Checks whether a background task is currently scheduled in WorkManager for [userId].
  ///
  /// Safely no-ops and returns `false` outside of Android.
  Future<bool> isScheduledForUser(String userId) async {
    if (!isAndroid) return false;
    final trimmedId = userId.trim();
    if (trimmedId.isEmpty) return false;
    try {
      final uniqueName = uniqueTaskNameForUser(trimmedId);
      return await _scheduler.isScheduledByUniqueName(uniqueName);
    } catch (_) {
      return false;
    }
  }

  /// Cancels any scheduled background task for [userId].
  ///
  /// Safely no-ops outside of Android.
  Future<void> cancelForUser(String userId) async {
    if (!isAndroid) return;
    final trimmedId = userId.trim();
    if (trimmedId.isEmpty) return;
    try {
      await _scheduler.cancelByUniqueName(uniqueTaskNameForUser(trimmedId));
    } catch (_) {}
  }

  /// Recalculates and reschedules the backup task for [userId].
  Future<bool> rescheduleForUser(String userId) async {
    return await scheduleForUser(userId);
  }

  /// Cancels all scheduled background tasks across all users.
  ///
  /// Safely no-ops outside of Android.
  Future<void> cancelAll() async {
    if (!isAndroid) return;
    try {
      await _scheduler.cancelAll();
    } catch (_) {}
  }

  /// Synchronizes scheduling when the user changes their auto-backup frequency.
  ///
  /// Safely no-ops outside of Android.
  Future<void> handleFrequencyChanged(String userId) async {
    if (!isAndroid) return;
    final trimmedId = userId.trim();
    if (trimmedId.isEmpty) return;

    final config = await _settingsRepository.getConfig(trimmedId);
    if (!config.isEnabled) {
      await cancelForUser(trimmedId);
    } else {
      await scheduleForUser(trimmedId);
    }
  }
}
