import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:timezone/timezone.dart' as tz;

import 'package:quick_notes/models/recurrence_rule.dart';
import 'package:quick_notes/models/reminder_mode.dart';
import 'package:quick_notes/models/reminder_schedule_result.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/models/task_engine_state.dart';
import 'package:quick_notes/models/task_item.dart';
import 'package:quick_notes/models/task_status.dart';
import 'package:quick_notes/providers/tasks_provider.dart';
import 'package:quick_notes/repositories/tasks_repository.dart';
import 'package:quick_notes/services/android_reminder_scheduler.dart';
import 'package:quick_notes/services/clock_service.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/notification_action_handler.dart';
import 'package:quick_notes/services/notification_id_manager.dart';
import 'package:quick_notes/services/reminder_scheduler.dart';
import 'package:quick_notes/services/session_manager.dart';
import 'package:quick_notes/services/task_engine.dart';

class _MockAndroidHarness {
  final Map<String, Map<String, dynamic>> osChannels = {};
  final Map<int, Map<String, dynamic>> alarmManagerTriggers = {};
  final Map<int, Map<String, dynamic>> scheduledNotificationsCache = {};
  final List<MethodCall> methodCalls = [];

  FutureOr<void> Function(Map<String, dynamic> args)? onZonedSchedule;
  FutureOr<void> Function(int id)? onCancel;

  bool exactAlarmsAllowed = true;
  bool notificationsEnabled = true;
  bool throwPlatformExceptionOnSchedule = false;

  Future<dynamic> handleMethodCall(MethodCall call) async {
    methodCalls.add(call);
    switch (call.method) {
      case 'initialize':
        return true;
      case 'getNotificationAppLaunchDetails':
        return <String, dynamic>{'notificationLaunchedApp': false};
      case 'createNotificationChannel':
        final args = Map<String, dynamic>.from(call.arguments as Map);
        final channelId = args['id'] as String;
        if (!osChannels.containsKey(channelId)) {
          osChannels[channelId] = Map<String, dynamic>.from(args);
        }
        return null;
      case 'deleteNotificationChannel':
        osChannels.remove(call.arguments as String);
        return null;
      case 'getNotificationChannels':
        return osChannels.values
            .map((ch) => Map<String, dynamic>.from(ch))
            .toList();
      case 'getActiveNotifications':
        return <Map<String, dynamic>>[];
      case 'areNotificationsEnabled':
        return notificationsEnabled;
      case 'canScheduleExactNotifications':
        return exactAlarmsAllowed;
      case 'zonedSchedule':
        final args = Map<String, dynamic>.from(call.arguments as Map);
        await onZonedSchedule?.call(args);
        if (throwPlatformExceptionOnSchedule) {
          throw PlatformException(
            code: 'schedule_failed',
            message: 'Simulated OS zonedSchedule failure.',
          );
        }
        if (!exactAlarmsAllowed) {
          throw PlatformException(
            code: 'exact_alarms_not_permitted',
            message: 'Exact alarms are not permitted.',
          );
        }
        final id = args['id'] as int;
        final specs =
            Map<String, dynamic>.from(args['platformSpecifics'] as Map);
        final entry = <String, dynamic>{
          'id': id,
          'title': args['title'],
          'body': args['body'],
          'channelId': specs['channelId'],
          'scheduledDateTimeISO8601': args['scheduledDateTimeISO8601'],
          'timeZoneName': args['timeZoneName'],
          'matchDateTimeComponents': args['matchDateTimeComponents'],
          'audioAttributesUsage': specs['audioAttributesUsage'],
          'scheduleMode': specs['scheduleMode'],
          'fullScreenIntent': specs['fullScreenIntent'],
          'payload': args['payload'],
        };
        alarmManagerTriggers[id] = entry;
        scheduledNotificationsCache[id] = Map<String, dynamic>.from(entry);
        return null;
      case 'cancel':
        final rawArgs = call.arguments;
        final int? id =
            rawArgs is Map ? rawArgs['id'] as int? : rawArgs as int?;
        if (id != null) {
          await onCancel?.call(id);
          alarmManagerTriggers.remove(id);
          scheduledNotificationsCache.remove(id);
        }
        return null;
      case 'pendingNotificationRequests':
        return scheduledNotificationsCache.values
            .map((item) => <String, dynamic>{
                  'id': item['id'],
                  'title': item['title'],
                  'body': item['body'],
                  'payload': item['payload'],
                })
            .toList();
      default:
        return null;
    }
  }
}

