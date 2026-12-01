import 'dart:async';
import 'package:flutter/widgets.dart';

import '../../repositories/auto_backup_settings_repository.dart';
import '../session_manager.dart';
import 'auto_backup_coordinator.dart';
import 'auto_backup_scheduler.dart';

/// AutoBackupLifecycleObserver — Catches up overdue automated backups when the app resumes.
///
/// Features:
/// 1. Catches up missed backups when the operating system delays, defers, or suppresses background tasks.
/// 2. Zero UI thread blockage: Runs asynchronously in the background without freezing transitions or typing.
/// 3. Debounced: Never triggers on rapid successive resume events (e.g. permission dialogs, app switcher peek).
/// 4. Safe: Only triggers when the user's configured frequency is enabled and the backup is overdue.
class AutoBackupLifecycleObserver with WidgetsBindingObserver {
  final AutoBackupCoordinator _coordinator;
  final AutoBackupSettingsRepository _settingsRepository;
  final SessionManager _sessionManager;
  final AutoBackupScheduler? _scheduler;

  DateTime? _lastResumeCheckTime;
  static const Duration _minCheckInterval = Duration(minutes: 5);
  bool _isProcessing = false;

  AutoBackupLifecycleObserver({
    AutoBackupCoordinator? coordinator,
    AutoBackupSettingsRepository? settingsRepository,
    SessionManager? sessionManager,
    AutoBackupScheduler? scheduler,
  })  : _coordinator = coordinator ?? AutoBackupCoordinator(),
        _settingsRepository =
            settingsRepository ?? AutoBackupSettingsRepository(),
        _sessionManager = sessionManager ?? SessionManager(),
        _scheduler = scheduler;

  /// Registers this observer with [WidgetsBinding].
  void attach() {
    WidgetsBinding.instance.addObserver(this);
  }

  /// Unregisters this observer from [WidgetsBinding].
  void detach() {
    WidgetsBinding.instance.removeObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // Fire-and-forget catch-up check to avoid blocking the main thread
      unawaited(handleAppResumed());
    }
  }

  /// Evaluates whether an overdue backup needs to run on app resume.
  ///
  /// Returns the [AutoBackupResult] if an execution was triggered, or `null` if skipped/debounced.
  Future<AutoBackupResult?> handleAppResumed({
    bool ignoreDebounce = false,
  }) async {
    final nowUtc = DateTime.now().toUtc();

    // 1. Debounce rapid resume triggers
    if (!ignoreDebounce && _lastResumeCheckTime != null) {
      if (nowUtc.difference(_lastResumeCheckTime!) < _minCheckInterval) {
        return null;
      }
    }
    _lastResumeCheckTime = nowUtc;

    // 2. Prevent concurrent evaluations in this observer
    if (_isProcessing) return null;
    _isProcessing = true;

    try {
      final activeUserId = _sessionManager.activeUserId;
      if (activeUserId == null || activeUserId.trim().isEmpty) {
        return null;
      }

      final config = await _settingsRepository.getConfig(activeUserId);
      if (!config.isEnabled) {
        return null;
      }

      // 3. Verify and self-heal missing WorkManager schedule on Android
      final scheduler = _scheduler;
      if (scheduler != null && scheduler.isAndroid) {
        try {
          final isScheduled = await scheduler.isScheduledForUser(activeUserId);
          if (!isScheduled) {
            await scheduler.scheduleForUser(activeUserId);
          }
        } catch (_) {
          // Self-healing error must never crash resume or block catch-up
        }
      }

      // 4. Check eligibility and due status
      final eligibility =
          await _coordinator.checkEligibility(targetUserId: activeUserId);
      if (!eligibility.isEligible || !eligibility.isDue) {
        return null;
      }

      // 5. Run overdue backup
      final result =
          await _coordinator.runBackupIfDue(targetUserId: activeUserId);

      // 6. If successful, synchronize next schedule
      if (result.isSuccess && scheduler != null) {
        await scheduler.scheduleForUser(activeUserId);
      }

      return result;
    } catch (_) {
      return null;
    } finally {
      _isProcessing = false;
    }
  }
}

