import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:quick_notes/models/notification_action.dart';
import 'package:quick_notes/models/notification_payload.dart';
import 'package:quick_notes/models/recurrence_rule.dart';
import 'package:quick_notes/models/reminder_mode.dart';
import 'package:quick_notes/models/reminder_schedule_result.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/models/task_item.dart';
import 'package:quick_notes/models/task_status.dart';
import 'package:quick_notes/repositories/tasks_repository.dart';
import 'package:quick_notes/services/android_reminder_scheduler.dart';
import 'package:quick_notes/services/clock_service.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/notification_action_handler.dart';
import 'package:quick_notes/services/notification_id_manager.dart';
import 'package:quick_notes/services/session_manager.dart';
import 'package:quick_notes/services/task_engine.dart';

/// Stateful in-memory mock modeling the TWO separate Android stores proven in
/// `flutter_local_notifications-22.0.1`, Android O+ channel immutability,
/// force-stop/reboot lifecycle, and alarm-fire channel resurrection.
///
/// Mock boundaries vs real Android behaviour:
/// - Store 1 (`alarmManagerTriggers`) models OS `AlarmManager` `PendingIntent`s;
///   cleared on `simulateForceStop()` and `simulateReboot()`.
/// - Store 2 (`scheduledNotificationsCache` / `persistedNotificationsCacheDisk`)
///   models `SharedPreferences("scheduled_notifications")`, supporting `.apply()`
///   lag simulation (`simulateApplyLag`), and is the ONLY store read by
///   `pendingNotificationRequests()` and `simulateBootReceiver()`.
/// - `osChannels` models Android O+ `NotificationManager` channel immutability by
///   ignoring attribute overwrites on an already-created channel ID.
/// - `simulateAlarmFire(id)` models `ScheduledNotificationReceiver ->
///   createNotification -> canCreateNotificationChannel -> setupNotificationChannel`,
///   proving whether a stale `v3` `PendingIntent` would resurrect `v3`.
/// - Dart mocks cannot execute real Android JVM/OS code (`AlarmManager`,
///   `BootReceiver`, Doze, OEM battery killers, or real `SharedPreferences` IPC),
///   and `AndroidReminderScheduler.scheduleReminderDetailed` compares
///   `reminderTime` against wall-clock `DateTime.now().toUtc()`.
class MockAndroidPlatformHarness {
  final Map<String, Map<String, dynamic>> osChannels = {};

  /// Store 1: Actual OS AlarmManager PendingIntents + trigger metadata.
  final Map<int, Map<String, dynamic>> alarmManagerTriggers = {};

  /// Store 2 (in-memory view): SharedPreferences("scheduled_notifications").
  final Map<int, Map<String, dynamic>> scheduledNotificationsCache = {};

  /// Store 2 (disk backing): persists across reboot/process death.
  final Map<int, Map<String, dynamic>> persistedNotificationsCacheDisk = {};

  final List<Map<String, dynamic>> activeNotifications = [];
  final List<MethodCall> methodCalls = [];

  FutureOr<void> Function(Map<String, dynamic> args)? onCreateChannel;
  FutureOr<void> Function(String channelId)? onDeleteChannel;
  FutureOr<void> Function(int id)? onCancel;
  FutureOr<void> Function(Map<String, dynamic> args)? onZonedSchedule;

  bool exactAlarmsAllowed = true;
  bool notificationsEnabled = true;
  bool throwOnPermissionPrompt = true;
  bool simulateApplyLag = false;

  void seedLegacyV3Channel() {
    osChannels[AndroidReminderScheduler.legacyAlarmChannelIdV3] = {
      'id': AndroidReminderScheduler.legacyAlarmChannelIdV3,
      'name': 'Task Alarms',
      'description': 'Legacy v3 alarm channel',
      'ledColor': 0,
      'showBadge': true,
      'bypassDnd': false,
      'enableLights': false,
      'playSound': true,
      'enableVibration': true,
      'importance': Importance.max.value,
      'audioAttributesUsage': AudioAttributesUsage.notification.value,
      'sound': 'content://settings/system/alarm_alert',
      'soundSource': 1,
    };
  }

  void seedNotificationChannelV3() {
    osChannels[AndroidReminderScheduler.notificationChannelIdV3] = {
      'id': AndroidReminderScheduler.notificationChannelIdV3,
      'name': 'Task Notifications',
      'description': 'Standard notifications for task reminders',
      'ledColor': 0,
      'showBadge': true,
      'bypassDnd': false,
      'enableLights': false,
      'playSound': true,
      'enableVibration': true,
      'importance': Importance.high.value,
      'audioAttributesUsage': AudioAttributesUsage.notification.value,
      'sound': null,
      'soundSource': null,
    };
  }

  void seedAlarmChannelV4() {
    osChannels[AndroidReminderScheduler.channelId] = {
      'id': AndroidReminderScheduler.channelId,
      'name': AndroidReminderScheduler.channelName,
      'description': AndroidReminderScheduler.channelDescription,
      'ledColor': 0,
      'showBadge': true,
      'bypassDnd': false,
      'enableLights': false,
      'playSound': true,
      'enableVibration': true,
      'importance': Importance.max.value,
      'audioAttributesUsage': AudioAttributesUsage.alarm.value,
      'sound': 'content://settings/system/alarm_alert',
      'soundSource': 1,
    };
  }

  void seedScheduledAlarm({
    required int id,
    required String channelId,
    required DateTime scheduledTimeUtc,
    String title = 'Seeded Reminder',
    String body = 'Task Reminder',
    String? payload,
    int? matchDateTimeComponents,
    int? audioAttributesUsage,
    String scheduleMode = 'exactAllowWhileIdle',
    bool fullScreenIntent = false,
  }) {
    final entry = <String, dynamic>{
      'id': id,
      'title': title,
      'body': body,
      'channelId': channelId,
      'channelName': channelId == AndroidReminderScheduler.notificationChannelIdV3
          ? 'Task Notifications'
          : 'Task Alarms',
      'channelDescription':
          channelId == AndroidReminderScheduler.legacyAlarmChannelIdV3
              ? 'Legacy v3 alarm channel'
              : 'Full alarm ringtone notifications for task reminders',
      'scheduledDateTimeISO8601': scheduledTimeUtc.toUtc().toIso8601String(),
      'matchDateTimeComponents': matchDateTimeComponents,
      'audioAttributesUsage': audioAttributesUsage ??
          (channelId == AndroidReminderScheduler.channelId
              ? AudioAttributesUsage.alarm.value
              : AudioAttributesUsage.notification.value),
      'scheduleMode': scheduleMode,
      'fullScreenIntent': fullScreenIntent,
      'actions': <Map<String, dynamic>>[],
      'payload': payload ?? '',
      'importance': channelId == AndroidReminderScheduler.notificationChannelIdV3
          ? Importance.high.value
          : Importance.max.value,
      'playSound': true,
      'enableVibration': true,
      'sound': channelId == AndroidReminderScheduler.notificationChannelIdV3
          ? null
          : 'content://settings/system/alarm_alert',
      'soundSource':
          channelId == AndroidReminderScheduler.notificationChannelIdV3 ? null : 1,
    };
    alarmManagerTriggers[id] = Map<String, dynamic>.from(entry);
    scheduledNotificationsCache[id] = Map<String, dynamic>.from(entry);
    if (!simulateApplyLag) {
      persistedNotificationsCacheDisk[id] = Map<String, dynamic>.from(entry);
    }
  }

