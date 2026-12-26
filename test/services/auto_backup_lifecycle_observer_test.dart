import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:quick_notes/models/auto_backup_frequency.dart';
import 'package:quick_notes/models/session_state.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/repositories/auto_backup_settings_repository.dart';
import 'package:quick_notes/services/backup/auto_backup_coordinator.dart';
import 'package:quick_notes/services/backup/auto_backup_lifecycle_observer.dart';
import 'package:quick_notes/services/backup/auto_backup_scheduler.dart';
import 'package:quick_notes/services/session_manager.dart';

class FakeLifecycleScheduler extends AutoBackupScheduler {
  bool isScheduled = false;
  int scheduleCallCount = 0;
  bool isAndroidValue = true;

  FakeLifecycleScheduler({this.isScheduled = false, this.isAndroidValue = true})
      : super(isAndroid: isAndroidValue);

  @override
  bool get isAndroid => isAndroidValue;

  @override
  Future<bool> isScheduledForUser(String userId) async {
    return isScheduled;
  }

  @override
  Future<bool> scheduleForUser(String userId) async {
    scheduleCallCount++;
    isScheduled = true;
    return true;
  }
}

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
  bool isDue = false;
  int checkEligibilityCallCount = 0;
  int runBackupCallCount = 0;

  @override
  Future<AutoBackupEligibility> checkEligibility({String? targetUserId}) async {
    checkEligibilityCallCount++;
    return AutoBackupEligibility(
      isEligible: isDue,
      isDue: isDue,
      reason: isDue ? null : AutoBackupIneligibilityReason.notDue,
    );
  }

  @override
  Future<AutoBackupResult> runBackupIfDue({String? targetUserId}) async {
    runBackupCallCount++;
    return AutoBackupResult.success(
      backupFilename: 'quick_notes_backup_20261104_120000.qnb',
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SharedPreferences prefs;
  late AutoBackupSettingsRepository repository;
  late FakeSessionManager sessionManager;
  late FakeAutoBackupCoordinator fakeCoordinator;
  late AutoBackupLifecycleObserver observer;

  const userId = 'usr_test_lifecycle';

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    repository = AutoBackupSettingsRepository(prefs: prefs);
    sessionManager = FakeSessionManager();
    fakeCoordinator = FakeAutoBackupCoordinator();

    sessionManager.activeUserId = userId;

    observer = AutoBackupLifecycleObserver(
      coordinator: fakeCoordinator,
      settingsRepository: repository,
      sessionManager: sessionManager,
    );
  });

  group('AutoBackupLifecycleObserver Tests (Criteria 11–15)', () {
    test('11. App resume triggers catch-up when overdue', () async {
      await repository.updateFrequency(userId, AutoBackupFrequency.daily);
      fakeCoordinator.isDue = true;

      final result = await observer.handleAppResumed(ignoreDebounce: true);

      expect(result, isNotNull);
      expect(result!.isSuccess, isTrue);
      expect(fakeCoordinator.runBackupCallCount, equals(1));
    });

    test('12. App resume does nothing when not due', () async {
      await repository.updateFrequency(userId, AutoBackupFrequency.daily);
      fakeCoordinator.isDue = false;

      final result = await observer.handleAppResumed(ignoreDebounce: true);

      expect(result, isNull);
      expect(fakeCoordinator.runBackupCallCount, equals(0));
    });

    test('13. App resume does nothing when Auto Backup is Off', () async {
      await repository.updateFrequency(userId, AutoBackupFrequency.off);
      fakeCoordinator.isDue = true;

      final result = await observer.handleAppResumed(ignoreDebounce: true);

      expect(result, isNull);
      expect(fakeCoordinator.runBackupCallCount, equals(0));
    });

    test('14. Duplicate resume events within debounce interval do not create duplicate backups', () async {
      await repository.updateFrequency(userId, AutoBackupFrequency.daily);
      fakeCoordinator.isDue = true;

      // First resume event
      final r1 = await observer.handleAppResumed();
      expect(r1, isNotNull);
      expect(fakeCoordinator.runBackupCallCount, equals(1));

      // Second immediate resume event (e.g. closing a dialog, notification shade)
      final r2 = await observer.handleAppResumed();
      expect(r2, isNull, reason: 'Debounce window suppresses rapid duplicate catch-ups');
      expect(fakeCoordinator.runBackupCallCount, equals(1));
    });

    test('15. UI startup is not blocked by backup execution', () async {
      // didChangeAppLifecycleState triggers asynchronously with unawaited
      expect(() {
        observer.didChangeAppLifecycleState(AppLifecycleState.resumed);
      }, returnsNormally);
    });

    test('16. Resume self-healing recreates missing schedule when frequency is enabled', () async {
      final fakeScheduler = FakeLifecycleScheduler(isScheduled: false);
      final healingObserver = AutoBackupLifecycleObserver(
        coordinator: fakeCoordinator,
        settingsRepository: repository,
        sessionManager: sessionManager,
        scheduler: fakeScheduler,
      );

      await repository.updateFrequency(userId, AutoBackupFrequency.daily);
      fakeCoordinator.isDue = false; // not due, but schedule was missing

      final result = await healingObserver.handleAppResumed(ignoreDebounce: true);

      expect(result, isNull, reason: 'Not due yet, so no backup is executed');
      expect(fakeCoordinator.runBackupCallCount, equals(0));
      expect(fakeScheduler.scheduleCallCount, equals(1),
          reason: 'Missing WorkManager schedule must be recreated during resume self-healing');
      expect(fakeScheduler.isScheduled, isTrue);
    });

    test('17. Resume self-healing does not duplicate schedule when already scheduled', () async {
      final fakeScheduler = FakeLifecycleScheduler(isScheduled: true);
      final healingObserver = AutoBackupLifecycleObserver(
        coordinator: fakeCoordinator,
        settingsRepository: repository,
        sessionManager: sessionManager,
        scheduler: fakeScheduler,
      );

      await repository.updateFrequency(userId, AutoBackupFrequency.daily);
      fakeCoordinator.isDue = false;

      final result = await healingObserver.handleAppResumed(ignoreDebounce: true);

      expect(result, isNull);
      expect(fakeScheduler.scheduleCallCount, equals(0),
          reason: 'Existing schedule should NOT trigger redundant schedule calls');
    });

    test('18. Resume self-healing does not schedule anything when Auto Backup is Off', () async {
      final fakeScheduler = FakeLifecycleScheduler(isScheduled: false);
      final healingObserver = AutoBackupLifecycleObserver(
        coordinator: fakeCoordinator,
        settingsRepository: repository,
        sessionManager: sessionManager,
        scheduler: fakeScheduler,
      );

      await repository.updateFrequency(userId, AutoBackupFrequency.off);
      fakeCoordinator.isDue = false;

      final result = await healingObserver.handleAppResumed(ignoreDebounce: true);

      expect(result, isNull);
      expect(fakeScheduler.scheduleCallCount, equals(0),
          reason: 'Disabled auto backup must never schedule WorkManager jobs on resume');
    });

    test('19. Resume self-healing safely no-ops on non-Android platform', () async {
      final fakeScheduler = FakeLifecycleScheduler(isScheduled: false, isAndroidValue: false);
      final healingObserver = AutoBackupLifecycleObserver(
        coordinator: fakeCoordinator,
        settingsRepository: repository,
        sessionManager: sessionManager,
        scheduler: fakeScheduler,
      );

      await repository.updateFrequency(userId, AutoBackupFrequency.daily);
      fakeCoordinator.isDue = false;

      final result = await healingObserver.handleAppResumed(ignoreDebounce: true);

      expect(result, isNull);
      expect(fakeScheduler.scheduleCallCount, equals(0),
          reason: 'Non-Android platform must never invoke WorkManager scheduling');
    });
  });
}
