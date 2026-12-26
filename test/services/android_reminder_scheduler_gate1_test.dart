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
  late bool requestNotificationResult;
  late bool requestExactAlarmResult;
  late PlatformException? Function(MethodCall call)? zonedScheduleFailure;
  late Completer<void>? initializeGate;
  late Completer<void>? permissionRequestGate;
  late List<Map<String, dynamic>> pendingRequests;

  TaskItem buildTask({
    String id = 'task-gate1-1',
    String title = 'Gate 1 Task',
    DateTime? reminderTime,
    bool reminderEnabled = true,
    ReminderMode reminderMode = ReminderMode.alarm,
    int notificationId = 101,
    bool isRecurring = false,
    RecurrenceRule? recurrence,
  }) {
    final targetTime =
        reminderTime ?? DateTime.now().toUtc().add(const Duration(hours: 2));
    return TaskItem(
      id: id,
      title: title,
      description: 'Test description',
      dueDate: targetTime,
      priority: 'High',
      status: TaskStatus.waiting,
      reminderEnabled: reminderEnabled,
      reminderMode: reminderMode,
      reminderTime: targetTime,
      notificationId: notificationId,
      isRecurring: isRecurring,
      recurrence: recurrence,
    );
  }

  setUpAll(() async {
    tempDbDir = Directory.systemTemp.createTempSync('quicknotes_gate1_sched_');
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  tearDownAll(() async {
    try {
      tempDbDir.deleteSync(recursive: true);
    } catch (_) {}
  });

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    AndroidReminderScheduler().resetForTesting();

    SharedPreferences.setMockInitialValues({});
    methodCalls = [];
    notificationsEnabled = true;
    exactAlarmsAllowed = true;
    requestNotificationResult = true;
    requestExactAlarmResult = true;
    zonedScheduleFailure = null;
    initializeGate = null;
    permissionRequestGate = null;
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
          if (initializeGate != null) {
            await initializeGate!.future;
          }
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
          if (permissionRequestGate != null) {
            await permissionRequestGate!.future;
          }
          notificationsEnabled = requestNotificationResult;
          return requestNotificationResult;
        case 'requestExactAlarmsPermission':
          if (permissionRequestGate != null) {
            await permissionRequestGate!.future;
          }
          exactAlarmsAllowed = requestExactAlarmResult;
          return requestExactAlarmResult;
        case 'zonedSchedule':
          final error = zonedScheduleFailure?.call(call);
          if (error != null) {
            throw error;
          }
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
        default:
          return null;
      }
    });
  });

  tearDown(() async {
    AndroidReminderScheduler().resetForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(notificationsChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  group('Gate 1 — AndroidReminderScheduler Initialization & Concurrency', () {
    test(
        'initialize() NEVER calls requestNotificationsPermission or requestExactAlarmsPermission',
        () async {
      final scheduler = AndroidReminderScheduler();

      await scheduler.initialize();

      expect(scheduler.isInitialized, isTrue);
      expect(
        methodCalls.where((c) => c.method == 'requestNotificationsPermission'),
        isEmpty,
      );
      expect(
        methodCalls.where((c) => c.method == 'requestExactAlarmsPermission'),
        isEmpty,
      );
      expect(
        methodCalls.where((c) => c.method == 'createNotificationChannel').length,
        3,
      );
    });

    test(
        'concurrent initialize() calls share initialization safely without triggering permissionRequestInProgress',
        () async {
      final scheduler = AndroidReminderScheduler();
      initializeGate = Completer<void>();

      final f1 = scheduler.initialize();
      final f2 = scheduler.initialize();
      final f3 = scheduler.initialize();

      // Complete initialization once
      await Future<void>.delayed(const Duration(milliseconds: 10));
      initializeGate!.complete();
      await Future.wait([f1, f2, f3]);

      expect(scheduler.isInitialized, isTrue);
      expect(
        methodCalls.where((c) => c.method == 'initialize').length,
        1,
      );
      expect(
        methodCalls.where((c) => c.method == 'requestNotificationsPermission'),
        isEmpty,
      );
      expect(
        methodCalls.where((c) => c.method == 'requestExactAlarmsPermission'),
        isEmpty,
      );

      // Permission requests remain unblocked after concurrent initialize()
      final granted = await scheduler.requestNotificationPermission();
      expect(granted, isTrue);
    });
  });

  group('Gate 1 — Objective C & Permission Outcome Matrix', () {
    test(
        'Test B1: exactAlarmsAllowed == true and notificationsEnabled == true schedules exactAllowWhileIdle and returns ReminderScheduleStatus.scheduled',
        () async {
      final scheduler = AndroidReminderScheduler();
      await scheduler.initialize();

      final task = buildTask(
        id: 'task-granted',
        notificationId: 201,
        reminderMode: ReminderMode.alarm,
      );

      final result = await scheduler.scheduleReminderDetailed(task);

      expect(result.status, ReminderScheduleStatus.scheduled);
      expect(result.isScheduled, isTrue);
      expect(result.isFullyOperational, isTrue);
      expect(result.exactAlarmGranted, isTrue);
      expect(result.notificationsEnabled, isTrue);
      expect(result.needsExactAlarmPermission, isFalse);
      expect(result.needsNotificationPermission, isFalse);
      expect(result.hasSchedulingFailure, isFalse);

      final zonedCalls =
          methodCalls.where((c) => c.method == 'zonedSchedule').toList();
      expect(zonedCalls.length, 1);
      final platformSpecifics = Map<String, dynamic>.from(
        (zonedCalls.single.arguments as Map)['platformSpecifics'] as Map,
      );
      expect(platformSpecifics['scheduleMode'], 'exactAllowWhileIdle');
    });

    test(
        'Test B3 (Objective C): exactAlarmsAllowed == true and notificationsEnabled == false STILL schedules exactAllowWhileIdle and returns scheduledNotificationsBlocked',
        () async {
      notificationsEnabled = false;
      exactAlarmsAllowed = true;
      final scheduler = AndroidReminderScheduler();
      await scheduler.initialize();

      final task = buildTask(
        id: 'task-notif-blocked',
        notificationId: 202,
        reminderMode: ReminderMode.notification,
      );

      final result = await scheduler.scheduleReminderDetailed(task);

      expect(result.status, ReminderScheduleStatus.scheduledNotificationsBlocked);
      expect(result.isScheduled, isTrue);
      expect(result.isFullyOperational, isFalse);
      expect(result.needsNotificationPermission, isTrue);
      expect(result.needsExactAlarmPermission, isFalse);
      expect(result.exactAlarmGranted, isTrue);
      expect(result.notificationsEnabled, isFalse);
      expect(result.hasSchedulingFailure, isFalse);

      // Must STILL schedule exact alarm via zonedSchedule
      final zonedCalls =
          methodCalls.where((c) => c.method == 'zonedSchedule').toList();
      expect(zonedCalls.length, 1);
      final args = Map<String, dynamic>.from(zonedCalls.single.arguments as Map);
      expect(args['id'], 202);
      final platformSpecifics =
          Map<String, dynamic>.from(args['platformSpecifics'] as Map);
      expect(platformSpecifics['scheduleMode'], 'exactAllowWhileIdle');
      expect(pendingRequests.map((e) => e['id']), contains(202));
    });

    test(
        'exactAlarmsAllowed == false does NOT call zonedSchedule and NEVER falls back to inexact',
        () async {
      exactAlarmsAllowed = false;
      notificationsEnabled = true;
      final scheduler = AndroidReminderScheduler();
      await scheduler.initialize();

      // Seed stale alarm to confirm cleanup
      pendingRequests.add({'id': 203, 'title': 'Stale', 'body': '', 'payload': ''});

      final task = buildTask(id: 'task-no-exact', notificationId: 203);
      final result = await scheduler.scheduleReminderDetailed(task);

      expect(result.status, ReminderScheduleStatus.exactAlarmPermissionDenied);
      expect(result.isScheduled, isFalse);
      expect(result.isFullyOperational, isFalse);
      expect(result.needsExactAlarmPermission, isTrue);
      expect(result.hasSchedulingFailure, isTrue);
      expect(result.exactAlarmGranted, isFalse);

      expect(
        methodCalls.where((c) => c.method == 'zonedSchedule'),
        isEmpty,
      );
      expect(
        methodCalls.where((c) => c.method == 'cancel').isNotEmpty,
        isTrue,
      );
      expect(pendingRequests, isEmpty);

      // Boolean wrapper reflects failure
      expect(await scheduler.scheduleReminder(task), isFalse);
    });

    test(
        'zonedSchedule throwing exact_alarms_not_permitted catches error, cleans up partial alarms, and never falls back to inexact',
        () async {
      exactAlarmsAllowed = true;
      notificationsEnabled = true;
      int zonedAttempt = 0;
      zonedScheduleFailure = (call) {
        zonedAttempt++;
        // Fail on the 2nd zonedSchedule (horizon step 1) to verify partial alarm cleanup
        if (zonedAttempt == 2) {
          return PlatformException(
            code: 'exact_alarms_not_permitted',
            message: 'Exact alarms permission revoked mid-schedule',
          );
        }
        return null;
      };

      final scheduler = AndroidReminderScheduler();
      await scheduler.initialize();

      final task = buildTask(
        id: 'task-throw-exact',
        notificationId: 204,
        isRecurring: true,
        recurrence: const RecurrenceRule(
          type: RecurrenceType.daily,
          interval: 2,
        ),
      );

      final result = await scheduler.scheduleReminderDetailed(task);

      expect(result.status, ReminderScheduleStatus.exactAlarmPermissionDenied);
      expect(result.isScheduled, isFalse);
      expect(result.exactAlarmGranted, isFalse);
      expect(result.needsExactAlarmPermission, isTrue);
      expect(scheduler.lastError, isNotNull);

      // Never retried with inexact
      expect(zonedAttempt, 2);
      for (final call in methodCalls.where((c) => c.method == 'zonedSchedule')) {
        final specs = Map<String, dynamic>.from(
            (call.arguments as Map)['platformSpecifics'] as Map);
        expect(specs['scheduleMode'], 'exactAllowWhileIdle');
      }

      // Partial primary alarm (204) was cleaned up after exception
      expect(pendingRequests, isEmpty);
      final associatedIds = NotificationIdManager.getAllAssociatedIds(204);
      final cancelIds = methodCalls
          .where((c) => c.method == 'cancel')
          .map((c) => (c.arguments as Map)['id'] as int)
          .toList();
      for (final id in associatedIds) {
        expect(cancelIds, contains(id));
      }
    });

    test(
        'zonedSchedule throwing generic PlatformException cleans up partial alarms and returns platformFailure without inexact fallback',
        () async {
      exactAlarmsAllowed = true;
      notificationsEnabled = true;
      zonedScheduleFailure = (_) => PlatformException(
            code: 'alarm_service_error',
            message: 'Too many alarms registered',
          );

      final scheduler = AndroidReminderScheduler();
      await scheduler.initialize();

      final task = buildTask(id: 'task-throw-generic', notificationId: 205);
      final result = await scheduler.scheduleReminderDetailed(task);

      expect(result.status, ReminderScheduleStatus.platformFailure);
      expect(result.isScheduled, isFalse);
      expect(result.hasSchedulingFailure, isTrue);
      expect(result.errorMessage, 'Too many alarms registered');
      expect(methodCalls.where((c) => c.method == 'zonedSchedule').length, 1);
      expect(pendingRequests, isEmpty);
    });

    test(
        'past reminder time returns pastReminderTime and disabled/off returns notRequired',
        () async {
      final scheduler = AndroidReminderScheduler();
      await scheduler.initialize();

      final pastTask = buildTask(
        id: 'task-past',
        notificationId: 206,
        reminderTime: DateTime.now().toUtc().subtract(const Duration(minutes: 5)),
      );
      final pastResult = await scheduler.scheduleReminderDetailed(pastTask);
      expect(pastResult.status, ReminderScheduleStatus.pastReminderTime);
      expect(pastResult.isScheduled, isFalse);

      final offTask = buildTask(
        id: 'task-off',
        notificationId: 207,
        reminderEnabled: false,
        reminderMode: ReminderMode.off,
      );
      final offResult = await scheduler.scheduleReminderDetailed(offTask);
      expect(offResult.status, ReminderScheduleStatus.notRequired);
      expect(offResult.isScheduled, isFalse);

      expect(methodCalls.where((c) => c.method == 'zonedSchedule'), isEmpty);
    });

    test(
        'explicit permission request methods invoke OS prompts and guard concurrent requests',
        () async {
      final scheduler = AndroidReminderScheduler();
      await scheduler.initialize();

      notificationsEnabled = false;
      exactAlarmsAllowed = false;
      requestNotificationResult = true;
      requestExactAlarmResult = true;

      permissionRequestGate = Completer<void>();
      final firstReq = scheduler.requestNotificationPermission();
      final concurrentReq = scheduler.requestExactAlarmPermission();

      // Concurrent second request must short-circuit immediately
      expect(await concurrentReq, isFalse);
      expect(
        methodCalls.where((c) => c.method == 'requestExactAlarmsPermission'),
        isEmpty,
      );

      permissionRequestGate!.complete();
      expect(await firstReq, isTrue);
      permissionRequestGate = null;

      // Once finished, exact alarm request succeeds
      expect(await scheduler.requestExactAlarmPermission(), isTrue);
      expect(
        methodCalls.where((c) => c.method == 'requestNotificationsPermission').length,
        1,
      );
      expect(
        methodCalls.where((c) => c.method == 'requestExactAlarmsPermission').length,
        1,
      );
    });
  });

  group('Gate 1 — Background Notification Action Handler Isolation', () {
    test(
        'NotificationActionHandler.handleBackgroundResponse NEVER calls requestNotificationsPermission or requestExactAlarmsPermission',
        () async {
      final db = await DatabaseService.instance.database;
      await db.delete('tasks');
      await db.delete('sync_outbox');

      final session = SessionManager();
      await session.init();
      await session.saveSession(
        userId: 'usr_bg_gate1',
        sessionType: SessionType.offline,
      );

      final repo = SqliteTasksRepository();
      final futureTime = DateTime.now().toUtc().add(const Duration(hours: 3));
      final bgTask = TaskItem(
        id: 'bg-task-1',
        userId: 'usr_bg_gate1',
        title: 'Background Snooze Task',
        dueDate: futureTime,
        priority: 'High',
        status: TaskStatus.scheduled,
        reminderEnabled: true,
        reminderMode: ReminderMode.alarm,
        reminderTime: futureTime,
        notificationId: 301,
      );
      await repo.insertTask(bgTask);

      // Simulate Snooze background action (triggers scheduling via AndroidReminderScheduler)
      final snoozePayload = NotificationPayload(
        taskId: bgTask.id,
        action: NotificationAction.snooze,
      ).jsonEncodePayload();

      await NotificationActionHandler.handleBackgroundResponse(
        NotificationResponse(
          notificationResponseType:
              NotificationResponseType.selectedNotificationAction,
          id: bgTask.notificationId,
          actionId: 'action_snooze',
          payload: snoozePayload,
        ),
      );

      // Simulate Done background action
      final donePayload = NotificationPayload(
        taskId: bgTask.id,
        action: NotificationAction.done,
      ).jsonEncodePayload();

      await NotificationActionHandler.handleBackgroundResponse(
        NotificationResponse(
          notificationResponseType:
              NotificationResponseType.selectedNotificationAction,
          id: bgTask.notificationId,
          actionId: 'action_done',
          payload: donePayload,
        ),
      );

      expect(
        methodCalls.where((c) => c.method == 'requestNotificationsPermission'),
        isEmpty,
      );
      expect(
        methodCalls.where((c) => c.method == 'requestExactAlarmsPermission'),
        isEmpty,
      );

      final persisted = await repo.getTasks();
      expect(persisted.single.completed, isTrue);
      expect(persisted.single.status, TaskStatus.completed);
    });
  });
}