  void flushCacheToDisk() {
    persistedNotificationsCacheDisk
      ..clear()
      ..addEntries(
        scheduledNotificationsCache.entries.map(
          (e) => MapEntry(e.key, Map<String, dynamic>.from(e.value)),
        ),
      );
  }

  void simulateProcessKillWithUnflushedApply() {
    alarmManagerTriggers.clear();
    scheduledNotificationsCache
      ..clear()
      ..addEntries(
        persistedNotificationsCacheDisk.entries.map(
          (e) => MapEntry(e.key, Map<String, dynamic>.from(e.value)),
        ),
      );
  }

  void simulateForceStop() {
    // Android force-stop cancels all AlarmManager PendingIntents (Store 1)
    // while SharedPreferences("scheduled_notifications") (Store 2) stays intact.
    alarmManagerTriggers.clear();
  }

  void simulateReboot() {
    alarmManagerTriggers.clear();
    activeNotifications.clear();
  }

  void simulateBootReceiver() {
    // BootReceiver reads Store 2 from disk and re-arms Store 1.
    for (final entry in persistedNotificationsCacheDisk.entries) {
      alarmManagerTriggers[entry.key] = Map<String, dynamic>.from(entry.value);
    }
    scheduledNotificationsCache
      ..clear()
      ..addEntries(
        persistedNotificationsCacheDisk.entries.map(
          (e) => MapEntry(e.key, Map<String, dynamic>.from(e.value)),
        ),
      );
  }

  void simulateRebootWithBootReceiver() {
    simulateReboot();
    simulateBootReceiver();
  }

  /// Models `ScheduledNotificationReceiver -> createNotification ->
  /// canCreateNotificationChannel -> setupNotificationChannel`.
  bool simulateAlarmFire(int id) {
    final trigger = alarmManagerTriggers[id];
    if (trigger == null) {
      return false;
    }

    if (trigger['matchDateTimeComponents'] == null) {
      alarmManagerTriggers.remove(id);
      scheduledNotificationsCache.remove(id);
      if (!simulateApplyLag) {
        persistedNotificationsCacheDisk.remove(id);
      }
    }

    final channelId = trigger['channelId'] as String;
    if (!osChannels.containsKey(channelId)) {
      osChannels[channelId] = {
        'id': channelId,
        'name': trigger['channelName'] ?? channelId,
        'description': trigger['channelDescription'],
        'ledColor': 0,
        'showBadge': true,
        'bypassDnd': false,
        'enableLights': false,
        'playSound': trigger['playSound'] ?? true,
        'enableVibration': trigger['enableVibration'] ?? true,
        'importance': trigger['importance'] ?? Importance.max.value,
        'audioAttributesUsage': trigger['audioAttributesUsage'] ??
            AudioAttributesUsage.notification.value,
        'sound': trigger['sound'],
        'soundSource': trigger['soundSource'],
      };
    }

    activeNotifications.removeWhere((n) => n['id'] == id);
    activeNotifications.add({
      'id': id,
      'channelId': channelId,
      'title': trigger['title'],
      'body': trigger['body'],
      'payload': trigger['payload'],
    });
    return true;
  }