class _DelayedReminderScheduler implements DetailedReminderScheduler {
  final AndroidReminderScheduler _delegate = AndroidReminderScheduler();
  final Completer<void> scheduleStarted = Completer<void>();
  final Completer<void> releaseSchedule = Completer<void>();
  bool delayNextSchedule = false;

  @override
  Future<void> initialize() => _delegate.initialize();

  @override
  Future<bool> scheduleReminder(TaskItem task) =>
      _delegate.scheduleReminder(task);

  @override
  Future<ReminderScheduleResult> scheduleReminderDetailed(
    TaskItem task, {
    bool preserveExistingOnFailure = false,
  }) async {
    if (delayNextSchedule) {
      delayNextSchedule = false;
      if (!scheduleStarted.isCompleted) {
        scheduleStarted.complete();
      }
      await releaseSchedule.future;
    }
    return _delegate.scheduleReminderDetailed(
      task,
      preserveExistingOnFailure: preserveExistingOnFailure,
    );
  }

  @override
  Future<void> cancelReminder(int notificationId) =>
      _delegate.cancelReminder(notificationId);

  @override
  Future<List<int>> getPendingNotificationIds() =>
      _delegate.getPendingNotificationIds();

  @override
  Future<ReminderPermissionStatus> checkPermissionStatus() =>
      _delegate.checkPermissionStatus();

  @override
  Future<bool> requestNotificationPermission() =>
      _delegate.requestNotificationPermission();

  @override
  Future<bool> requestExactAlarmPermission() =>
      _delegate.requestExactAlarmPermission();
}

class _DelayedPendingScheduler implements ReminderMaintenanceScheduler {
  final AndroidReminderScheduler _delegate = AndroidReminderScheduler();
  final Completer<void> pendingStarted = Completer<void>();
  final Completer<void> releasePending = Completer<void>();
  bool delayNextPending = false;

  @override
  Future<void> initialize() => _delegate.initialize();

  @override
  Future<bool> scheduleReminder(TaskItem task) =>
      _delegate.scheduleReminder(task);

  @override
  Future<ReminderScheduleResult> scheduleReminderDetailed(
    TaskItem task, {
    bool preserveExistingOnFailure = false,
  }) =>
      _delegate.scheduleReminderDetailed(
        task,
        preserveExistingOnFailure: preserveExistingOnFailure,
      );

  @override
  Future<void> cancelReminder(int notificationId) =>
      _delegate.cancelReminder(notificationId);

  @override
  Future<bool> cancelReminderStrict(int notificationId) =>
      _delegate.cancelReminderStrict(notificationId);

  @override
  Future<bool> cleanupLegacyAlarmChannelV3() =>
      _delegate.cleanupLegacyAlarmChannelV3();

  @override
  Future<bool> ensureAlarmChannelReady() =>
      _delegate.ensureAlarmChannelReady();

  @override
  Future<List<int>> getPendingNotificationIds() =>
      _delegate.getPendingNotificationIds();

  @override
  Future<List<({int id, String? payload})>>
      getPendingNotificationPayloads() async {
    if (delayNextPending) {
      delayNextPending = false;
      if (!pendingStarted.isCompleted) {
        pendingStarted.complete();
      }
      await releasePending.future;
    }
    return _delegate.getPendingNotificationPayloads();
  }

  @override
  Future<ReminderPermissionStatus> checkPermissionStatus() =>
      _delegate.checkPermissionStatus();

  @override
  Future<bool> requestNotificationPermission() =>
      _delegate.requestNotificationPermission();

  @override
  Future<bool> requestExactAlarmPermission() =>
      _delegate.requestExactAlarmPermission();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const MethodChannel notificationsChannel =
      MethodChannel('dexterous.com/flutter/local_notifications');
  const MethodChannel pathProviderChannel =
      MethodChannel('plugins.flutter.io/path_provider');
  const MethodChannel secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  const String defaultUserId = 'usr_gate3a3_test';

  late Directory tempDbDir;
  late _MockAndroidHarness harness;

