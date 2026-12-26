import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';

import 'package:quick_notes/models/auto_backup_config.dart';
import 'package:quick_notes/models/auto_backup_frequency.dart';
import 'package:quick_notes/models/session_state.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/repositories/auto_backup_settings_repository.dart';
import 'package:quick_notes/services/backup/auto_backup_scheduler.dart';
import 'package:quick_notes/services/session_manager.dart';

class ScheduledTaskRecord {
  final String uniqueName;
  final String taskName;
  final Duration? initialDelay;
  final Constraints? constraints;
  final ExistingWorkPolicy? existingWorkPolicy;
  final Map<String, dynamic>? inputData;

  ScheduledTaskRecord({
    required this.uniqueName,
    required this.taskName,
    this.initialDelay,
    this.constraints,
    this.existingWorkPolicy,
    this.inputData,
  });
}

class FakeBackgroundWorkScheduler implements BackgroundWorkScheduler {
  bool initialized = false;
  int initCount = 0;
  final Map<String, ScheduledTaskRecord> scheduledTasks = {};
  final List<String> cancelledTaskNames = [];
  bool allCancelled = false;
  bool shouldFailRegister = false;

  @override
  Future<void> initialize(Function callbackDispatcher) async {
    initialized = true;
    initCount++;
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
  }) async {
    if (shouldFailRegister) {
      throw Exception('Platform registration failed');
    }
    scheduledTasks[uniqueName] = ScheduledTaskRecord(
      uniqueName: uniqueName,
      taskName: taskName,
      initialDelay: initialDelay,
      constraints: constraints,
      existingWorkPolicy: existingWorkPolicy,
      inputData: inputData,
    );
  }

  @override
  Future<void> cancelByUniqueName(String uniqueName) async {
    scheduledTasks.remove(uniqueName);
    cancelledTaskNames.add(uniqueName);
  }

  @override
  Future<void> cancelAll() async {
    scheduledTasks.clear();
    allCancelled = true;
  }

  @override
  Future<bool> isScheduledByUniqueName(String uniqueName) async {
    return scheduledTasks.containsKey(uniqueName);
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SharedPreferences prefs;
  late AutoBackupSettingsRepository repository;
  late FakeSessionManager sessionManager;
  late FakeBackgroundWorkScheduler fakeScheduler;
  late AutoBackupScheduler scheduler;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    repository = AutoBackupSettingsRepository(prefs: prefs);
    sessionManager = FakeSessionManager();
    fakeScheduler = FakeBackgroundWorkScheduler();

    scheduler = AutoBackupScheduler(
      settingsRepository: repository,
      sessionManager: sessionManager,
      scheduler: fakeScheduler,
    );
  });

  group('AutoBackupScheduler Tests (Criteria 1–10)', () {
    const userA = 'usr_alice_123';
    const userB = 'usr_bob_456';

    test('1. Off cancels scheduled execution', () async {
      await repository.updateFrequency(userA, AutoBackupFrequency.off);
      sessionManager.activeUserId = userA;

      final scheduled = await scheduler.scheduleForUser(userA);
      expect(scheduled, isFalse);
      expect(fakeScheduler.cancelledTaskNames,
          contains('autobackup_${userA}_task'));
      expect(fakeScheduler.scheduledTasks.isEmpty, isTrue);
    });

    test('2. Daily creates the appropriate schedule with initial delay', () async {
      final nowUtc = DateTime.now().toUtc();
      await repository.saveConfig(AutoBackupConfig(
        userId: userA,
        frequency: AutoBackupFrequency.daily,
        enabledAt: nowUtc,
        lastSuccessfulAt: nowUtc,
      ));
      sessionManager.activeUserId = userA;

      final scheduled = await scheduler.scheduleForUser(userA);
      expect(scheduled, isTrue);

      final task = fakeScheduler.scheduledTasks['autobackup_${userA}_task'];
      expect(task, isNotNull);
      expect(task!.taskName, equals(autoBackupTaskName));
      expect(task.initialDelay, isNotNull);
      // Scheduled for ~24 hours from now
      expect(task.initialDelay!.inHours, inInclusiveRange(23, 24));
      expect(task.inputData?['userId'], equals(userA));
    });

    test('3. Weekly creates the appropriate schedule (7 calendar days)', () async {
      final nowUtc = DateTime.now().toUtc();
      await repository.saveConfig(AutoBackupConfig(
        userId: userA,
        frequency: AutoBackupFrequency.weekly,
        enabledAt: nowUtc,
        lastSuccessfulAt: nowUtc,
      ));
      sessionManager.activeUserId = userA;

      final scheduled = await scheduler.scheduleForUser(userA);
      expect(scheduled, isTrue);

      final task = fakeScheduler.scheduledTasks['autobackup_${userA}_task'];
      expect(task, isNotNull);
      // Scheduled for ~7 days (168 hours) from now
      expect(task!.initialDelay!.inHours, inInclusiveRange(167, 168));
    });

    test('4. Monthly handles variable month lengths and clamps days properly', () async {
      // Reference: Jan 31 in UTC
      final jan31 = DateTime.utc(2026, 1, 31, 10, 0, 0);
      final nextFeb = AutoBackupFrequency.monthly.computeNextSchedule(jan31);

      // In 2026 (common year), Feb has 28 days
      expect(nextFeb.year, equals(2026));
      expect(nextFeb.month, equals(2));
      expect(nextFeb.day, equals(28));
      expect(nextFeb.hour, equals(10));
    });

    test('5. Frequency changes replace obsolete scheduled jobs', () async {
      await repository.updateFrequency(userA, AutoBackupFrequency.daily);
      sessionManager.activeUserId = userA;

      await scheduler.scheduleForUser(userA);
      expect(fakeScheduler.scheduledTasks.containsKey('autobackup_${userA}_task'), isTrue);

      // Change frequency to Off
      await repository.updateFrequency(userA, AutoBackupFrequency.off);
      await scheduler.handleFrequencyChanged(userA);

      expect(fakeScheduler.cancelledTaskNames, contains('autobackup_${userA}_task'));
      expect(fakeScheduler.scheduledTasks.containsKey('autobackup_${userA}_task'), isFalse);
    });

    test('6. Repeated initialization does not duplicate jobs', () async {
      await scheduler.initialize();
      expect(fakeScheduler.initCount, equals(1));

      // Second initialization should be a no-op
      await scheduler.initialize();
      expect(fakeScheduler.initCount, equals(1));
    });

    test('7. User switching does not reuse another user\'s configuration', () async {
      // User A is Daily
      await repository.updateFrequency(userA, AutoBackupFrequency.daily);
      // User B is Off
      await repository.updateFrequency(userB, AutoBackupFrequency.off);

      sessionManager.activeUserId = userA;
      await scheduler.scheduleForUser(userA);

      sessionManager.activeUserId = userB;
      await scheduler.scheduleForUser(userB);

      // User A should have a task, User B should have no task
      expect(fakeScheduler.scheduledTasks.containsKey('autobackup_${userA}_task'), isTrue);
      expect(fakeScheduler.scheduledTasks.containsKey('autobackup_${userB}_task'), isFalse);
      expect(fakeScheduler.cancelledTaskNames, contains('autobackup_${userB}_task'));
    });

    test('8. Failed scheduling is handled safely without throwing', () async {
      fakeScheduler.shouldFailRegister = true;
      await repository.updateFrequency(userA, AutoBackupFrequency.daily);
      sessionManager.activeUserId = userA;

      expect(() async {
        final result = await scheduler.scheduleForUser(userA);
        expect(result, isFalse);
      }, returnsNormally);
    });

    test('9. Overdue backup calculates zero delay so work executes immediately', () async {
      // Last backup was 3 days ago for a Daily schedule
      final past = DateTime.now().toUtc().subtract(const Duration(days: 3));
      await repository.saveConfig(AutoBackupConfig(
        userId: userA,
        frequency: AutoBackupFrequency.daily,
        lastSuccessfulAt: past,
      ));
      sessionManager.activeUserId = userA;

      await scheduler.scheduleForUser(userA);
      final task = fakeScheduler.scheduledTasks['autobackup_${userA}_task'];
      expect(task, isNotNull);
      expect(task!.initialDelay, equals(Duration.zero));
    });

    test('10. Applies connected network constraints for Google users and notRequired for offline users', () async {
      await repository.updateFrequency(userA, AutoBackupFrequency.daily);

      // 1. Google user
      sessionManager.activeUserId = userA;
      sessionManager.activeSessionType = SessionType.google;
      await scheduler.scheduleForUser(userA);
      var task = fakeScheduler.scheduledTasks['autobackup_${userA}_task'];
      expect(task!.constraints!.networkType, equals(NetworkType.connected));

      // 2. Offline user
      sessionManager.activeSessionType = SessionType.offline;
      await scheduler.scheduleForUser(userA);
      task = fakeScheduler.scheduledTasks['autobackup_${userA}_task'];
      expect(task!.constraints!.networkType, equals(NetworkType.notRequired));
    });

    test('11. Non-Android platform safely no-ops on initialize, scheduleForUser, and cancelForUser', () async {
      final nonAndroidScheduler = AutoBackupScheduler(
        settingsRepository: repository,
        sessionManager: sessionManager,
        scheduler: fakeScheduler,
        isAndroid: false, // non-Android platform (e.g. iOS, Windows, macOS, Linux, Web)
      );

      await repository.updateFrequency(userA, AutoBackupFrequency.daily);
      sessionManager.activeUserId = userA;

      // 1. initialize no-ops
      await nonAndroidScheduler.initialize();
      expect(nonAndroidScheduler.isInitialized, isFalse);

      // 2. scheduleForUser no-ops
      final scheduled = await nonAndroidScheduler.scheduleForUser(userA);
      expect(scheduled, isFalse);
      expect(fakeScheduler.scheduledTasks.containsKey('autobackup_${userA}_task'), isFalse);

      // 3. cancelForUser no-ops
      fakeScheduler.cancelledTaskNames.clear();
      await nonAndroidScheduler.cancelForUser(userA);
      expect(fakeScheduler.cancelledTaskNames, isEmpty);

      // 4. isScheduledForUser returns false
      expect(await nonAndroidScheduler.isScheduledForUser(userA), isFalse);
    });

    test('12. Android platform initializes and schedules normally', () async {
      final androidScheduler = AutoBackupScheduler(
        settingsRepository: repository,
        sessionManager: sessionManager,
        scheduler: fakeScheduler,
        isAndroid: true,
      );

      await repository.updateFrequency(userA, AutoBackupFrequency.daily);
      sessionManager.activeUserId = userA;

      await androidScheduler.initialize();
      expect(androidScheduler.isInitialized, isTrue);

      final scheduled = await androidScheduler.scheduleForUser(userA);
      expect(scheduled, isTrue);
      expect(fakeScheduler.scheduledTasks.containsKey('autobackup_${userA}_task'), isTrue);
    });

    test('13. isScheduledForUser reflects scheduled status accurately', () async {
      await repository.updateFrequency(userA, AutoBackupFrequency.daily);
      sessionManager.activeUserId = userA;

      expect(await scheduler.isScheduledForUser(userA), isFalse);

      await scheduler.scheduleForUser(userA);
      expect(await scheduler.isScheduledForUser(userA), isTrue);

      await scheduler.cancelForUser(userA);
      expect(await scheduler.isScheduledForUser(userA), isFalse);
    });
  });
}