  Future<dynamic> handleMethodCall(MethodCall call) async {
    methodCalls.add(call);
    switch (call.method) {
      case 'initialize':
        return true;
      case 'getNotificationAppLaunchDetails':
        return <String, dynamic>{'notificationLaunchedApp': false};
      case 'createNotificationChannel':
        final args = Map<String, dynamic>.from(call.arguments as Map);
        await onCreateChannel?.call(args);
        final channelId = args['id'] as String;
        // Android O+ ignores attribute mutations on an already-created channel.
        if (!osChannels.containsKey(channelId)) {
          osChannels[channelId] = {
            'id': channelId,
            'name': args['name'] ?? channelId,
            'description': args['description'],
            'groupId': args['groupId'],
            'ledColor': args['ledColor'] ?? 0,
            'showBadge': args['showBadge'] ?? true,
            'bypassDnd': args['bypassDnd'] ?? false,
            'enableLights': args['enableLights'] ?? false,
            'playSound': args['playSound'] ?? true,
            'enableVibration': args['enableVibration'] ?? true,
            'importance': args['importance'] ?? Importance.defaultImportance.value,
            'audioAttributesUsage': args['audioAttributesUsage'] ??
                AudioAttributesUsage.notification.value,
            'sound': args['sound'],
            'soundSource': args['soundSource'],
          };
        }
        return null;
      case 'deleteNotificationChannel':
        final channelId = call.arguments as String;
        await onDeleteChannel?.call(channelId);
        osChannels.remove(channelId);
        return null;
      case 'getNotificationChannels':
        return osChannels.values
            .map((ch) => Map<String, dynamic>.from(ch))
            .toList();
      case 'getActiveNotifications':
        return activeNotifications
            .map((n) => Map<String, dynamic>.from(n))
            .toList();
      case 'areNotificationsEnabled':
        return notificationsEnabled;
      case 'canScheduleExactNotifications':
        return exactAlarmsAllowed;
      case 'requestNotificationsPermission':
      case 'requestExactAlarmsPermission':
      case 'requestFullScreenIntentPermission':
        if (throwOnPermissionPrompt) {
          throw StateError(
            'Permission prompt ${call.method} must never be called here.',
          );
        }
        return false;
      case 'zonedSchedule':
        final args = Map<String, dynamic>.from(call.arguments as Map);
        await onZonedSchedule?.call(args);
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
          'channelName': specs['channelName'],
          'channelDescription': specs['channelDescription'],
          'scheduledDateTimeISO8601': args['scheduledDateTimeISO8601'],
          'matchDateTimeComponents': args['matchDateTimeComponents'],
          'audioAttributesUsage': specs['audioAttributesUsage'],
          'scheduleMode': specs['scheduleMode'],
          'fullScreenIntent': specs['fullScreenIntent'],
          'actions': specs['actions'],
          'payload': args['payload'],
          'importance': specs['importance'],
          'playSound': specs['playSound'],
          'enableVibration': specs['enableVibration'],
          'sound': specs['sound'],
          'soundSource': specs['soundSource'],
        };
        alarmManagerTriggers[id] = Map<String, dynamic>.from(entry);
        scheduledNotificationsCache[id] = Map<String, dynamic>.from(entry);
        if (!simulateApplyLag) {
          persistedNotificationsCacheDisk[id] = Map<String, dynamic>.from(entry);
        }
        return null;
      case 'cancel':
        final rawArgs = call.arguments;
        final int? id =
            rawArgs is Map ? rawArgs['id'] as int? : rawArgs as int?;
        if (id != null) {
          await onCancel?.call(id);
          alarmManagerTriggers.remove(id);
          scheduledNotificationsCache.remove(id);
          if (!simulateApplyLag) {
            persistedNotificationsCacheDisk.remove(id);
          }
          activeNotifications.removeWhere((n) => n['id'] == id);
        }
        return null;
      case 'pendingNotificationRequests':
        // Reads ONLY Store 2 (scheduled_notifications SharedPreferences).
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const MethodChannel notificationsChannel =
      MethodChannel('dexterous.com/flutter/local_notifications');
  const MethodChannel pathProviderChannel =
      MethodChannel('plugins.flutter.io/path_provider');
  const MethodChannel secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  const String defaultUserId = 'usr_clean_v4_test';

  late Directory tempDbDir;
  late MockAndroidPlatformHarness harness;

  TaskItem buildTask({
    required String id,
    required int notificationId,
    String userId = defaultUserId,
    String title = 'Clean v4 Task',
    String description = 'Clean v4 description',
    DateTime? dueDate,
    DateTime? reminderTime,
    TaskStatus status = TaskStatus.scheduled,
    bool reminderEnabled = true,
    ReminderMode reminderMode = ReminderMode.alarm,
    bool isRecurring = false,
    RecurrenceRule? recurrence,
    String? recurringSeriesId,
    DateTime? completedAt,
  }) {
    final nowUtc = DateTime.now().toUtc();
    final targetReminder = reminderTime ?? nowUtc.add(const Duration(hours: 2));
    return TaskItem(
      id: id,
      userId: userId,
      title: title,
      description: description,
      dueDate: dueDate ?? targetReminder,
      priority: 'High',
      status: status,
      createdAt: nowUtc.subtract(const Duration(hours: 3)),
      updatedAt: nowUtc.subtract(const Duration(hours: 1)),
      completedAt: completedAt,
      reminderEnabled: reminderEnabled,
      reminderMode: reminderMode,
      reminderTime: reminderEnabled ? targetReminder : null,
      notificationId: notificationId,
      isRecurring: isRecurring,
      recurrence: recurrence,
      recurringSeriesId: recurringSeriesId,
    );
  }

  Future<void> resetAllToColdState({ClockService? clockOverride}) async {
    await DatabaseService.instance.resetForTesting();
    SessionManager().resetForTesting();
    AndroidReminderScheduler().resetForTesting();
    NotificationActionHandler.resetForTesting();
    NotificationActionHandler.clockOverride = clockOverride;
  }

  Future<void> initOfflineSession({String userId = defaultUserId}) async {
    final session = SessionManager();
    await session.init();
    await session.saveSession(
      userId: userId,
      sessionType: SessionType.offline,
    );
  }

  Future<void> seedTasksInSqlite(List<TaskItem> tasks) async {
    final db = await DatabaseService.instance.database;
    for (final task in tasks) {
      await db.insert(
        'tasks',
        task.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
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

  TaskEngine createEngine({ClockService? clock}) {
    return TaskEngine(
      repository: SqliteTasksRepository(),
      clock: clock ?? TestClock(DateTime.now().toUtc()),
      scheduler: AndroidReminderScheduler(),
    );
  }

  NotificationResponse buildActionResponse({
    required int id,
    required String actionId,
    required String payload,
  }) {
    return NotificationResponse(
      notificationResponseType:
          NotificationResponseType.selectedNotificationAction,
      id: id,
      actionId: actionId,
      payload: payload,
    );
  }

  void expectZeroPermissionPrompts(List<MethodCall> calls) {
    expect(
      calls.where(
        (c) =>
            c.method == 'requestNotificationsPermission' ||
            c.method == 'requestExactAlarmsPermission' ||
            c.method == 'requestFullScreenIntentPermission',
      ),
      isEmpty,
    );
  }

  void expectV4AlarmShape(Map<String, dynamic> alarm) {
    expect(alarm['channelId'], AndroidReminderScheduler.channelId);
    expect(alarm['audioAttributesUsage'], AudioAttributesUsage.alarm.value);
    expect(alarm['audioAttributesUsage'], 4);
    expect(alarm['fullScreenIntent'], isFalse);
    expect(alarm['scheduleMode'], 'exactAllowWhileIdle');
    expect(alarm['importance'], Importance.max.value);
    expect(alarm['playSound'], isTrue);
    expect(alarm['enableVibration'], isTrue);
    expect(alarm['sound'], 'content://settings/system/alarm_alert');
    expect(alarm['soundSource'], 1);
    final actions = alarm['actions'] as List<dynamic>?;
    expect(actions, isNotNull);
    expect(actions!.length, 3);
  }

  List<int> cancelIdsFor(List<MethodCall> calls) {
    return calls
        .where((c) => c.method == 'cancel')
        .map((c) {
          final args = c.arguments;
          return args is Map ? args['id'] as int : args as int;
        })
        .toList();
  }

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    tempDbDir = Directory.systemTemp.createTempSync('quicknotes_clean_v4_');
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    AndroidFlutterLocalNotificationsPlugin.registerWith();

    SharedPreferences.setMockInitialValues({});
    await resetAllToColdState();
    harness = MockAndroidPlatformHarness();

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

  group('Gate 3A.2 Clean v4 Reminder Architecture', () {
    test(
        '1. Successful v4 alarm creation separates v4 alarm channel from v3 notification channel and arms exact trigger',
        () async {
      final baseNow = DateTime.now().toUtc();
      final engine = createEngine(clock: TestClock(baseNow));
      await engine.initialize();

      final v4Channel = harness.osChannels[AndroidReminderScheduler.channelId];
      expect(v4Channel, isNotNull);
      expect(v4Channel!['audioAttributesUsage'], 4);
      expect(v4Channel['importance'], Importance.max.value);
      expect(v4Channel['playSound'], isTrue);
      expect(v4Channel['enableVibration'], isTrue);
      expect(v4Channel['sound'], 'content://settings/system/alarm_alert');
      expect(v4Channel['soundSource'], 1);

      final notifChannel =
          harness.osChannels[AndroidReminderScheduler.notificationChannelIdV3];
      expect(notifChannel, isNotNull);
      expect(notifChannel!['audioAttributesUsage'], 5);
      expect(notifChannel['importance'], Importance.high.value);

      final created = await engine.createTask(
        title: 'Take Medicine',
        description: 'Alarm reminder',
        dueDate: baseNow.add(const Duration(hours: 2)),
        reminderTime: baseNow.add(const Duration(hours: 1)),
        reminderEnabled: true,
        reminderMode: ReminderMode.alarm,
      );

      expect(created.status, TaskStatus.scheduled);
      expect(
        engine.lastScheduleResult?.status,
        ReminderScheduleStatus.scheduled,
      );
      expect(
        harness.alarmManagerTriggers.containsKey(created.notificationId),
        isTrue,
      );
      expect(
        harness.scheduledNotificationsCache.containsKey(created.notificationId),
        isTrue,
      );
      expectV4AlarmShape(
        harness.alarmManagerTriggers[created.notificationId]!,
      );
      expect(
        cancelIdsFor(harness.methodCalls),
        isNot(contains(created.notificationId)),
      );

      await engine.dispose();
    });

    test(
        '2. Existing alarm replacement updates in-place with ZERO pre-cancel, replaces edited updateTask time, and overwrites stale v3 PendingIntent even when !hasV3Channel so simulateAlarmFire never resurrects v3',
        () async {
      final baseNow = DateTime.now().toUtc();

      // Control proof: unreplaced v3 PendingIntent firing when v3 is absent resurrects v3.
      harness.seedScheduledAlarm(
        id: 9001,
        channelId: AndroidReminderScheduler.legacyAlarmChannelIdV3,
        scheduledTimeUtc: baseNow.add(const Duration(minutes: 10)),
      );
      expect(harness.simulateAlarmFire(9001), isTrue);
      expect(
        harness.osChannels
            .containsKey(AndroidReminderScheduler.legacyAlarmChannelIdV3),
        isTrue,
      );
      harness.osChannels.clear();
      harness.activeNotifications.clear();

      // Now seed !hasV3Channel (v3 already deleted) + old v3 PendingIntent in BOTH stores.
      harness.seedAlarmChannelV4();
      harness.seedNotificationChannelV3();

      final task = buildTask(
        id: 'task-replace-1',
        notificationId: 101,
        status: TaskStatus.scheduled,
        reminderTime: baseNow.add(const Duration(hours: 1)),
      );
      await seedTasksInSqlite([task]);
      harness.seedScheduledAlarm(
        id: 101,
        channelId: AndroidReminderScheduler.legacyAlarmChannelIdV3,
        scheduledTimeUtc: task.reminderTime!,
        title: 'Old v3 PendingIntent',
        payload: NotificationPayload(
          taskId: task.id,
          action: NotificationAction.open,
        ).jsonEncodePayload(),
      );

      final engine = createEngine(clock: TestClock(baseNow));
      await engine.initialize();

      // Must NOT assume matching ID in pendingNotificationRequests() means v4!
      expect(cancelIdsFor(harness.methodCalls), isNot(contains(101)));
      expectV4AlarmShape(harness.alarmManagerTriggers[101]!);

      // Update reminder time via updateTask -> replaces in-place with ZERO pre-cancel.
      harness.methodCalls.clear();
      final newTime = baseNow.add(const Duration(hours: 3));
      final updated = await engine.updateTask(
        task.copyWith(reminderTime: newTime, dueDate: newTime),
      );
      expect(updated.status, TaskStatus.scheduled);
      expect(cancelIdsFor(harness.methodCalls), isNot(contains(101)));
      expect(
        DateTime.parse(
          harness.alarmManagerTriggers[101]!['scheduledDateTimeISO8601']
              as String,
        ).toUtc().millisecondsSinceEpoch,
        newTime.millisecondsSinceEpoch,
      );

      // Firing the replaced PendingIntent posts on v4 and NEVER resurrects v3.
      expect(harness.simulateAlarmFire(101), isTrue);
      expect(
        harness.activeNotifications.singleWhere((n) => n['id'] == 101)['channelId'],
        AndroidReminderScheduler.channelId,
      );
      expect(
        harness.osChannels
            .containsKey(AndroidReminderScheduler.legacyAlarmChannelIdV3),
        isFalse,
      );

      await engine.dispose();
    });

    test(
        '3. Scheduling failure during replacement preserves existing OS trigger (baseId & horizons), downgrades status truthfully to waiting, and recovers back to scheduled',
        () async {
      final baseNow = DateTime.now().toUtc();
      harness.seedAlarmChannelV4();
      harness.seedNotificationChannelV3();

      final singleTask = buildTask(
        id: 'task-fail-single',
        notificationId: 201,
        status: TaskStatus.scheduled,
        reminderTime: baseNow.add(const Duration(hours: 1)),
      );
      final recTask = buildTask(
        id: 'task-fail-horizon',
        notificationId: 202,
        status: TaskStatus.scheduled,
        reminderTime: baseNow.add(const Duration(hours: 2)),
        isRecurring: true,
        recurrence: const RecurrenceRule(type: RecurrenceType.daily, interval: 2),
        recurringSeriesId: 'series-fail-202',
      );
      await seedTasksInSqlite([singleTask, recTask]);

      final engine = createEngine(clock: TestClock(baseNow));
      await engine.initialize();

      final h1 = NotificationIdManager.getHorizonId(202, 1);
      final h2 = NotificationIdManager.getHorizonId(202, 2);
      expect(harness.alarmManagerTriggers.containsKey(201), isTrue);
      expect(harness.alarmManagerTriggers.containsKey(202), isTrue);
      expect(harness.alarmManagerTriggers.containsKey(h1), isTrue);
      expect(harness.alarmManagerTriggers.containsKey(h2), isTrue);

      // 3a: Transient failure replacing 201 via updateTask preserves old trigger time!
      harness.methodCalls.clear();
      harness.onZonedSchedule = (args) {
        if (args['id'] == 201) {
          throw PlatformException(
            code: 'alarm_service_error',
            message: 'Transient AlarmManager failure',
          );
        }
      };

      final editedTime = baseNow.add(const Duration(hours: 4));
      final updated201 = await engine.updateTask(
        singleTask.copyWith(reminderTime: editedTime, dueDate: editedTime),
      );
      expect(updated201.status, TaskStatus.waiting);
      expect(cancelIdsFor(harness.methodCalls), isNot(contains(201)));
      // Original trigger remains armed in AlarmManager!
      expect(harness.alarmManagerTriggers.containsKey(201), isTrue);
      expect(
        DateTime.parse(
          harness.alarmManagerTriggers[201]!['scheduledDateTimeISO8601']
              as String,
        ).toUtc().millisecondsSinceEpoch,
        singleTask.reminderTime!.millisecondsSinceEpoch,
      );

      // 3b: Mid-horizon non-permission error on h1 preserves baseId 202 & downgrades 202 to waiting.
      harness.methodCalls.clear();
      harness.onZonedSchedule = (args) {
        if (args['id'] == h1) {
          throw PlatformException(
            code: 'alarm_service_error',
            message: 'Mid-horizon failure',
          );
        }
      };

      await engine.reconcileAlarmsWithScheduler();
      expect(cancelIdsFor(harness.methodCalls), isNot(contains(202)));
      expect(harness.alarmManagerTriggers.containsKey(202), isTrue);
      expect((await readTaskFromSqlite(recTask.id))!.status, TaskStatus.waiting);

      // 3c: Recovery retry promotes both back to scheduled cleanly.
      harness.onZonedSchedule = null;
      await engine.reconcileAlarmsWithScheduler();

      expect((await readTaskFromSqlite(singleTask.id))!.status, TaskStatus.scheduled);
      expect((await readTaskFromSqlite(recTask.id))!.status, TaskStatus.scheduled);
      expect(
        DateTime.parse(
          harness.alarmManagerTriggers[201]!['scheduledDateTimeISO8601']
              as String,
        ).toUtc().millisecondsSinceEpoch,
        editedTime.millisecondsSinceEpoch,
      );
      for (final id in [201, 202, h1, h2]) {
        expect(harness.alarmManagerTriggers.containsKey(id), isTrue);
        expectV4AlarmShape(harness.alarmManagerTriggers[id]!);
      }

      await engine.dispose();
    });

    test(
        '4. Exact-alarm permission denial and mid-schedule revocation cancel stale alarms, never fall back to inexact, downgrade scheduled -> waiting, preserve SQLite task, and resume once restored',
        () async {
      final baseNow = DateTime.now().toUtc();
      final engine = createEngine(clock: TestClock(baseNow));
      await engine.initialize();

      final task = await engine.createTask(
        title: 'Revocable Exact Task',
        dueDate: baseNow.add(const Duration(hours: 3)),
        reminderTime: baseNow.add(const Duration(hours: 2)),
        isRecurring: true,
        recurrence: const RecurrenceRule(type: RecurrenceType.daily, interval: 2),
      );
      final h1 = NotificationIdManager.getHorizonId(task.notificationId, 1);
      final h2 = NotificationIdManager.getHorizonId(task.notificationId, 2);
      expect(task.status, TaskStatus.scheduled);
      expect(harness.alarmManagerTriggers.containsKey(task.notificationId), isTrue);
      expect(harness.alarmManagerTriggers.containsKey(h1), isTrue);
      expect(harness.alarmManagerTriggers.containsKey(h2), isTrue);

      // 4a: Preflight exact-alarm revocation during reconciliation
      harness.exactAlarmsAllowed = false;
      harness.methodCalls.clear();
      await engine.reconcileAlarmsWithScheduler();

      expect(
        harness.methodCalls.where((c) => c.method == 'zonedSchedule'),
        isEmpty,
      );
      for (final id in [task.notificationId, h1, h2]) {
        expect(harness.alarmManagerTriggers.containsKey(id), isFalse);
        expect(harness.scheduledNotificationsCache.containsKey(id), isFalse);
      }
      final afterDenial = await readTaskFromSqlite(task.id);
      expect(afterDenial, isNotNull);
      expect(afterDenial!.status, TaskStatus.waiting);

      // 4b: Mid-schedule exact_alarms_not_permitted (preflight allowed, flips during zonedSchedule)
      harness.exactAlarmsAllowed = true;
      await engine.reconcileAlarmsWithScheduler();
      expect((await readTaskFromSqlite(task.id))!.status, TaskStatus.scheduled);

      harness.onZonedSchedule = (args) {
        if (args['id'] == h1) {
          harness.exactAlarmsAllowed = false;
        }
      };
      await engine.reconcileAlarmsWithScheduler();
      harness.onZonedSchedule = null;

      expect(
        engine.lastScheduleResult?.status,
        ReminderScheduleStatus.exactAlarmPermissionDenied,
      );
      for (final id in [task.notificationId, h1, h2]) {
        expect(harness.alarmManagerTriggers.containsKey(id), isFalse);
        expect(harness.scheduledNotificationsCache.containsKey(id), isFalse);
      }
      expect((await readTaskFromSqlite(task.id))!.status, TaskStatus.waiting);

      // 4c: Restore exact-alarm permission and verify clean resumption
      harness.exactAlarmsAllowed = true;
      await engine.reconcileAlarmsWithScheduler();
      expect((await readTaskFromSqlite(task.id))!.status, TaskStatus.scheduled);
      for (final id in [task.notificationId, h1, h2]) {
        expect(harness.alarmManagerTriggers.containsKey(id), isTrue);
        expectV4AlarmShape(harness.alarmManagerTriggers[id]!);
      }

      await engine.dispose();
    });

    test(
        '5. TaskStatus is never stuck as scheduled on platformFailure, exactAlarmPermissionDenied, or pastReminderTime expiring mid-reconcile',
        () async {
      final realNow = DateTime.now().toUtc();
      final clock = TestClock(realNow);

      final taskFirst = buildTask(
        id: 'task-boundary-1',
        notificationId: 301,
        status: TaskStatus.scheduled,
        reminderTime: realNow.add(const Duration(minutes: 20)),
      );
      final taskExpiresDuringReconcile = buildTask(
        id: 'task-boundary-expiring',
        notificationId: 302,
        status: TaskStatus.scheduled,
        reminderTime: realNow.add(const Duration(minutes: 5)),
      );
      final taskPastWallClock = buildTask(
        id: 'task-boundary-past-wall',
        notificationId: 303,
        status: TaskStatus.scheduled,
        reminderTime: realNow.subtract(const Duration(seconds: 2)),
      );
      // Set clock slightly earlier than taskPastWallClock so TaskEngine passes
      // the pre-check for task 303, forcing AndroidReminderScheduler to return
      // ReminderScheduleStatus.pastReminderTime.
      clock.setTime(realNow.subtract(const Duration(seconds: 10)));

      await seedTasksInSqlite([
        taskFirst,
        taskExpiresDuringReconcile,
        taskPastWallClock,
      ]);

      final engine = createEngine(clock: clock);
      harness.onZonedSchedule = (args) {
        if (args['id'] == 301) {
          // Advance clock mid-reconcile past task 302's reminderTime!
          clock.setTime(realNow.add(const Duration(minutes: 6)));
        }
      };

      await engine.initialize();
      harness.onZonedSchedule = null;

      expect((await readTaskFromSqlite(taskFirst.id))!.status, TaskStatus.scheduled);
      expect(
        (await readTaskFromSqlite(taskExpiresDuringReconcile.id))!.status,
        TaskStatus.waiting,
      );
      expect(
        (await readTaskFromSqlite(taskPastWallClock.id))!.status,
        TaskStatus.waiting,
      );

      // Creating a task with platformFailure or exactAlarmPermissionDenied never leaves status == scheduled.
      harness.onZonedSchedule = (_) {
        throw PlatformException(code: 'alarm_service_error', message: 'fail');
      };
      final failedCreate = await engine.createTask(
        title: 'Create Failure Task',
        dueDate: realNow.add(const Duration(hours: 2)),
        reminderTime: realNow.add(const Duration(hours: 1)),
      );
      expect(failedCreate.status, TaskStatus.waiting);
      harness.onZonedSchedule = null;

      harness.exactAlarmsAllowed = false;
      final deniedCreate = await engine.createTask(
        title: 'Denied Create Task',
        dueDate: realNow.add(const Duration(hours: 2)),
        reminderTime: realNow.add(const Duration(hours: 1)),
      );
      expect(deniedCreate.status, TaskStatus.waiting);

      await engine.dispose();
    });

    test(
        '6. Recurring reminder base and horizon IDs: interval:1 match components, interval:2 horizons, shrinking cleans obsolete horizons strictly after baseId succeeds, and inactive/denied cleanup catches horizon-only pending IDs',
        () async {
      final baseNow = DateTime.now().toUtc();
      final engine = createEngine(clock: TestClock(baseNow));
      await engine.initialize();

      // 6a: interval == 1 uses matchDateTimeComponents
      final weeklyTask = await engine.createTask(
        title: 'Weekly Interval 1',
        dueDate: baseNow.add(const Duration(hours: 2)),
        reminderTime: baseNow.add(const Duration(hours: 2)),
        isRecurring: true,
        recurrence: const RecurrenceRule(type: RecurrenceType.weekly, interval: 1),
      );
      expect(
        harness.alarmManagerTriggers[weeklyTask.notificationId]![
            'matchDateTimeComponents'],
        DateTimeComponents.dayOfWeekAndTime.index,
      );
      expect(
        harness.alarmManagerTriggers.containsKey(
          NotificationIdManager.getHorizonId(weeklyTask.notificationId, 1),
        ),
        isFalse,
      );

      // 6b: interval > 1 schedules baseId + horizon1 + horizon2
      final interval2Task = await engine.createTask(
        title: 'Every 2 Days',
        dueDate: baseNow.add(const Duration(hours: 3)),
        reminderTime: baseNow.add(const Duration(hours: 3)),
        isRecurring: true,
        recurrence: const RecurrenceRule(type: RecurrenceType.daily, interval: 2),
      );
      final baseId = interval2Task.notificationId;
      final h1 = NotificationIdManager.getHorizonId(baseId, 1);
      final h2 = NotificationIdManager.getHorizonId(baseId, 2);
      for (final id in [baseId, h1, h2]) {
        expect(harness.alarmManagerTriggers.containsKey(id), isTrue);
        expect(
          harness.alarmManagerTriggers[id]!['matchDateTimeComponents'],
          isNull,
        );
      }

      // 6c: Shrinking interval:2 -> interval:1 cancels obsolete h1/h2 strictly AFTER baseId succeeds
      harness.methodCalls.clear();
      final shrunkTime = baseNow.add(const Duration(hours: 4));
      await engine.updateTask(
        interval2Task.copyWith(
          reminderTime: shrunkTime,
          dueDate: shrunkTime,
          recurrence: const RecurrenceRule(type: RecurrenceType.daily, interval: 1),
        ),
      );

      final scheduleBaseIdx = harness.methodCalls.indexWhere(
        (c) =>
            c.method == 'zonedSchedule' &&
            (c.arguments as Map)['id'] == baseId,
      );
      final cancelH1Idx = harness.methodCalls.indexWhere(
        (c) => c.method == 'cancel' && (c.arguments as Map)['id'] == h1,
      );
      final cancelH2Idx = harness.methodCalls.indexWhere(
        (c) => c.method == 'cancel' && (c.arguments as Map)['id'] == h2,
      );
      expect(scheduleBaseIdx, greaterThanOrEqualTo(0));
      expect(cancelH1Idx, greaterThan(scheduleBaseIdx));
      expect(cancelH2Idx, greaterThan(scheduleBaseIdx));
      expect(harness.alarmManagerTriggers.containsKey(baseId), isTrue);
      expect(harness.alarmManagerTriggers.containsKey(h1), isFalse);
      expect(harness.alarmManagerTriggers.containsKey(h2), isFalse);

      // 6d: Inactive / exact-denied cleanup catches horizon-only pending IDs (baseId absent)
      final completedHorizonOnlyTask = buildTask(
        id: 'task-horizon-only-inactive',
        notificationId: 410,
        status: TaskStatus.completed,
        completedAt: baseNow.subtract(const Duration(minutes: 5)),
        reminderTime: baseNow.add(const Duration(hours: 5)),
        isRecurring: true,
        recurrence: const RecurrenceRule(type: RecurrenceType.daily, interval: 2),
      );
      final deniedHorizonOnlyTask = buildTask(
        id: 'task-horizon-only-denied',
        notificationId: 411,
        status: TaskStatus.waiting,
        reminderTime: baseNow.add(const Duration(hours: 6)),
        isRecurring: true,
        recurrence: const RecurrenceRule(type: RecurrenceType.daily, interval: 2),
      );
      await seedTasksInSqlite([completedHorizonOnlyTask, deniedHorizonOnlyTask]);

      final h410 = NotificationIdManager.getHorizonId(410, 1);
      final h411 = NotificationIdManager.getHorizonId(411, 2);
      harness.seedScheduledAlarm(
        id: h410,
        channelId: AndroidReminderScheduler.channelId,
        scheduledTimeUtc: baseNow.add(const Duration(days: 2)),
      );
      harness.seedScheduledAlarm(
        id: h411,
        channelId: AndroidReminderScheduler.channelId,
        scheduledTimeUtc: baseNow.add(const Duration(days: 4)),
      );

      harness.exactAlarmsAllowed = false;
      await engine.reloadFromRepository();

      expect(harness.alarmManagerTriggers.containsKey(h410), isFalse);
      expect(harness.scheduledNotificationsCache.containsKey(h410), isFalse);
      expect(harness.alarmManagerTriggers.containsKey(h411), isFalse);
      expect(harness.scheduledNotificationsCache.containsKey(h411), isFalse);

      await engine.dispose();
    });

    test(
        '7. Duplicate prevention: repeated initialize, reloadFromRepository, and reconcileAlarmsWithScheduler produce zero duplicate IDs or triggers',
        () async {
      final baseNow = DateTime.now().toUtc();
      final engine = createEngine(clock: TestClock(baseNow));
      await engine.initialize();

      final t1 = await engine.createTask(
        title: 'Single Alarm',
        dueDate: baseNow.add(const Duration(hours: 2)),
        reminderTime: baseNow.add(const Duration(hours: 2)),
      );
      final t2 = await engine.createTask(
        title: 'Custom Interval Alarm',
        dueDate: baseNow.add(const Duration(hours: 3)),
        reminderTime: baseNow.add(const Duration(hours: 3)),
        isRecurring: true,
        recurrence: const RecurrenceRule(type: RecurrenceType.daily, interval: 2),
      );

      for (int i = 0; i < 3; i++) {
        await engine.initialize();
        await engine.reloadFromRepository();
        await engine.reconcileAlarmsWithScheduler();
      }

      final expectedIds = <int>{
        t1.notificationId,
        t2.notificationId,
        NotificationIdManager.getHorizonId(t2.notificationId, 1),
        NotificationIdManager.getHorizonId(t2.notificationId, 2),
      };
      final pendingIds = await AndroidReminderScheduler().getPendingNotificationIds();
      expect(pendingIds.length, expectedIds.length);
      expect(pendingIds.toSet(), expectedIds);
      expect(harness.alarmManagerTriggers.keys.toSet(), expectedIds);

      await engine.dispose();
    });

    test(
        '8. Concurrent reconciliation attempts serialize cleanly without index errors, stale-snapshot overwrites, or SQLite/OS drift',
        () async {
      final baseNow = DateTime.now().toUtc();
      final initialTask = buildTask(
        id: 'task-concurrent-initial',
        notificationId: 501,
        status: TaskStatus.scheduled,
        reminderTime: baseNow.add(const Duration(hours: 1)),
      );
      await seedTasksInSqlite([initialTask]);

      final engine = createEngine(clock: TestClock(baseNow));
      await engine.initialize();

      final gateStarted = Completer<void>();
      final gateRelease = Completer<void>();
      bool gated = false;

      harness.onZonedSchedule = (args) async {
        if (!gated && args['id'] == 501) {
          gated = true;
          gateStarted.complete();
          await gateRelease.future;
        }
      };

      final reloadFuture = engine.reloadFromRepository();
      await gateStarted.future;

      final reconcileFuture = engine.reconcileAlarmsWithScheduler();
      final createFuture = engine.createTask(
        title: 'Created Concurrently',
        dueDate: baseNow.add(const Duration(hours: 2)),
        reminderTime: baseNow.add(const Duration(hours: 2)),
      );
      final updatedTime = baseNow.add(const Duration(hours: 5));
      final updateFuture = engine.updateTask(
        initialTask.copyWith(
          title: 'Updated Concurrently',
          reminderTime: updatedTime,
          dueDate: updatedTime,
        ),
      );

      gateRelease.complete();

      await Future.wait([reloadFuture, reconcileFuture]);
      final createdTask = await createFuture;
      final updatedTask = await updateFuture;

      expect(updatedTask.title, 'Updated Concurrently');
      expect(updatedTask.status, TaskStatus.scheduled);
      expect(createdTask.status, TaskStatus.scheduled);

      final sqliteUpdated = await readTaskFromSqlite(initialTask.id);
      final sqliteCreated = await readTaskFromSqlite(createdTask.id);
      expect(sqliteUpdated!.title, 'Updated Concurrently');
      expect(sqliteCreated, isNotNull);

      expect(harness.alarmManagerTriggers.containsKey(501), isTrue);
      expect(
        DateTime.parse(
          harness.alarmManagerTriggers[501]!['scheduledDateTimeISO8601']
              as String,
        ).toUtc().millisecondsSinceEpoch,
        updatedTime.millisecondsSinceEpoch,
      );
      expect(
        harness.alarmManagerTriggers.containsKey(createdTask.notificationId),
        isTrue,
      );

      await engine.dispose();
    });

    test(
        '9. Force-Stop + Relaunch re-arms wiped AlarmManager triggers despite intact SharedPreferences cache, and interrupted v3 cleanup completes on next launch',
        () async {
      final baseNow = DateTime.now().toUtc();
      harness.seedLegacyV3Channel();
      harness.seedNotificationChannelV3();

      final t1 = buildTask(
        id: 'task-forcestop-1',
        notificationId: 601,
        status: TaskStatus.scheduled,
        reminderTime: baseNow.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([t1]);
      harness.seedScheduledAlarm(
        id: 601,
        channelId: AndroidReminderScheduler.channelId,
        scheduledTimeUtc: t1.reminderTime!,
        payload: NotificationPayload(
          taskId: t1.id,
          action: NotificationAction.open,
        ).jsonEncodePayload(),
      );

      // Simulate `am force-stop`: Store 1 (AlarmManager) wiped; Store 2 cache still has 601!
      harness.simulateForceStop();
      expect(harness.alarmManagerTriggers, isEmpty);
      expect(harness.scheduledNotificationsCache.containsKey(601), isTrue);

      // Relaunch app
      await resetAllToColdState();
      await initOfflineSession();
      final engine = createEngine(clock: TestClock(baseNow));
      await engine.initialize();

      // Alarms MUST be re-armed in Store 1 (never trusting pendingNotificationRequests alone)
      // AND leftover v3 channel cleanup completes cleanly.
      expect(harness.alarmManagerTriggers.containsKey(601), isTrue);
      expectV4AlarmShape(harness.alarmManagerTriggers[601]!);
      expect(
        harness.osChannels
            .containsKey(AndroidReminderScheduler.legacyAlarmChannelIdV3),
        isFalse,
      );

      expect(harness.simulateAlarmFire(601), isTrue);
      expect(
        harness.activeNotifications.singleWhere((n) => n['id'] == 601)['channelId'],
        AndroidReminderScheduler.channelId,
      );

      await engine.dispose();
    });

    test(
        '10. Reboot recovery restores active alarms via BootReceiver from disk cache, never resurrects cancelled alarms, and post-boot reconciliation stays clean',
        () async {
      final baseNow = DateTime.now().toUtc();
      final engine1 = createEngine(clock: TestClock(baseNow));
      await engine1.initialize();

      final keepTask = await engine1.createTask(
        title: 'Survives Reboot',
        dueDate: baseNow.add(const Duration(hours: 2)),
        reminderTime: baseNow.add(const Duration(hours: 2)),
        isRecurring: true,
        recurrence: const RecurrenceRule(type: RecurrenceType.daily, interval: 2),
      );
      final cancelTask = await engine1.createTask(
        title: 'Cancelled Before Reboot',
        dueDate: baseNow.add(const Duration(hours: 3)),
        reminderTime: baseNow.add(const Duration(hours: 3)),
      );
      await engine1.deleteTask(cancelTask.id);
      await engine1.dispose();

      final keepIds = NotificationIdManager.getAllAssociatedIds(
        keepTask.notificationId,
      );
      for (final id in keepIds) {
        expect(harness.persistedNotificationsCacheDisk.containsKey(id), isTrue);
      }
      expect(
        harness.persistedNotificationsCacheDisk
            .containsKey(cancelTask.notificationId),
        isFalse,
      );

      // Reboot + BootReceiver
      harness.simulateRebootWithBootReceiver();
      for (final id in keepIds) {
        expect(harness.alarmManagerTriggers.containsKey(id), isTrue);
        expectV4AlarmShape(harness.alarmManagerTriggers[id]!);
      }
      expect(
        harness.alarmManagerTriggers.containsKey(cancelTask.notificationId),
        isFalse,
      );

      // Edge case: .apply() lag where cancel wasn't flushed before crash is still
      // purged cleanly on post-boot TaskEngine.initialize().
      harness.simulateApplyLag = true;
      harness.persistedNotificationsCacheDisk[9999] = {
        'id': 9999,
        'title': 'Stale Unflushed Orphan',
        'body': 'Should be purged post-boot',
        'channelId': AndroidReminderScheduler.channelId,
        'scheduledDateTimeISO8601':
            baseNow.add(const Duration(hours: 4)).toIso8601String(),
        'matchDateTimeComponents': null,
        'audioAttributesUsage': AudioAttributesUsage.alarm.value,
        'scheduleMode': 'exactAllowWhileIdle',
        'fullScreenIntent': false,
        'actions': <Map<String, dynamic>>[],
        'payload': const NotificationPayload(
          taskId: 'deleted-before-reboot',
          action: NotificationAction.open,
        ).jsonEncodePayload(),
      };
      harness.simulateRebootWithBootReceiver();
      harness.simulateApplyLag = false;
      expect(harness.alarmManagerTriggers.containsKey(9999), isTrue);

      await resetAllToColdState();
      await initOfflineSession();
      final engine2 = createEngine(clock: TestClock(baseNow));
      await engine2.initialize();

      expect(harness.alarmManagerTriggers.containsKey(9999), isFalse);
      expect(harness.alarmManagerTriggers.keys.toSet(), keepIds.toSet());
      for (final id in keepIds) {
        expectV4AlarmShape(harness.alarmManagerTriggers[id]!);
      }

      await engine2.dispose();
    });

    test(
        '11. Gate 1 regression sanity: zero permission prompts across lifecycle and NotificationsBlocked still arms exact v4 alarm',
        () async {
      final baseNow = DateTime.now().toUtc();
      harness.notificationsEnabled = false;
      harness.exactAlarmsAllowed = true;

      final engine = createEngine(clock: TestClock(baseNow));
      await engine.initialize();

      final task = await engine.createTask(
        title: 'Notifications Blocked Exact Task',
        dueDate: baseNow.add(const Duration(hours: 2)),
        reminderTime: baseNow.add(const Duration(hours: 2)),
      );
      expect(
        engine.lastScheduleResult?.status,
        ReminderScheduleStatus.scheduledNotificationsBlocked,
      );
      expect(task.status, TaskStatus.scheduled);
      expect(
        harness.alarmManagerTriggers.containsKey(task.notificationId),
        isTrue,
      );
      expectV4AlarmShape(harness.alarmManagerTriggers[task.notificationId]!);

      await engine.reconcileAlarmsWithScheduler();
      await engine.dispose();

      await resetAllToColdState();
      await initOfflineSession();
      final bgEngine = createEngine(clock: TestClock(baseNow));
      await bgEngine.initializeForBackground();
      await bgEngine.dispose();

      expectZeroPermissionPrompts(harness.methodCalls);
    });

    test(
        '12. Gate 2 regression sanity: cold notificationTapBackground action_snooze (+15m) and action_done (recurring & non-recurring) work cleanly against v4',
        () async {
      final baseNow = DateTime.now().toUtc();
      harness.seedAlarmChannelV4();
      harness.seedNotificationChannelV3();

      final snoozeTask = buildTask(
        id: 'task-g2-snooze',
        notificationId: 701,
        status: TaskStatus.scheduled,
        reminderTime: baseNow.subtract(const Duration(minutes: 2)),
      );
      final recOrig = baseNow.subtract(const Duration(minutes: 1));
      final recTask = buildTask(
        id: 'task-g2-rec-done',
        notificationId: 702,
        status: TaskStatus.scheduled,
        dueDate: recOrig,
        reminderTime: recOrig,
        isRecurring: true,
        recurrence: const RecurrenceRule(type: RecurrenceType.daily, interval: 1),
        recurringSeriesId: 'series-g2',
      );
      final nonRecTask = buildTask(
        id: 'task-g2-nonrec-done',
        notificationId: 703,
        status: TaskStatus.scheduled,
        reminderTime: baseNow.add(const Duration(hours: 1)),
      );

      await seedTasksInSqlite([snoozeTask, recTask, nonRecTask]);
      for (final id in NotificationIdManager.getAllAssociatedIds(703)) {
        harness.seedScheduledAlarm(
          id: id,
          channelId: AndroidReminderScheduler.channelId,
          scheduledTimeUtc: baseNow.add(const Duration(hours: 1)),
        );
      }

      await resetAllToColdState(clockOverride: TestClock(baseNow));
      harness.methodCalls.clear();

      // 1. action_snooze (+15m)
      notificationTapBackground(
        buildActionResponse(
          id: 701,
          actionId: 'action_snooze',
          payload: NotificationPayload(
            taskId: snoozeTask.id,
            action: NotificationAction.snooze,
            userId: defaultUserId,
          ).jsonEncodePayload(),
        ),
      );
      await NotificationActionHandler.lastBackgroundFuture!;
      expect(
        NotificationActionHandler.lastBackgroundStatus,
        BackgroundActionOutcomeStatus.executed,
      );
      expectV4AlarmShape(harness.alarmManagerTriggers[701]!);
      expect(
        DateTime.parse(
          harness.alarmManagerTriggers[701]!['scheduledDateTimeISO8601']
              as String,
        ).toUtc().millisecondsSinceEpoch,
        baseNow.add(const Duration(minutes: 15)).millisecondsSinceEpoch,
      );

      // 2. action_done on recurring task -> advances once onto v4
      notificationTapBackground(
        buildActionResponse(
          id: 702,
          actionId: 'action_done',
          payload: NotificationPayload(
            taskId: recTask.id,
            action: NotificationAction.done,
            userId: defaultUserId,
          ).jsonEncodePayload(),
        ),
      );
      await NotificationActionHandler.lastBackgroundFuture!;
      expect(
        NotificationActionHandler.lastBackgroundStatus,
        BackgroundActionOutcomeStatus.executed,
      );
      expectV4AlarmShape(harness.alarmManagerTriggers[702]!);
      expect(
        DateTime.parse(
          harness.alarmManagerTriggers[702]!['scheduledDateTimeISO8601']
              as String,
        ).toUtc().millisecondsSinceEpoch,
        recOrig.add(const Duration(days: 1)).millisecondsSinceEpoch,
      );

      // 3. action_done on non-recurring task -> completes & cancels all associated IDs
      notificationTapBackground(
        buildActionResponse(
          id: 703,
          actionId: 'action_done',
          payload: NotificationPayload(
            taskId: nonRecTask.id,
            action: NotificationAction.done,
            userId: defaultUserId,
          ).jsonEncodePayload(),
        ),
      );
      await NotificationActionHandler.lastBackgroundFuture!;
      expect(
        NotificationActionHandler.lastBackgroundStatus,
        BackgroundActionOutcomeStatus.executed,
      );
      expect((await readTaskFromSqlite(nonRecTask.id))!.completed, isTrue);
      for (final id in NotificationIdManager.getAllAssociatedIds(703)) {
        expect(harness.alarmManagerTriggers.containsKey(id), isFalse);
        expect(harness.scheduledNotificationsCache.containsKey(id), isFalse);
      }

      expectZeroPermissionPrompts(harness.methodCalls);
    });

    test(
        '13. Gate 3 audio and full-screen-intent verification: fullScreenIntent false, alarm usage == 4 / max importance, no USE_FULL_SCREEN_INTENT prompt, and notification channel stays usage == 5 / high',
        () async {
      final baseNow = DateTime.now().toUtc();
      final engine = createEngine(clock: TestClock(baseNow));
      await engine.initialize();

      final alarmTask = await engine.createTask(
        title: 'Gate 3 Alarm Task',
        dueDate: baseNow.add(const Duration(hours: 2)),
        reminderTime: baseNow.add(const Duration(hours: 2)),
        reminderMode: ReminderMode.alarm,
      );
      final notifTask = await engine.createTask(
        title: 'Gate 3 Standard Notification Task',
        dueDate: baseNow.add(const Duration(hours: 3)),
        reminderTime: baseNow.add(const Duration(hours: 3)),
        reminderMode: ReminderMode.notification,
      );

      expectV4AlarmShape(harness.alarmManagerTriggers[alarmTask.notificationId]!);

      final notifAlarm =
          harness.alarmManagerTriggers[notifTask.notificationId]!;
      expect(
        notifAlarm['channelId'],
        AndroidReminderScheduler.notificationChannelIdV3,
      );
      expect(notifAlarm['audioAttributesUsage'], AudioAttributesUsage.notification.value);
      expect(notifAlarm['audioAttributesUsage'], 5);
      expect(notifAlarm['importance'], Importance.high.value);
      expect(notifAlarm['fullScreenIntent'], isFalse);

      final notifChannel =
          harness.osChannels[AndroidReminderScheduler.notificationChannelIdV3]!;
      expect(notifChannel['audioAttributesUsage'], 5);
      expect(notifChannel['importance'], Importance.high.value);

      expect(
        harness.methodCalls
            .where((c) => c.method == 'requestFullScreenIntentPermission'),
        isEmpty,
      );

      await engine.dispose();
    });
  });
}