  TaskItem buildTask({
    required String id,
    required int notificationId,
    String userId = defaultUserId,
    String title = 'Gate 3A.3 Task',
    DateTime? dueDate,
    DateTime? reminderTime,
    TaskStatus status = TaskStatus.scheduled,
    bool reminderEnabled = true,
    ReminderMode? reminderMode = ReminderMode.alarm,
    bool isRecurring = false,
    RecurrenceRule? recurrence,
    String? recurringSeriesId,
    DateTime? completedAt,
  }) {
    final nowUtc = DateTime.now().toUtc();
    final targetDue = dueDate ?? nowUtc.add(const Duration(hours: 2));
    return TaskItem(
      id: id,
      userId: userId,
      title: title,
      description: 'Test description',
      dueDate: targetDue,
      priority: 'High',
      status: status,
      createdAt: nowUtc.subtract(const Duration(hours: 3)),
      updatedAt: nowUtc.subtract(const Duration(hours: 1)),
      completedAt: completedAt,
      reminderEnabled: reminderEnabled,
      reminderMode: reminderMode,
      reminderTime: reminderTime,
      notificationId: notificationId,
      isRecurring: isRecurring,
      recurrence: recurrence,
      recurringSeriesId: recurringSeriesId,
    );
  }

  Future<void> resetAllToColdState() async {
    await DatabaseService.instance.resetForTesting();
    SessionManager().resetForTesting();
    AndroidReminderScheduler().resetForTesting();
    NotificationActionHandler.resetForTesting();
  }

  Future<void> initOfflineSession({String userId = defaultUserId}) async {
    final session = SessionManager();
    await session.init();
    await session.saveSession(
      userId: userId,
      sessionType: SessionType.offline,
    );
  }

  Future<TaskItem?> readTaskFromSqlite(String taskId) async {
    final db = await DatabaseService.instance.database;
    final rows = await db.query(
      'tasks',
      where: 'id = ?',
      whereArgs: [taskId],
    );
    if (rows.isEmpty) return null;
    return TaskItem.fromMap(rows.first);
  }

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    tempDbDir = Directory.systemTemp.createTempSync('quicknotes_gate3a3_');
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    AndroidFlutterLocalNotificationsPlugin.registerWith();

    SharedPreferences.setMockInitialValues({});
    await resetAllToColdState();
    harness = _MockAndroidHarness();

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (call) async {
      return tempDbDir.path;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, (call) async => null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      notificationsChannel,
      harness.handleMethodCall,
    );

