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
import 'package:quick_notes/services/android_reminder_scheduler.dart';
import 'package:quick_notes/services/clock_service.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/notification_action_handler.dart';
import 'package:quick_notes/services/notification_id_manager.dart';
import 'package:quick_notes/services/session_manager.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const MethodChannel notificationsChannel =
      MethodChannel('dexterous.com/flutter/local_notifications');
  const MethodChannel pathProviderChannel =
      MethodChannel('plugins.flutter.io/path_provider');
  const MethodChannel secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  late Directory tempDbDir;
  late List<MethodCall> methodCalls;
  late bool notificationsEnabled;
  late bool exactAlarmsAllowed;
  late List<Map<String, dynamic>> pendingRequests;

  TaskItem buildTask({
    String id = 'task-gate3-1',
    String userId = 'usr_gate3_local',
    String title = 'Gate 3 Task',
    String description = 'Gate 3 description',
    DateTime? dueDate,
    DateTime? reminderTime,
    TaskStatus status = TaskStatus.waiting,
    bool reminderEnabled = true,
    ReminderMode reminderMode = ReminderMode.alarm,
    int notificationId = 401,
    bool isRecurring = false,
    RecurrenceRule? recurrence,
    String? recurringSeriesId,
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
      createdAt: nowUtc.subtract(const Duration(hours: 2)),
      updatedAt: nowUtc.subtract(const Duration(hours: 1)),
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

  Future<List<Map<String, dynamic>>> readOutboxRows({String? entityId}) async {
    final db = await DatabaseService.instance.database;
    if (entityId != null) {
      return await db.query(
        'sync_outbox',
        where: 'entityId = ?',
        whereArgs: [entityId],
        orderBy: 'localSequence ASC',
      );
    }
    return await db.query('sync_outbox', orderBy: 'localSequence ASC');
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

  void expectPreservedActions(Map<String, dynamic> platformSpecifics) {
    final rawActions = platformSpecifics['actions'] as List<dynamic>?;
    expect(rawActions, isNotNull);
    expect(rawActions!.length, 3);

    final actions = rawActions
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList();

    final done = actions.firstWhere((a) => a['id'] == 'action_done');
    expect(done['showsUserInterface'], isFalse);
    expect(done['cancelNotification'], isTrue);

    final snooze = actions.firstWhere((a) => a['id'] == 'action_snooze');
    expect(snooze['showsUserInterface'], isFalse);
    expect(snooze['cancelNotification'], isTrue);

    final open = actions.firstWhere((a) => a['id'] == 'action_open');
    expect(open['showsUserInterface'], isTrue);
    expect(open['cancelNotification'], isTrue);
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

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    tempDbDir = Directory.systemTemp.createTempSync('quicknotes_gate3_');
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    AndroidFlutterLocalNotificationsPlugin.registerWith();

    SharedPreferences.setMockInitialValues({});
    await resetAllToColdState();

    methodCalls = [];
    notificationsEnabled = true;
    exactAlarmsAllowed = true;
    pendingRequests = [];

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (call) async {
      return tempDbDir.path;
    });

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, (call) async => null);

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(notificationsChannel, (MethodCall call) async {
      methodCalls.add(call);
      switch (call.method) {
        case 'initialize':
          return true;
        case 'getNotificationAppLaunchDetails':
          return <String, dynamic>{'notificationLaunchedApp': false};
        case 'createNotificationChannel':
        case 'deleteNotificationChannel':
          return null;
        case 'areNotificationsEnabled':
          return notificationsEnabled;
        case 'canScheduleExactNotifications':
          return exactAlarmsAllowed;
        case 'requestNotificationsPermission':
        case 'requestExactAlarmsPermission':
        case 'requestFullScreenIntentPermission':
          throw StateError(
            'Permission prompt ${call.method} must never be called here.',
          );
        case 'zonedSchedule':
          final args = Map<String, dynamic>.from(call.arguments as Map);
          final id = args['id'] as int;
          pendingRequests.removeWhere((item) => item['id'] == id);
          pendingRequests.add({
            'id': id,
            'title': args['title'],
            'body': args['body'],
            'payload': args['payload'],
          });
          return null;
        case 'cancel':
          final args = call.arguments;
          final int? id = args is Map ? args['id'] as int? : args as int?;
          if (id != null) {
            pendingRequests.removeWhere((item) => item['id'] == id);
          }
          return null;
        case 'pendingNotificationRequests':
          return List<Map<String, dynamic>>.from(pendingRequests);
        case 'getNotificationChannels':
        case 'getActiveNotifications':
          return <Map<String, dynamic>>[];
        default:
          return null;
      }
    });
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

  group('Group 1 — Alarm Channel Audio Attributes & Initialization Safety', () {
    test(
        'initialize() creates quick_notes_alarm_channel_v4 and quick_notes_notification_channel_v3 with exact audio attributes, avoids deleting active channels, and triggers zero permission prompts',
        () async {
      final scheduler = AndroidReminderScheduler();

      await scheduler.initialize();

      expect(scheduler.isInitialized, isTrue);

      final channelCalls = methodCalls
          .where((c) => c.method == 'createNotificationChannel')
          .map((c) => Map<String, dynamic>.from(c.arguments as Map))
          .toList();
      expect(channelCalls.length, 3);

      final alarmChannel = channelCalls.firstWhere(
        (c) => c['id'] == 'quick_notes_alarm_channel_v4',
      );
      expect(
        alarmChannel['audioAttributesUsage'],
        AudioAttributesUsage.alarm.value,
      );
      expect(alarmChannel['audioAttributesUsage'], 4);
      expect(alarmChannel['importance'], Importance.max.value);
      expect(alarmChannel['importance'], 5);
      expect(alarmChannel['playSound'], isTrue);
      expect(alarmChannel['enableVibration'], isTrue);
      expect(alarmChannel['sound'], 'content://settings/system/alarm_alert');
      expect(alarmChannel['soundSource'], 1);
      expect(alarmChannel['channelAction'], 0);

      final notifChannel = channelCalls.firstWhere(
        (c) => c['id'] == 'quick_notes_notification_channel_v3',
      );
      expect(
        notifChannel['audioAttributesUsage'],
        AudioAttributesUsage.notification.value,
      );
      expect(notifChannel['audioAttributesUsage'], 5);
      expect(notifChannel['importance'], Importance.high.value);
      expect(notifChannel['importance'], 4);
      expect(notifChannel['playSound'], isTrue);
      expect(notifChannel['enableVibration'], isTrue);
      expect(notifChannel['sound'], isNull);
      expect(notifChannel['soundSource'], isNull);

      final deletedChannelIds = methodCalls
          .where((c) => c.method == 'deleteNotificationChannel')
          .map((c) => c.arguments as String)
          .toList();
      expect(deletedChannelIds, isNot(contains('quick_notes_alarm_channel_v4')));
      expect(
        deletedChannelIds,
        isNot(contains('quick_notes_notification_channel_v3')),
      );
      expect(
        deletedChannelIds,
        containsAll(<String>[
          'quick_notes_tasks',
          'quick_notes_alarm_channel_v2',
        ]),
      );

      expectZeroPermissionPrompts(methodCalls);
    });
  });

  group('Group 2 — fullScreenIntent: false & Notification Delivery / Actions',
      () {
    test(
        'ReminderMode.alarm single task schedules with fullScreenIntent: false, exactAllowWhileIdle, alarm channel/audio attributes, payload JSON, body fallback, and all 3 actions',
        () async {
      final scheduler = AndroidReminderScheduler();
      await scheduler.initialize();

      final customBodyTask = buildTask(
        id: 'task-alarm-custom-body',
        title: 'Take Medication',
        description: 'With food and water',
        reminderMode: ReminderMode.alarm,
        notificationId: 501,
      );

      final customResult =
          await scheduler.scheduleReminderDetailed(customBodyTask);
      expect(customResult.status, ReminderScheduleStatus.scheduled);

      final defaultBodyTask = buildTask(
        id: 'task-alarm-default-body',
        title: 'Morning Standup',
        description: '',
        reminderMode: ReminderMode.alarm,
        notificationId: 502,
      );

      final defaultResult =
          await scheduler.scheduleReminderDetailed(defaultBodyTask);
      expect(defaultResult.status, ReminderScheduleStatus.scheduled);

      final zonedCalls =
          methodCalls.where((c) => c.method == 'zonedSchedule').toList();
      expect(zonedCalls.length, 2);

      final firstArgs =
          Map<String, dynamic>.from(zonedCalls[0].arguments as Map);
      expect(firstArgs['id'], 501);
      expect(firstArgs['title'], 'Take Medication');
      expect(firstArgs['body'], 'With food and water');

      final decodedPayload =
          NotificationPayload.tryDecode(firstArgs['payload'] as String);
      expect(decodedPayload, isNotNull);
      expect(decodedPayload!.taskId, 'task-alarm-custom-body');
      expect(decodedPayload.action, NotificationAction.open);

      final specs = Map<String, dynamic>.from(
        firstArgs['platformSpecifics'] as Map,
      );
      expect(specs['fullScreenIntent'], isFalse);
      expect(specs['scheduleMode'], 'exactAllowWhileIdle');
      expect(specs['channelId'], 'quick_notes_alarm_channel_v4');
      expect(specs['importance'], 5);
      expect(specs['priority'], 2);
      expect(specs['playSound'], isTrue);
      expect(specs['sound'], 'content://settings/system/alarm_alert');
      expect(specs['soundSource'], 1);
      expect(specs['category'], 'alarm');
      expect(specs['audioAttributesUsage'], 4);
      expect(specs['visibility'], 1);
      expectPreservedActions(specs);

      final secondArgs =
          Map<String, dynamic>.from(zonedCalls[1].arguments as Map);
      expect(secondArgs['id'], 502);
      expect(secondArgs['body'], 'Task Reminder');
      final secondSpecs = Map<String, dynamic>.from(
        secondArgs['platformSpecifics'] as Map,
      );
      expect(secondSpecs['fullScreenIntent'], isFalse);
      expect(secondSpecs['audioAttributesUsage'], 4);
      expectPreservedActions(secondSpecs);
    });

    test(
        'ReminderMode.alarm custom-interval recurring task (interval: 2) schedules primary + 2 horizon alarms with fullScreenIntent: false, exactAllowWhileIdle, and audioAttributesUsage == 4',
        () async {
      final scheduler = AndroidReminderScheduler();
      await scheduler.initialize();

      const baseNotificationId = 601;
      final task = buildTask(
        id: 'task-alarm-interval-2',
        title: 'Water Plants',
        description: 'Every 2 days',
        reminderMode: ReminderMode.alarm,
        notificationId: baseNotificationId,
        isRecurring: true,
        recurrence: const RecurrenceRule(
          type: RecurrenceType.daily,
          interval: 2,
        ),
      );

      final result = await scheduler.scheduleReminderDetailed(task);
      expect(result.status, ReminderScheduleStatus.scheduled);

      final zonedCalls =
          methodCalls.where((c) => c.method == 'zonedSchedule').toList();
      expect(zonedCalls.length, 3);

      final scheduledIds = zonedCalls
          .map((c) => (c.arguments as Map)['id'] as int)
          .toList();
      expect(scheduledIds, <int>[
        baseNotificationId,
        NotificationIdManager.getHorizonId(baseNotificationId, 1),
        NotificationIdManager.getHorizonId(baseNotificationId, 2),
      ]);

      for (final call in zonedCalls) {
        final specs = Map<String, dynamic>.from(
          (call.arguments as Map)['platformSpecifics'] as Map,
        );
        expect(specs['fullScreenIntent'], isFalse);
        expect(specs['scheduleMode'], 'exactAllowWhileIdle');
        expect(specs['channelId'], 'quick_notes_alarm_channel_v4');
        expect(specs['audioAttributesUsage'], 4);
        expectPreservedActions(specs);
      }
    });

    test(
        'ReminderMode.notification task schedules with fullScreenIntent: false, exactAllowWhileIdle, notification channel/audio attributes, and all 3 actions',
        () async {
      final scheduler = AndroidReminderScheduler();
      await scheduler.initialize();

      final task = buildTask(
        id: 'task-notif-mode',
        title: 'Read Chapter 4',
        description: 'Study notes',
        reminderMode: ReminderMode.notification,
        notificationId: 701,
      );

      final result = await scheduler.scheduleReminderDetailed(task);
      expect(result.status, ReminderScheduleStatus.scheduled);

      final zonedCalls =
          methodCalls.where((c) => c.method == 'zonedSchedule').toList();
      expect(zonedCalls.length, 1);

      final args = Map<String, dynamic>.from(zonedCalls.single.arguments as Map);
      expect(args['id'], 701);
      expect(args['title'], 'Read Chapter 4');
      expect(args['body'], 'Study notes');

      final specs =
          Map<String, dynamic>.from(args['platformSpecifics'] as Map);
      expect(specs['fullScreenIntent'], isFalse);
      expect(specs['scheduleMode'], 'exactAllowWhileIdle');
      expect(specs['channelId'], 'quick_notes_notification_channel_v3');
      expect(specs['importance'], 4);
      expect(specs['priority'], 1);
      expect(specs['category'], 'reminder');
      expect(specs['audioAttributesUsage'], 5);
      expect(specs['sound'], isNull);
      expect(specs['soundSource'], isNull);
      expect(specs['visibility'], 1);
      expectPreservedActions(specs);
    });
  });

  group('Group 3 — Gate 1 & Gate 2 Compatibility Regression', () {
    test(
        'exact-alarm denial (canScheduleExactNotifications: false) refuses zonedSchedule and never falls back to inexact',
        () async {
      exactAlarmsAllowed = false;
      notificationsEnabled = true;

      final scheduler = AndroidReminderScheduler();
      await scheduler.initialize();

      pendingRequests.add({
        'id': 801,
        'title': 'Stale Alarm',
        'body': 'Old body',
        'payload': '',
      });

      final task = buildTask(
        id: 'task-exact-denied-g3',
        reminderMode: ReminderMode.alarm,
        notificationId: 801,
      );

      final result = await scheduler.scheduleReminderDetailed(task);

      expect(result.status, ReminderScheduleStatus.exactAlarmPermissionDenied);
      expect(result.isScheduled, isFalse);
      expect(result.exactAlarmGranted, isFalse);
      expect(result.needsExactAlarmPermission, isTrue);
      expect(methodCalls.where((c) => c.method == 'zonedSchedule'), isEmpty);
      expect(methodCalls.where((c) => c.method == 'cancel'), isNotEmpty);
      expect(pendingRequests, isEmpty);
      expectZeroPermissionPrompts(methodCalls);
    });

    test(
        'background notificationTapBackground action_snooze on ReminderMode.alarm task persists updated reminderTime in SQLite/outbox and reschedules with fullScreenIntent: false, exactAllowWhileIdle, alarm channel, audioAttributesUsage == 4, and zero permission prompts',
        () async {
      const userId = 'usr_gate3_snooze';
      final baseNow = DateTime.now().toUtc();
      final task = buildTask(
        id: 'task-bg-snooze-g3',
        userId: userId,
        title: 'Snoozed Alarm Task',
        reminderTime: baseNow.subtract(const Duration(minutes: 2)),
        status: TaskStatus.scheduled,
        reminderMode: ReminderMode.alarm,
        notificationId: 901,
      );

      await seedTasksInSqlite([task]);
      SharedPreferences.setMockInitialValues({
        'active_user_id': userId,
        'session_type': SessionType.offline.toValue(),
      });

      await resetAllToColdState(clockOverride: TestClock(baseNow));

      final payload = NotificationPayload(
        taskId: task.id,
        action: NotificationAction.snooze,
        userId: userId,
      ).jsonEncodePayload();

      notificationTapBackground(
        buildActionResponse(
          id: task.notificationId,
          actionId: 'action_snooze',
          payload: payload,
        ),
      );
      expect(NotificationActionHandler.lastBackgroundFuture, isNotNull);
      await NotificationActionHandler.lastBackgroundFuture!;

      expect(
        NotificationActionHandler.lastBackgroundStatus,
        BackgroundActionOutcomeStatus.executed,
      );

      final persisted = await readTaskFromSqlite(task.id);
      expect(persisted, isNotNull);
      expect(
        persisted!.reminderTime,
        baseNow.add(const Duration(minutes: 15)),
      );
      expect(persisted.status, TaskStatus.waiting);
      expect(persisted.reminderMode, ReminderMode.alarm);

      final outbox = await readOutboxRows(entityId: task.id);
      expect(outbox.length, 1);
      expect(outbox.single['operation'], 'update');
      expect(outbox.single['userId'], userId);

      final zonedCalls =
          methodCalls.where((c) => c.method == 'zonedSchedule').toList();
      expect(zonedCalls.length, 1);
      final args = Map<String, dynamic>.from(zonedCalls.single.arguments as Map);
      expect(args['id'], task.notificationId);
      final specs =
          Map<String, dynamic>.from(args['platformSpecifics'] as Map);
      expect(specs['fullScreenIntent'], isFalse);
      expect(specs['scheduleMode'], 'exactAllowWhileIdle');
      expect(specs['channelId'], 'quick_notes_alarm_channel_v4');
      expect(specs['audioAttributesUsage'], 4);
      expectPreservedActions(specs);

      expectZeroPermissionPrompts(methodCalls);
    });

    test(
        'background notificationTapBackground action_done on daily recurring ReminderMode.alarm task advances reminderTime once and reschedules with fullScreenIntent: false, audioAttributesUsage == 4, and exactAllowWhileIdle',
        () async {
      const userId = 'usr_gate3_rec_done';
      final now = DateTime.now().toUtc();
      final originalReminder = now.subtract(const Duration(minutes: 1));
      final localNow = now.toLocal();
      final todayStr =
          '${localNow.year}-${localNow.month.toString().padLeft(2, '0')}-${localNow.day.toString().padLeft(2, '0')}';

      final task = buildTask(
        id: 'task-bg-rec-done-g3',
        userId: userId,
        title: 'Daily Alarm Habit',
        dueDate: originalReminder,
        reminderTime: originalReminder,
        status: TaskStatus.scheduled,
        reminderMode: ReminderMode.alarm,
        notificationId: 902,
        isRecurring: true,
        recurrence: const RecurrenceRule(
          type: RecurrenceType.daily,
          interval: 1,
        ),
        recurringSeriesId: 'series-gate3-daily',
      );

      await seedTasksInSqlite([task]);
      SharedPreferences.setMockInitialValues({
        'active_user_id': userId,
        'session_type': SessionType.offline.toValue(),
      });

      await resetAllToColdState(clockOverride: TestClock(now));

      final payload = NotificationPayload(
        taskId: task.id,
        action: NotificationAction.done,
        userId: userId,
      ).jsonEncodePayload();

      notificationTapBackground(
        buildActionResponse(
          id: task.notificationId,
          actionId: 'action_done',
          payload: payload,
        ),
      );
      expect(NotificationActionHandler.lastBackgroundFuture, isNotNull);
      await NotificationActionHandler.lastBackgroundFuture!;

      expect(
        NotificationActionHandler.lastBackgroundStatus,
        BackgroundActionOutcomeStatus.executed,
      );

      final persisted = await readTaskFromSqlite(task.id);
      expect(persisted, isNotNull);
      expect(persisted!.completed, isFalse);
      expect(persisted.status, TaskStatus.waiting);
      expect(persisted.completedDates, <String>[todayStr]);
      expect(
        persisted.reminderTime,
        originalReminder.add(const Duration(days: 1)),
      );

      final outbox = await readOutboxRows(entityId: task.id);
      expect(outbox.length, 1);
      expect(outbox.single['operation'], 'update');

      final zonedCalls =
          methodCalls.where((c) => c.method == 'zonedSchedule').toList();
      expect(zonedCalls.length, 1);
      final args = Map<String, dynamic>.from(zonedCalls.single.arguments as Map);
      expect(args['id'], task.notificationId);
      final specs =
          Map<String, dynamic>.from(args['platformSpecifics'] as Map);
      expect(specs['fullScreenIntent'], isFalse);
      expect(specs['scheduleMode'], 'exactAllowWhileIdle');
      expect(specs['channelId'], 'quick_notes_alarm_channel_v4');
      expect(specs['audioAttributesUsage'], 4);
      expectPreservedActions(specs);

      expectZeroPermissionPrompts(methodCalls);
    });
  });
}
