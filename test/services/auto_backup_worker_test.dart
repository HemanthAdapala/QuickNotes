import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:quick_notes/models/session_state.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/services/backup/auto_backup_coordinator.dart';
import 'package:quick_notes/services/backup/auto_backup_scheduler.dart';
import 'package:quick_notes/services/session_manager.dart';

class FakeSessionManager implements SessionManager {
  @override
  String? activeUserId;

  @override
  SessionType activeSessionType = SessionType.offline;

  @override
  bool get isLoggedIn => activeUserId != null && activeUserId!.isNotEmpty;

  @override
  bool get isOffline => activeSessionType == SessionType.offline;

  @override
  bool get hasEstablishedSession => true;

  @override
  Future<void> markSessionEstablished({String? userId}) async {}

  @override
  void resetForTesting() {}

  @override
  bool get isAuthenticated =>
      activeSessionType != SessionType.offline && isLoggedIn;

  @override
  String get userId => activeUserId ?? '';

  @override
  String get provider => activeSessionType.toValue();

  @override
  bool get isInitialized => true;

  @override
  Future<void> init() async {}

  @override
  bool get hasCompletedOnboarding => true;

  @override
  Future<void> setOnboardingCompleted() async {}

  @override
  SessionState get currentSessionState =>
      isOffline ? SessionState.offline : SessionState.authenticated;

  @override
  Future<void> saveSession({
    required String userId,
    required SessionType sessionType,
    String? accessToken,
    String? idToken,
  }) async {
    activeUserId = userId;
    activeSessionType = sessionType;
  }

  @override
  Future<String?> getAccessToken() async => null;

  @override
  Future<String?> getIdToken() async => null;

  @override
  Future<void> clearSession() async {
    activeUserId = null;
  }
}

class FakeAutoBackupCoordinator extends AutoBackupCoordinator {
  AutoBackupResult resultToReturn = AutoBackupResult.success(
    backupFilename: 'backup.qnb',
  );
  int runBackupCallCount = 0;
  String? lastTargetUserId;

  @override
  Future<AutoBackupResult> runBackupIfDue({String? targetUserId}) async {
    runBackupCallCount++;
    lastTargetUserId = targetUserId;
    return resultToReturn;
  }
}

class FakeAutoBackupScheduler extends AutoBackupScheduler {
  int rescheduleCount = 0;
  String? rescheduledUserId;

  @override
  Future<bool> scheduleForUser(String userId) async {
    rescheduleCount++;
    rescheduledUserId = userId;
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeSessionManager sessionManager;
  late FakeAutoBackupCoordinator fakeCoordinator;
  late FakeAutoBackupScheduler fakeScheduler;

  const activeUser = 'usr_active_worker';

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    sessionManager = FakeSessionManager();
    fakeCoordinator = FakeAutoBackupCoordinator();
    fakeScheduler = FakeAutoBackupScheduler();

    sessionManager.activeUserId = activeUser;
  });

  group('Background Worker Tests (Criteria 16–21)', () {
    test('16. Worker initializes without throwing and runs task', () async {
      final success = await executeAutoBackupTask(
        taskName: autoBackupTaskName,
        coordinator: fakeCoordinator,
        sessionManager: sessionManager,
        scheduler: fakeScheduler,
      );

      expect(success, isTrue);
      expect(fakeCoordinator.runBackupCallCount, equals(1));
    });

    test('17. Worker resolves active session dynamically and aborts on session mismatch', () async {
      // Background job was scheduled for user_old, but user switched to user_new
      sessionManager.activeUserId = 'user_new';

      final success = await executeAutoBackupTask(
        taskName: autoBackupTaskName,
        inputData: {'userId': 'user_old'},
        coordinator: fakeCoordinator,
        sessionManager: sessionManager,
        scheduler: fakeScheduler,
      );

      expect(success, isTrue, reason: 'Mismatched task completes cleanly without retry loop');
      expect(fakeCoordinator.runBackupCallCount, equals(0),
          reason: 'Coordinator must NEVER run when scheduled userId mismatches active session');
    });

    test('18. Worker invokes coordinator with activeUserId and reschedules on success', () async {
      fakeCoordinator.resultToReturn = AutoBackupResult.success(
        backupFilename: 'quick_notes_backup_20261104_120000.qnb',
      );

      final success = await executeAutoBackupTask(
        taskName: autoBackupTaskName,
        coordinator: fakeCoordinator,
        sessionManager: sessionManager,
        scheduler: fakeScheduler,
      );

      expect(success, isTrue);
      expect(fakeCoordinator.runBackupCallCount, equals(1));
      expect(fakeCoordinator.lastTargetUserId, equals(activeUser));
      expect(fakeScheduler.rescheduleCount, equals(1));
      expect(fakeScheduler.rescheduledUserId, equals(activeUser));
    });

    test('19. Worker handles retryable failure by returning false for WorkManager backoff', () async {
      fakeCoordinator.resultToReturn = AutoBackupResult.failed('Network upload failed: connection timeout');

      final success = await executeAutoBackupTask(
        taskName: autoBackupTaskName,
        coordinator: fakeCoordinator,
        sessionManager: sessionManager,
        scheduler: fakeScheduler,
      );

      expect(success, isFalse, reason: 'Retryable network failure returns false to let WorkManager apply backoff');
      expect(fakeScheduler.rescheduleCount, equals(0));
    });

    test('20. Worker handles permanent failure (reauthRequired) by returning true to avoid retry loop', () async {
      fakeCoordinator.resultToReturn = AutoBackupResult.reauthRequired('Google Drive auth expired');

      final success = await executeAutoBackupTask(
        taskName: autoBackupTaskName,
        coordinator: fakeCoordinator,
        sessionManager: sessionManager,
        scheduler: fakeScheduler,
      );

      expect(success, isTrue, reason: 'Permanent reauth requirement returns true to prevent infinite retry loops');
      expect(fakeScheduler.rescheduleCount, equals(0));
    });

    test('21. Worker respects concurrency protection when another operation holds the lock', () async {
      fakeCoordinator.resultToReturn = AutoBackupResult.locked('Operation already active');

      final success = await executeAutoBackupTask(
        taskName: autoBackupTaskName,
        coordinator: fakeCoordinator,
        sessionManager: sessionManager,
        scheduler: fakeScheduler,
      );

      expect(success, isTrue, reason: 'Completes safely when another operation is active');
    });

    test('22. Worker halts exponential retry loops (returns true) when failure is environmental disk space exhaustion', () async {
      fakeCoordinator.resultToReturn = AutoBackupResult.failed('Insufficient disk space available for backup');

      final success = await executeAutoBackupTask(
        taskName: autoBackupTaskName,
        coordinator: fakeCoordinator,
        sessionManager: sessionManager,
        scheduler: fakeScheduler,
      );

      expect(success, isTrue, reason: 'Environmental disk space failure returns true to prevent infinite battery-draining loops');
      expect(fakeScheduler.rescheduleCount, equals(0));
    });
  });
}