    await initOfflineSession();
  });

  tearDown(() async {
    await resetAllToColdState();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(notificationsChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, null);
    debugDefaultTargetPlatformOverride = null;

    try {
      if (tempDbDir.existsSync()) {
        tempDbDir.deleteSync(recursive: true);
      }
    } catch (_) {}
  });

  group('1. Daily & Interval=1 Recurrence Date Calculation (Issue A)', () {
    test('usesNativeRecurrenceMatching handles daily/weekly and interval rules',
        () {
      // 2026-12-14 is a Monday.
      final monday0900 = DateTime(2026, 12, 14, 9, 0);
      final tuesday1400 = DateTime(2026, 12, 15, 14, 0);
      final monday1400 = DateTime(2026, 12, 14, 14, 0);
      final nextMonday1400 = DateTime(2026, 12, 21, 14, 0);

      const daily1 = RecurrenceRule(type: RecurrenceType.daily, interval: 1);
      const weekly1 = RecurrenceRule(type: RecurrenceType.weekly, interval: 1);
      const daily2 = RecurrenceRule(type: RecurrenceType.daily, interval: 2);

      // Monday 09:00 -> Tuesday 14:00 (daily, interval: 1) must be false
      // so native matching does not fire prematurely on Monday 14:00.
      expect(
        NotificationIdManager.usesNativeRecurrenceMatching(
          daily1,
          monday0900,
          tuesday1400,
        ),
        isFalse,
      );

      // Monday 09:00 -> Monday 14:00 (daily, interval: 1) is same day -> true.
      expect(
        NotificationIdManager.usesNativeRecurrenceMatching(
          daily1,
          monday0900,
          monday1400,
        ),
        isTrue,
      );

      // Monday 09:00 -> next week Monday 14:00 (weekly, interval: 1) -> false.
      expect(
        NotificationIdManager.usesNativeRecurrenceMatching(
          weekly1,
          monday0900,
          nextMonday1400,
        ),
        isFalse,
      );

      // interval: 2 daily always returns false.
      expect(
        NotificationIdManager.usesNativeRecurrenceMatching(
          daily2,
          monday0900,
          monday1400,
        ),
        isFalse,
      );
      expect(
        NotificationIdManager.usesNativeRecurrenceMatching(
          daily2,
          monday0900,
          tuesday1400,
        ),
        isFalse,
      );
    });

    test(
        'Tomorrow 14:00 local daily interval=1 schedules baseId + horizon1 + horizon2 with null matchDateTimeComponents and tz.local',
        () async {
      final scheduler = AndroidReminderScheduler();
      await scheduler.initialize();

      final tzNow = tz.TZDateTime.now(tz.local);
      // Pick a time-of-day strictly later than tzNow on tomorrow's calendar date
      // so native daily matching would otherwise fire prematurely today.
      final tomorrowLater = tzNow.hour < 22
          ? tzNow.add(const Duration(days: 1, hours: 2))
          : tz.TZDateTime(
              tz.local,
              tzNow.year,
              tzNow.month,
              tzNow.day + 1,
              23,
              59,
            );

      final engine = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: TestClock(tzNow.toUtc()),
        scheduler: scheduler,
      );
      await engine.initialize();

      final created = await engine.createTask(
        title: 'Tomorrow Daily Later',
        dueDate: tomorrowLater.toUtc(),
        reminderTime: tomorrowLater.toUtc(),
        reminderEnabled: true,
        reminderMode: ReminderMode.alarm,
        isRecurring: true,
        recurrence: const RecurrenceRule(
          type: RecurrenceType.daily,
          interval: 1,
        ),
      );

      final baseId = created.notificationId;
      final h1 = NotificationIdManager.getHorizonId(baseId, 1);
      final h2 = NotificationIdManager.getHorizonId(baseId, 2);

      final zonedCalls = harness.methodCalls
          .where((c) => c.method == 'zonedSchedule')
          .toList();
      final scheduledIds = zonedCalls
          .map((c) => (c.arguments as Map)['id'] as int)
          .toList();

      expect(scheduledIds, [baseId, h1, h2]);
      expect(scheduledIds.toSet().length, 3);
      expect(harness.alarmManagerTriggers.keys, containsAll([baseId, h1, h2]));

      final baseTrigger = harness.alarmManagerTriggers[baseId]!;
      expect(baseTrigger['matchDateTimeComponents'], isNull);
      expect(baseTrigger['timeZoneName'], tz.local.name);

      final baseIso = baseTrigger['scheduledDateTimeISO8601'] as String;
      expect(baseIso.endsWith('Z'), isFalse);
      final parsedBase = tz.TZDateTime.parse(tz.local, baseIso);
      expect(parsedBase.year, tomorrowLater.year);
      expect(parsedBase.month, tomorrowLater.month);
      expect(parsedBase.day, tomorrowLater.day);
      expect(parsedBase.hour, tomorrowLater.hour);
      expect(parsedBase.minute, tomorrowLater.minute);

      final h1Trigger = harness.alarmManagerTriggers[h1]!;
      final h1Local = tz.TZDateTime(
        tz.local,
        tomorrowLater.year,
        tomorrowLater.month,
        tomorrowLater.day + 1,
        tomorrowLater.hour,
        tomorrowLater.minute,
      );
      final parsedH1 = tz.TZDateTime.parse(
        tz.local,
        h1Trigger['scheduledDateTimeISO8601'] as String,
      );
      expect(parsedH1.year, h1Local.year);
      expect(parsedH1.month, h1Local.month);
      expect(parsedH1.day, h1Local.day);
      expect(parsedH1.hour, h1Local.hour);

      final h2Trigger = harness.alarmManagerTriggers[h2]!;
      final h2Local = tz.TZDateTime(
        tz.local,
        tomorrowLater.year,
        tomorrowLater.month,
        tomorrowLater.day + 2,
        tomorrowLater.hour,
        tomorrowLater.minute,
      );
      final parsedH2 = tz.TZDateTime.parse(
        tz.local,
        h2Trigger['scheduledDateTimeISO8601'] as String,
      );
      expect(parsedH2.year, h2Local.year);
      expect(parsedH2.month, h2Local.month);
      expect(parsedH2.day, h2Local.day);
      expect(parsedH2.hour, h2Local.hour);
    });

    test(
        'Same-day future daily interval=1 reminder uses native DateTimeComponents.time with single baseId',
        () async {
      final scheduler = AndroidReminderScheduler();
      await scheduler.initialize();

      final tzNow = tz.TZDateTime.now(tz.local);
      final endOfDay = tz.TZDateTime(
        tz.local,
        tzNow.year,
        tzNow.month,
        tzNow.day,
        23,
        59,
        50,
      );
      final remaining = endOfDay.difference(tzNow);
      final offset = remaining > const Duration(hours: 1)
          ? const Duration(hours: 1)
          : (remaining > const Duration(minutes: 2)
              ? const Duration(minutes: 1)
              : const Duration(seconds: 15));
      final sameDayFuture = tzNow.add(offset);

      final engine = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: TestClock(tzNow.toUtc()),
        scheduler: scheduler,
      );
      await engine.initialize();

      final created = await engine.createTask(
        title: 'Same-Day Daily Reminder',
        dueDate: sameDayFuture.toUtc(),
        reminderTime: sameDayFuture.toUtc(),
        reminderEnabled: true,
        reminderMode: ReminderMode.alarm,
        isRecurring: true,
        recurrence: const RecurrenceRule(
          type: RecurrenceType.daily,
          interval: 1,
        ),
      );

      final baseId = created.notificationId;
      final zonedCalls = harness.methodCalls
          .where((c) => c.method == 'zonedSchedule')
          .toList();
      final scheduledIds = zonedCalls
          .map((c) => (c.arguments as Map)['id'] as int)
          .toList();

      expect(scheduledIds, [baseId]);
      expect(harness.alarmManagerTriggers.keys, [baseId]);
      expect(
        harness.alarmManagerTriggers[baseId]!['matchDateTimeComponents'],
        DateTimeComponents.time.index,
      );
    });
  });

  group('2. Pre-Built Task Creation Status (Issue B)', () {
    test(
        'Pre-built task with status=scheduled and reminderEnabled=false downgrades to waiting with zero alarms',
        () async {
      final now = DateTime.now().toUtc();
      final future = now.add(const Duration(hours: 2));
      final engine = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: TestClock(now),
        scheduler: AndroidReminderScheduler(),
      );
      await engine.initialize();

      final created = await engine.createTask(
        task: buildTask(
          id: 'task_b1',
          notificationId: 101,
          status: TaskStatus.scheduled,
          reminderEnabled: false,
          reminderMode: null,
          reminderTime: future,
        ),
      );

      expect(created.status, TaskStatus.waiting);
      expect((await readTaskFromSqlite('task_b1'))?.status, TaskStatus.waiting);
      expect(harness.alarmManagerTriggers, isEmpty);
    });

    test(
        'Pre-built task with status=scheduled and reminderMode=off downgrades to waiting with zero alarms',
        () async {
      final now = DateTime.now().toUtc();
      final future = now.add(const Duration(hours: 2));
      final engine = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: TestClock(now),
        scheduler: AndroidReminderScheduler(),
      );
      await engine.initialize();

      final created = await engine.createTask(
        task: buildTask(
          id: 'task_b2',
          notificationId: 102,
          status: TaskStatus.scheduled,
          reminderEnabled: true,
          reminderMode: ReminderMode.off,
          reminderTime: future,
        ),
      );

      expect(created.status, TaskStatus.waiting);
      expect((await readTaskFromSqlite('task_b2'))?.status, TaskStatus.waiting);
      expect(harness.alarmManagerTriggers, isEmpty);
    });

    test(
        'Pre-built task with status=scheduled and reminderTime=null downgrades to waiting with zero alarms',
        () async {
      final now = DateTime.now().toUtc();
      final engine = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: TestClock(now),
        scheduler: AndroidReminderScheduler(),
      );
      await engine.initialize();

      final created = await engine.createTask(
        task: buildTask(
          id: 'task_b3',
          notificationId: 103,
          status: TaskStatus.scheduled,
          reminderEnabled: true,
          reminderMode: ReminderMode.alarm,
          reminderTime: null,
        ),
      );

      expect(created.status, TaskStatus.waiting);
      expect((await readTaskFromSqlite('task_b3'))?.status, TaskStatus.waiting);
      expect(harness.alarmManagerTriggers, isEmpty);
    });

    test(
        'Pre-built task with status=waiting and valid future alarm schedules v4 alarm and persists scheduled',
        () async {
      final now = DateTime.now().toUtc();
      final future = now.add(const Duration(hours: 2));
      final engine = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: TestClock(now),
        scheduler: AndroidReminderScheduler(),
      );
      await engine.initialize();

      final created = await engine.createTask(
        task: buildTask(
          id: 'task_b4',
          notificationId: 104,
          status: TaskStatus.waiting,
          reminderEnabled: true,
          reminderMode: ReminderMode.alarm,
          reminderTime: future,
        ),
      );

      expect(created.status, TaskStatus.scheduled);
      expect(
        (await readTaskFromSqlite('task_b4'))?.status,
        TaskStatus.scheduled,
      );
      expect(harness.alarmManagerTriggers.containsKey(104), isTrue);
      expect(
        harness.alarmManagerTriggers[104]!['channelId'],
        AndroidReminderScheduler.channelId,
      );
    });

    test(
        'createTask when OS scheduling fails (exact-alarm denied or PlatformException) persists waiting',
        () async {
      final now = DateTime.now().toUtc();
      final future = now.add(const Duration(hours: 2));
      final engine = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: TestClock(now),
        scheduler: AndroidReminderScheduler(),
      );
      await engine.initialize();

      harness.exactAlarmsAllowed = false;
      final deniedTask = await engine.createTask(
        task: buildTask(
          id: 'task_b5_denied',
          notificationId: 105,
          status: TaskStatus.scheduled,
          reminderEnabled: true,
          reminderMode: ReminderMode.alarm,
          reminderTime: future,
        ),
      );
      expect(deniedTask.status, TaskStatus.waiting);
      expect(
        (await readTaskFromSqlite('task_b5_denied'))?.status,
        TaskStatus.waiting,
      );

      harness.exactAlarmsAllowed = true;
      harness.throwPlatformExceptionOnSchedule = true;
      final platformFailedTask = await engine.createTask(
        task: buildTask(
          id: 'task_b5_platform',
          notificationId: 106,
          status: TaskStatus.scheduled,
          reminderEnabled: true,
          reminderMode: ReminderMode.alarm,
          reminderTime: future,
        ),
      );
      expect(platformFailedTask.status, TaskStatus.waiting);
      expect(
        (await readTaskFromSqlite('task_b5_platform'))?.status,
        TaskStatus.waiting,
      );
      expect(harness.alarmManagerTriggers, isEmpty);
    });

    test(
        'Pre-built completed task remains completed and schedules no alarm',
        () async {
      final now = DateTime.now().toUtc();
      final future = now.add(const Duration(hours: 2));
      final engine = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: TestClock(now),
        scheduler: AndroidReminderScheduler(),
      );
      await engine.initialize();

      final created = await engine.createTask(
        task: buildTask(
          id: 'task_b6',
          notificationId: 107,
          status: TaskStatus.completed,
          completedAt: now,
          reminderEnabled: true,
          reminderMode: ReminderMode.alarm,
          reminderTime: future,
        ),
      );

      expect(created.status, TaskStatus.completed);
      expect(
        (await readTaskFromSqlite('task_b6'))?.status,
        TaskStatus.completed,
      );
      expect(harness.alarmManagerTriggers, isEmpty);
    });
  });

  group('3. Past-Due Scheduled Task After Editing (Issue C)', () {
    test(
        'Non-time edit on past-due scheduled task returns pastReminderTime, cancels stale alarm, preserves SQLite row, and downgrades to waiting',
        () async {
      final baseNow = DateTime.now().toUtc();
      final soonClock = TestClock(baseNow);
      final engine3 = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: soonClock,
        scheduler: AndroidReminderScheduler(),
      );
      await engine3.initialize();

      // Compute the reminder deadline after initialize() with a generous margin
      // so parallel suite CPU load cannot push it into the past before createTask.
      final postInitNow = DateTime.now().toUtc();
      final soonReminder = postInitNow.add(const Duration(milliseconds: 800));

      final created = await engine3.createTask(
        task: buildTask(
          id: 'task_c1',
          notificationId: 201,
          title: 'Original Title',
          dueDate: postInitNow.add(const Duration(hours: 1)),
          reminderTime: soonReminder,
          status: TaskStatus.scheduled,
          reminderEnabled: true,
          reminderMode: ReminderMode.alarm,
        ),
      );
      expect(created.status, TaskStatus.scheduled);
      expect(harness.alarmManagerTriggers.containsKey(201), isTrue);

      // Advance both real time and engine clock past soonReminder.
      final remaining = soonReminder.difference(DateTime.now().toUtc());
      if (!remaining.isNegative) {
        await Future<void>.delayed(remaining + const Duration(milliseconds: 50));
      }
      soonClock.advance(const Duration(seconds: 5));
      harness.methodCalls.clear();

      final updated = await engine3.updateTask(
        created.copyWith(title: 'Edited Title Only'),
      );

      expect(
        engine3.lastScheduleResult?.status,
        ReminderScheduleStatus.pastReminderTime,
      );
      expect(updated.status, TaskStatus.waiting);
      expect(updated.title, 'Edited Title Only');
      expect(harness.alarmManagerTriggers.containsKey(201), isFalse);
      expect(
        harness.methodCalls.where((c) => c.method == 'zonedSchedule'),
        isEmpty,
      );
      expect(
        harness.methodCalls.where((c) => c.method == 'cancel').any((c) {
          final args = c.arguments;
          final id = args is Map ? args['id'] as int? : args as int?;
          return id == 201;
        }),
        isTrue,
      );
      final persisted = await readTaskFromSqlite('task_c1');
      expect(persisted, isNotNull);
      expect(persisted!.title, 'Edited Title Only');
      expect(persisted.status, TaskStatus.waiting);
    });

    test(
        'Edit disabling reminder (reminderEnabled=false or ReminderMode.off) cancels alarm and sets waiting',
        () async {
      final now = DateTime.now().toUtc();
      final future = now.add(const Duration(hours: 2));
      final engine = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: TestClock(now),
        scheduler: AndroidReminderScheduler(),
      );
      await engine.initialize();

      final taskA = await engine.createTask(
        task: buildTask(
          id: 'task_c2_a',
          notificationId: 202,
          reminderTime: future,
          status: TaskStatus.scheduled,
        ),
      );
      final taskB = await engine.createTask(
        task: buildTask(
          id: 'task_c2_b',
          notificationId: 203,
          reminderTime: future,
          status: TaskStatus.scheduled,
        ),
      );
      expect(harness.alarmManagerTriggers.keys, containsAll([202, 203]));

      final updatedA = await engine.updateTask(
        taskA.copyWith(reminderEnabled: false),
      );
      final updatedB = await engine.updateTask(
        taskB.copyWith(reminderMode: ReminderMode.off),
      );

      expect(updatedA.status, TaskStatus.waiting);
      expect(updatedB.status, TaskStatus.waiting);
      expect(harness.alarmManagerTriggers.containsKey(202), isFalse);
      expect(harness.alarmManagerTriggers.containsKey(203), isFalse);
    });

    test(
        'Non-time edit (title only) on valid future scheduled task preserves alarm and keeps scheduled',
        () async {
      final now = DateTime.now().toUtc();
      final future = now.add(const Duration(hours: 2));
      final engine = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: TestClock(now),
        scheduler: AndroidReminderScheduler(),
      );
      await engine.initialize();

      final created = await engine.createTask(
        task: buildTask(
          id: 'task_c3',
          notificationId: 204,
          title: 'Before Edit',
          reminderTime: future,
          status: TaskStatus.scheduled,
        ),
      );
      expect(harness.alarmManagerTriggers.containsKey(204), isTrue);

      final updated = await engine.updateTask(
        created.copyWith(title: 'After Title Edit'),
      );

      expect(updated.status, TaskStatus.scheduled);
      expect(updated.title, 'After Title Edit');
      expect(harness.alarmManagerTriggers.containsKey(204), isTrue);
      expect(
        (await readTaskFromSqlite('task_c3'))?.status,
        TaskStatus.scheduled,
      );
    });

    test(
        'reconcileAlarmsWithScheduler after past-due update keeps task waiting with zero OS alarms',
        () async {
      final baseNow = DateTime.now().toUtc();
      final soonReminder = baseNow.add(const Duration(milliseconds: 120));
      final clock = TestClock(baseNow);
      final engine = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: clock,
        scheduler: AndroidReminderScheduler(),
      );
      await engine.initialize();

      final created = await engine.createTask(
        task: buildTask(
          id: 'task_c4',
          notificationId: 205,
          dueDate: baseNow.add(const Duration(hours: 1)),
          reminderTime: soonReminder,
          status: TaskStatus.scheduled,
        ),
      );

      await Future<void>.delayed(const Duration(milliseconds: 160));
      clock.advance(const Duration(seconds: 5));

      final updated = await engine.updateTask(
        created.copyWith(title: 'Past-Due Edited'),
      );
      expect(updated.status, TaskStatus.waiting);

      await engine.reconcileAlarmsWithScheduler();
      final reconciled = engine.getTaskById('task_c4');
      expect(reconciled?.status, TaskStatus.waiting);
      expect((await readTaskFromSqlite('task_c4'))?.status, TaskStatus.waiting);
      expect(harness.alarmManagerTriggers, isEmpty);
    });
  });

  group('4. TaskEngine.clearLocalState() Serialization (Issue D)', () {
    test(
        'Concurrent createTask + clearLocalState waits for createTask then clears tasks cleanly',
        () async {
      final now = DateTime.now().toUtc();
      final future = now.add(const Duration(hours: 2));
      final delayedScheduler = _DelayedReminderScheduler();
      final engine = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: TestClock(now),
        scheduler: delayedScheduler,
      );
      await engine.initialize();

      delayedScheduler.delayNextSchedule = true;
      final createFuture = engine.createTask(
        title: 'Delayed Create',
        dueDate: future,
        reminderTime: future,
        reminderEnabled: true,
        reminderMode: ReminderMode.alarm,
      );

      await delayedScheduler.scheduleStarted.future;
      final clearFuture = engine.clearLocalState();
      delayedScheduler.releaseSchedule.complete();

      await Future.wait([createFuture, clearFuture]);

      expect(engine.tasks, isEmpty);
      expect(engine.state, TaskEngineState.idle);
      expect(engine.lastScheduleResult, isNull);
    });

    test(
        'Concurrent updateTask + clearLocalState leaves no stale in-memory tasks',
        () async {
      final now = DateTime.now().toUtc();
      final future = now.add(const Duration(hours: 2));
      final delayedScheduler = _DelayedReminderScheduler();
      final engine = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: TestClock(now),
        scheduler: delayedScheduler,
      );
      await engine.initialize();

      final created = await engine.createTask(
        title: 'Initial',
        dueDate: future,
        reminderTime: future,
        reminderEnabled: true,
        reminderMode: ReminderMode.alarm,
      );

      delayedScheduler.delayNextSchedule = true;
      final updateFuture = engine.updateTask(
        created.copyWith(reminderTime: future.add(const Duration(hours: 1))),
      );

      await delayedScheduler.scheduleStarted.future;
      final clearFuture = engine.clearLocalState();
      delayedScheduler.releaseSchedule.complete();

      await Future.wait([updateFuture, clearFuture]);

      expect(engine.tasks, isEmpty);
      expect(engine.state, TaskEngineState.idle);
    });

    test(
        'Concurrent reconcileAlarmsWithScheduler + clearLocalState leaves no stale in-memory tasks',
        () async {
      final now = DateTime.now().toUtc();
      final future = now.add(const Duration(hours: 2));
      final delayedScheduler = _DelayedPendingScheduler();
      final engine = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: TestClock(now),
        scheduler: delayedScheduler,
      );
      await engine.initialize();

      await engine.createTask(
        title: 'Task Before Reconcile',
        dueDate: future,
        reminderTime: future,
        reminderEnabled: true,
        reminderMode: ReminderMode.alarm,
      );

      delayedScheduler.delayNextPending = true;
      final reconcileFuture = engine.reconcileAlarmsWithScheduler();

      await delayedScheduler.pendingStarted.future;
      final clearFuture = engine.clearLocalState();
      delayedScheduler.releasePending.complete();

      await Future.wait([reconcileFuture, clearFuture]);

      expect(engine.tasks, isEmpty);
      expect(engine.state, TaskEngineState.idle);
    });

    test(
        'Account-switch regression: TasksProvider.clearLocalState awaits engine serialization before loading new account',
        () async {
      final now = DateTime.now().toUtc();
      final future = now.add(const Duration(hours: 2));
      final delayedScheduler = _DelayedReminderScheduler();
      final engine = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: TestClock(now),
        scheduler: delayedScheduler,
      );
      final provider = TasksProvider(engine: engine);
      await provider.loadTasks();

      // Seed account B task in SQLite before switching.
      const userB = 'usr_account_b';
      await SessionManager().saveSession(
        userId: userB,
        sessionType: SessionType.offline,
      );
      final db = await DatabaseService.instance.database;
      await db.insert(
        'tasks',
        buildTask(
          id: 'task_user_b',
          notificationId: 302,
          userId: userB,
          title: 'User B Task',
          dueDate: future,
          reminderTime: future,
          status: TaskStatus.scheduled,
        ).toMap(),
      );

      // Switch back to default user A with an in-flight delayed create.
      await SessionManager().saveSession(
        userId: defaultUserId,
        sessionType: SessionType.offline,
      );
      delayedScheduler.delayNextSchedule = true;
      final pendingAdd = provider.addTask(
        title: 'User A In-Flight Task',
        dueDate: future,
        priority: 'High',
        reminderTime: future,
        reminderEnabled: true,
        reminderMode: ReminderMode.alarm,
      );

      await delayedScheduler.scheduleStarted.future;
      final clearFuture = provider.clearLocalState();
      delayedScheduler.releaseSchedule.complete();
      await Future.wait([pendingAdd, clearFuture]);

      expect(provider.tasks, isEmpty);

      // Switch to User B and reload tasks.
      await SessionManager().saveSession(
        userId: userB,
        sessionType: SessionType.offline,
      );
      await provider.loadTasks();

      expect(provider.tasks.map((t) => t.id), ['task_user_b']);
      expect(
        provider.tasks.any((t) => t.title == 'User A In-Flight Task'),
        isFalse,
      );

      provider.dispose();
    });
  });
}
