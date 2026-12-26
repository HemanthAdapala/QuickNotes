import 'dart:convert';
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

class _FailingTasksRepository implements TasksRepository {
  final bool failOnGetTasks;
  final bool failOnUpdateTask;
  final List<TaskItem> seededTasks;

  _FailingTasksRepository({
    this.failOnGetTasks = false,
    this.failOnUpdateTask = false,
    this.seededTasks = const [],
  });

  @override
  Future<List<TaskItem>> getTasks() async {
    if (failOnGetTasks) {
      throw StateError('Simulated repository getTasks failure');
    }
    return List<TaskItem>.from(seededTasks);
  }

  @override
  Future<int> updateTask(TaskItem task) async {
    if (failOnUpdateTask) {
      throw StateError('Simulated repository updateTask failure');
    }
    return 1;
  }

  @override
  Future<int> deleteTask(String id) async => 1;

  @override
  Future<int> emptyTrash() async => 0;

  @override
  Future<int> generateUniqueNotificationId() async => 9999;

  @override
  Future<List<TaskItem>> getTasksForDate(DateTime date) async => const [];

  @override
  Future<List<TaskItem>> getTrashTasks() async => const [];

  @override
  Future<int> insertTask(TaskItem task) async => 1;

  @override
  Future<int> restoreTask(String id) async => 1;

  @override
  Future<int> trashTask(String id) async => 1;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const MethodChannel notificationsChannel =
      MethodChannel('dexterous.com/flutter/local_notifications');
  const MethodChannel pathProviderChannel =
      MethodChannel('plugins.flutter.io/path_provider');
  const MethodChannel secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  late Directory tempDbDir;
  late List<MethodCall> notificationCalls;
  late List<MethodCall> pathProviderCalls;
  late List<MethodCall> secureStorageCalls;
  late bool notificationsEnabled;
  late bool exactAlarmsAllowed;
  late PlatformException? Function(MethodCall call)? zonedScheduleFailure;
  late PlatformException? pathProviderFailure;
  late List<Map<String, dynamic>> pendingRequests;

  TaskItem buildTask({
    required String id,
    required String userId,
    String title = 'Gate 2 Task',
    String description = 'Background test task',
    DateTime? dueDate,
    DateTime? reminderTime,
    TaskStatus status = TaskStatus.scheduled,
    bool reminderEnabled = true,
    ReminderMode reminderMode = ReminderMode.alarm,
    int notificationId = 101,
    bool isRecurring = false,
    RecurrenceRule? recurrence,
    String? recurringSeriesId,
    List<String> completedDates = const [],
    bool isDeleted = false,
    DateTime? updatedAt,
    int version = 1,
  }) {
    final nowUtc = DateTime.now().toUtc();
    final targetReminder =
        reminderTime ?? nowUtc.add(const Duration(hours: 1));
    final targetDue = dueDate ?? targetReminder;
    return TaskItem(
      id: id,
      userId: userId,
      title: title,
      description: description,
      dueDate: targetDue,
      priority: 'High',
      status: status,
      createdAt: nowUtc.subtract(const Duration(hours: 2)),
      updatedAt: updatedAt ?? nowUtc.subtract(const Duration(hours: 1)),
      reminderEnabled: reminderEnabled,
      reminderMode: reminderMode,
      reminderTime: reminderEnabled ? targetReminder : null,
      notificationId: notificationId,
      isRecurring: isRecurring,
      recurrence: recurrence,
      recurringSeriesId: recurringSeriesId,
      completedDates: completedDates,
      isDeleted: isDeleted,
      version: version,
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

  Future<void> resetAllToColdState({
    ClockService? clockOverride,
    TasksRepository Function()? repositoryFactoryOverride,
  }) async {
    await DatabaseService.instance.resetForTesting();
    SessionManager().resetForTesting();
    AndroidReminderScheduler().resetForTesting();
    NotificationActionHandler.resetForTesting();
    NotificationActionHandler.clockOverride = clockOverride;
    NotificationActionHandler.repositoryFactoryOverride =
        repositoryFactoryOverride;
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

  NotificationResponse buildResponse({
    required int id,
    String? actionId,
    String? payload,
  }) {
    return NotificationResponse(
      notificationResponseType: actionId == 'action_open'
          ? NotificationResponseType.selectedNotification
          : NotificationResponseType.selectedNotificationAction,
      id: id,
      actionId: actionId,
      payload: payload,
    );
  }

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    tempDbDir = Directory.systemTemp.createTempSync('qn_gate2_test_');
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    AndroidFlutterLocalNotificationsPlugin.registerWith();

    SharedPreferences.setMockInitialValues({});
    await resetAllToColdState();

    notificationCalls = [];
    pathProviderCalls = [];
    secureStorageCalls = [];
    notificationsEnabled = true;
    exactAlarmsAllowed = true;
    zonedScheduleFailure = null;
    pathProviderFailure = null;
    pendingRequests = [];

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (call) async {
      pathProviderCalls.add(call);
      if (pathProviderFailure != null) {
        throw pathProviderFailure!;
      }
      return tempDbDir.path;
    });

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, (call) async {
      secureStorageCalls.add(call);
      return null;
    });

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(notificationsChannel, (call) async {
      notificationCalls.add(call);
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
          throw StateError(
            'Permission prompt ${call.method} must never be called in background.',
          );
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

  group('Test Group A — Cold Background Initialization', () {
    test(
        'A1: top-level notificationTapBackground recovers offline session, completes task in temp SQLite, records sync_outbox, and emits on backgroundTaskSyncStream only',
        () async {
      const userId = 'usr_local_cold_1';
      final task = buildTask(
        id: 'task-a1',
        userId: userId,
        notificationId: 1001,
      );
      await seedTasksInSqlite([task]);
      SharedPreferences.setMockInitialValues({
        'active_user_id': userId,
        'session_type': SessionType.offline.toValue(),
      });

      await resetAllToColdState();
      expect(SessionManager().isInitialized, isFalse);
      expect(AndroidReminderScheduler().isInitialized, isFalse);

      final bgSyncedIds = <String>[];
      final fgPayloads = <NotificationPayload>[];
      final bgSub =
          NotificationActionHandler.backgroundTaskSyncStream.listen(bgSyncedIds.add);
      final fgSub =
          NotificationActionHandler.foregroundStream.listen(fgPayloads.add);
      addTearDown(() async {
        await bgSub.cancel();
        await fgSub.cancel();
      });

      final payload = NotificationPayload(
        taskId: task.id,
        action: NotificationAction.done,
        userId: userId,
      ).jsonEncodePayload();

      notificationTapBackground(
        buildResponse(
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
      expect(SessionManager().isInitialized, isTrue);
      expect(SessionManager().activeUserId, userId);

      final persisted = await readTaskFromSqlite(task.id);
      expect(persisted, isNotNull);
      expect(persisted!.completed, isTrue);
      expect(persisted.status, TaskStatus.completed);
      expect(persisted.completedAt, isNotNull);

      final outbox = await readOutboxRows(entityId: task.id);
      expect(outbox.length, 1);
      expect(outbox.single['operation'], 'update');
      expect(outbox.single['userId'], userId);

      expect(bgSyncedIds, [task.id]);
      expect(fgPayloads, isEmpty);
    });

    test(
        'A2: notificationTapBackground with Google session recovers from SharedPreferences, validates secure-storage tokens per CP05, and triggers zero permission prompts',
        () async {
      const userId = 'usr_google_cold_2';
      final task = buildTask(
        id: 'task-a2',
        userId: userId,
        notificationId: 1002,
      );
      await seedTasksInSqlite([task]);
      SharedPreferences.setMockInitialValues({
        'active_user_id': userId,
        'session_type': SessionType.google.toValue(),
      });

      await resetAllToColdState();
      notificationCalls.clear();
      secureStorageCalls.clear();

      final payload = NotificationPayload(
        taskId: task.id,
        action: NotificationAction.done,
        userId: userId,
      ).jsonEncodePayload();

      notificationTapBackground(
        buildResponse(
          id: task.notificationId,
          actionId: 'action_done',
          payload: payload,
        ),
      );
      await NotificationActionHandler.lastBackgroundFuture!;

      expect(
        NotificationActionHandler.lastBackgroundStatus,
        BackgroundActionOutcomeStatus.executed,
      );
      expect(SessionManager().activeUserId, userId);
      expect(SessionManager().activeSessionType, SessionType.google);
      final readKeys = secureStorageCalls
          .where((c) => c.method == 'read')
          .map((c) => (c.arguments as Map)['key'])
          .toList();
      expect(readKeys, equals(['auth_access_token', 'auth_id_token']));
      expect(
        secureStorageCalls.where((c) => c.method != 'read'),
        isEmpty,
      );
      expect(
        notificationCalls.where((c) =>
            c.method == 'requestNotificationsPermission' ||
            c.method == 'requestExactAlarmsPermission'),
        isEmpty,
      );

      final persisted = await readTaskFromSqlite(task.id);
      expect(persisted!.completed, isTrue);
      final outbox = await readOutboxRows(entityId: task.id);
      expect(outbox.single['userId'], userId);
    });

    test(
        'A3: warm isolate account-switch reloads SessionManager from SharedPreferences and acts on User B task while rejecting User A task',
        () async {
      const userA = 'usr_local_a';
      const userB = 'usr_google_b';
      final taskA = buildTask(
        id: 'task-user-a',
        userId: userA,
        notificationId: 1003,
      );
      final taskB = buildTask(
        id: 'task-user-b',
        userId: userB,
        notificationId: 1004,
      );
      await seedTasksInSqlite([taskA, taskB]);

      // Initialize SessionManager in memory as User A.
      SharedPreferences.setMockInitialValues({
        'active_user_id': userA,
        'session_type': SessionType.offline.toValue(),
      });
      await SessionManager().init();
      expect(SessionManager().isInitialized, isTrue);
      expect(SessionManager().activeUserId, userA);

      // Update persisted SharedPreferences store to User B without resetting SessionManager.
      SharedPreferences.setMockInitialValues({
        'active_user_id': userB,
        'session_type': SessionType.google.toValue(),
      });
      expect(SessionManager().activeUserId, userA);

      // Stale notification for User A's task (without payload userId) must fail safely.
      final staleOutcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: taskA.notificationId,
          actionId: 'action_done',
          payload: NotificationPayload(
            taskId: taskA.id,
            action: NotificationAction.done,
          ).jsonEncodePayload(),
        ),
      );
      expect(staleOutcome.status, BackgroundActionOutcomeStatus.taskNotFound);
      expect(SessionManager().activeUserId, userB);

      // User A's task remains untouched.
      final persistedA = await readTaskFromSqlite(taskA.id);
      expect(persistedA!.completed, isFalse);
      expect(await readOutboxRows(entityId: taskA.id), isEmpty);

      // User B's task executes cleanly under reloaded User B session.
      final validOutcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: taskB.notificationId,
          actionId: 'action_done',
          payload: NotificationPayload(
            taskId: taskB.id,
            action: NotificationAction.done,
          ).jsonEncodePayload(),
        ),
      );
      expect(validOutcome.status, BackgroundActionOutcomeStatus.executed);
      final persistedB = await readTaskFromSqlite(taskB.id);
      expect(persistedB!.completed, isTrue);
      final outboxB = await readOutboxRows(entityId: taskB.id);
      expect(outboxB.length, 1);
      expect(outboxB.single['userId'], userB);
    });

    test(
        'A4: background scheduler never requests permissions/Activity methods and concurrent notificationTapBackground calls serialize cleanly',
        () async {
      const userId = 'usr_local_concurrent';
      final task1 = buildTask(
        id: 'task-conc-1',
        userId: userId,
        notificationId: 1005,
      );
      final task2 = buildTask(
        id: 'task-conc-2',
        userId: userId,
        notificationId: 1006,
      );
      await seedTasksInSqlite([task1, task2]);
      SharedPreferences.setMockInitialValues({
        'active_user_id': userId,
        'session_type': SessionType.offline.toValue(),
      });

      await resetAllToColdState();
      notificationCalls.clear();

      notificationTapBackground(
        buildResponse(
          id: task1.notificationId,
          actionId: 'action_done',
          payload: NotificationPayload(
            taskId: task1.id,
            action: NotificationAction.done,
            userId: userId,
          ).jsonEncodePayload(),
        ),
      );
      final future1 = NotificationActionHandler.lastBackgroundFuture!;

      notificationTapBackground(
        buildResponse(
          id: task2.notificationId,
          actionId: 'action_done',
          payload: NotificationPayload(
            taskId: task2.id,
            action: NotificationAction.done,
            userId: userId,
          ).jsonEncodePayload(),
        ),
      );
      final future2 = NotificationActionHandler.lastBackgroundFuture!;

      await Future.wait([future1, future2]);

      expect(
        notificationCalls.where((c) => c.method == 'initialize').length,
        1,
      );
      expect(
        notificationCalls.where((c) =>
            c.method == 'requestNotificationsPermission' ||
            c.method == 'requestExactAlarmsPermission'),
        isEmpty,
      );

      final persisted1 = await readTaskFromSqlite(task1.id);
      final persisted2 = await readTaskFromSqlite(task2.id);
      expect(persisted1!.completed, isTrue);
      expect(persisted2!.completed, isTrue);
      expect((await readOutboxRows()).length, 2);
    });
  });

  group('Test Group B — Mark Done', () {
    test(
        'B1: cold action_done completes non-recurring task, increments version, writes sync_outbox row, and cancels pending notification IDs',
        () async {
      const userId = 'usr_local_b1';
      final task = buildTask(
        id: 'task-b1',
        userId: userId,
        notificationId: 2001,
        version: 1,
      );
      await seedTasksInSqlite([task]);
      SharedPreferences.setMockInitialValues({
        'active_user_id': userId,
        'session_type': SessionType.offline.toValue(),
      });
      await resetAllToColdState();

      pendingRequests.add({
        'id': task.notificationId,
        'title': task.title,
        'body': task.description,
        'payload': '',
      });

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: task.notificationId,
          actionId: 'action_done',
          payload: NotificationPayload(
            taskId: task.id,
            action: NotificationAction.done,
            userId: userId,
          ).jsonEncodePayload(),
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.executed);
      expect(
        NotificationActionHandler.lastBackgroundStatus,
        BackgroundActionOutcomeStatus.executed,
      );

      final persisted = await readTaskFromSqlite(task.id);
      expect(persisted!.completed, isTrue);
      expect(persisted.status, TaskStatus.completed);
      expect(persisted.completedAt, isNotNull);
      expect(persisted.version, 2);

      final outbox = await readOutboxRows(entityId: task.id);
      expect(outbox.length, 1);
      expect(outbox.single['operation'], 'update');
      expect(outbox.single['userId'], userId);
      expect(outbox.single['localVersion'], 2);

      final cancelledIds = notificationCalls
          .where((c) => c.method == 'cancel')
          .map((c) => (c.arguments as Map)['id'] as int)
          .toList();
      expect(
        cancelledIds,
        containsAll(NotificationIdManager.getAllAssociatedIds(task.notificationId)),
      );
      expect(pendingRequests, isEmpty);
    });

    test('B2: overdue non-recurring task marks done cleanly and cancels alarm',
        () async {
      const userId = 'usr_local_b2';
      final pastDue = DateTime.now().toUtc().subtract(const Duration(hours: 3));
      final task = buildTask(
        id: 'task-b2',
        userId: userId,
        dueDate: pastDue,
        reminderTime: pastDue,
        status: TaskStatus.missed,
        notificationId: 2002,
      );
      await seedTasksInSqlite([task]);
      SharedPreferences.setMockInitialValues({
        'active_user_id': userId,
        'session_type': SessionType.offline.toValue(),
      });
      await resetAllToColdState();
      pendingRequests.add({
        'id': task.notificationId,
        'title': task.title,
        'body': task.description,
        'payload': '',
      });

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: task.notificationId,
          actionId: 'action_done',
          payload: NotificationPayload(
            taskId: task.id,
            action: NotificationAction.done,
          ).jsonEncodePayload(),
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.executed);
      final persisted = await readTaskFromSqlite(task.id);
      expect(persisted!.completed, isTrue);
      expect(persisted.status, TaskStatus.completed);
      expect(pendingRequests, isEmpty);
    });

    test(
        'B3: overdue Daily recurring task (T = now - 1m) records today once, advances reminderTime by 1 day (no double-advance), and schedules exactAllowWhileIdle',
        () async {
      const userId = 'usr_local_b3';
      final now = DateTime.now().toUtc();
      final originalReminder = now.subtract(const Duration(minutes: 1));
      final localNow = now.toLocal();
      final todayStr =
          '${localNow.year}-${localNow.month.toString().padLeft(2, '0')}-${localNow.day.toString().padLeft(2, '0')}';

      final task = buildTask(
        id: 'task-b3-recurring',
        userId: userId,
        dueDate: originalReminder,
        reminderTime: originalReminder,
        status: TaskStatus.scheduled,
        notificationId: 2003,
        isRecurring: true,
        recurrence: const RecurrenceRule(
          type: RecurrenceType.daily,
          interval: 1,
        ),
        recurringSeriesId: 'series-b3',
      );
      await seedTasksInSqlite([task]);
      SharedPreferences.setMockInitialValues({
        'active_user_id': userId,
        'session_type': SessionType.offline.toValue(),
      });

      final clock = TestClock(now);
      await resetAllToColdState(clockOverride: clock);

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: task.notificationId,
          actionId: 'action_done',
          payload: NotificationPayload(
            taskId: task.id,
            action: NotificationAction.done,
            userId: userId,
          ).jsonEncodePayload(),
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.executed);

      final persisted = await readTaskFromSqlite(task.id);
      expect(persisted, isNotNull);
      expect(persisted!.completed, isFalse);
      expect(persisted.status, TaskStatus.waiting);
      expect(persisted.completedDates, [todayStr]);
      expect(
        persisted.reminderTime,
        originalReminder.add(const Duration(days: 1)),
      );

      final zonedCalls =
          notificationCalls.where((c) => c.method == 'zonedSchedule').toList();
      expect(zonedCalls.length, 1);
      final specs = Map<String, dynamic>.from(
        (zonedCalls.single.arguments as Map)['platformSpecifics'] as Map,
      );
      expect(specs['scheduleMode'], 'exactAllowWhileIdle');
    });

    test(
        'B4: duplicate action_done for both non-recurring and recurring tasks deduplicates cleanly in same session AND after cold singleton reset',
        () async {
      const userId = 'usr_local_b4';
      final now = DateTime.now().toUtc();
      final originalReminder = now.subtract(const Duration(minutes: 1));
      final nonRecurring = buildTask(
        id: 'task-b4-single',
        userId: userId,
        notificationId: 2004,
      );
      final recurring = buildTask(
        id: 'task-b4-recurring',
        userId: userId,
        dueDate: originalReminder,
        reminderTime: originalReminder,
        notificationId: 2005,
        isRecurring: true,
        recurrence: const RecurrenceRule(
          type: RecurrenceType.daily,
          interval: 1,
        ),
        recurringSeriesId: 'series-b4',
      );
      await seedTasksInSqlite([nonRecurring, recurring]);
      SharedPreferences.setMockInitialValues({
        'active_user_id': userId,
        'session_type': SessionType.offline.toValue(),
      });

      final clock = TestClock(now);
      await resetAllToColdState(clockOverride: clock);

      // 1. Non-recurring: initial, same-session duplicate, cold-reset duplicate.
      final singleResponse = buildResponse(
        id: nonRecurring.notificationId,
        actionId: 'action_done',
        payload: NotificationPayload(
          taskId: nonRecurring.id,
          action: NotificationAction.done,
        ).jsonEncodePayload(),
      );
      expect(
        (await NotificationActionHandler.handleBackgroundResponseWithOutcome(
                singleResponse))
            .status,
        BackgroundActionOutcomeStatus.executed,
      );
      expect(
        (await NotificationActionHandler.handleBackgroundResponseWithOutcome(
                singleResponse))
            .status,
        BackgroundActionOutcomeStatus.duplicateOrNotActionable,
      );

      await resetAllToColdState(clockOverride: clock);
      expect(
        (await NotificationActionHandler.handleBackgroundResponseWithOutcome(
                singleResponse))
            .status,
        BackgroundActionOutcomeStatus.duplicateOrNotActionable,
      );
      expect((await readOutboxRows(entityId: nonRecurring.id)).length, 1);

      // 2. Recurring: initial, same-session duplicate, cold-reset duplicate.
      final recResponse = buildResponse(
        id: recurring.notificationId,
        actionId: 'action_done',
        payload: NotificationPayload(
          taskId: recurring.id,
          action: NotificationAction.done,
        ).jsonEncodePayload(),
      );
      expect(
        (await NotificationActionHandler.handleBackgroundResponseWithOutcome(
                recResponse))
            .status,
        BackgroundActionOutcomeStatus.executed,
      );
      notificationCalls.clear();

      expect(
        (await NotificationActionHandler.handleBackgroundResponseWithOutcome(
                recResponse))
            .status,
        BackgroundActionOutcomeStatus.duplicateOrNotActionable,
      );

      await resetAllToColdState(clockOverride: clock);
      expect(
        (await NotificationActionHandler.handleBackgroundResponseWithOutcome(
                recResponse))
            .status,
        BackgroundActionOutcomeStatus.duplicateOrNotActionable,
      );

      final persistedRec = await readTaskFromSqlite(recurring.id);
      expect(
        persistedRec!.reminderTime,
        originalReminder.add(const Duration(days: 1)),
      );
      expect(persistedRec.completedDates.length, 1);
      expect(
        notificationCalls.where((c) => c.method == 'zonedSchedule'),
        isEmpty,
      );
      expect((await readOutboxRows(entityId: recurring.id)).length, 1);
    });

    test(
        'B5: non-existent taskId returns taskNotFound without mutating other SQLite rows',
        () async {
      const userId = 'usr_local_b5';
      final existing = buildTask(
        id: 'task-b5-existing',
        userId: userId,
        notificationId: 2006,
      );
      await seedTasksInSqlite([existing]);
      SharedPreferences.setMockInitialValues({
        'active_user_id': userId,
        'session_type': SessionType.offline.toValue(),
      });
      await resetAllToColdState();

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 9999,
          actionId: 'action_done',
          payload: const NotificationPayload(
            taskId: 'missing-task-id',
            action: NotificationAction.done,
          ).jsonEncodePayload(),
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.taskNotFound);
      final persisted = await readTaskFromSqlite(existing.id);
      expect(persisted!.completed, isFalse);
      expect(persisted.version, 1);
      expect(await readOutboxRows(), isEmpty);
      expect(
        notificationCalls.where(
            (c) => c.method == 'cancel' || c.method == 'zonedSchedule'),
        isEmpty,
      );
    });
  });

  group('Test Group C — Snooze', () {
    test(
        'C1: cold action_snooze sets reminderTime = clock.now + 15m, preserves notificationId & channel, cancels old alarm, and schedules exactAllowWhileIdle',
        () async {
      const userId = 'usr_local_c1';
      final baseNow = DateTime.now().toUtc();
      final task = buildTask(
        id: 'task-c1',
        userId: userId,
        reminderTime: baseNow.subtract(const Duration(minutes: 2)),
        reminderMode: ReminderMode.alarm,
        notificationId: 3001,
      );
      await seedTasksInSqlite([task]);
      SharedPreferences.setMockInitialValues({
        'active_user_id': userId,
        'session_type': SessionType.offline.toValue(),
      });

      final clock = TestClock(baseNow);
      await resetAllToColdState(clockOverride: clock);
      pendingRequests.add({
        'id': task.notificationId,
        'title': task.title,
        'body': task.description,
        'payload': '',
      });

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: task.notificationId,
          actionId: 'action_snooze',
          payload: NotificationPayload(
            taskId: task.id,
            action: NotificationAction.snooze,
          ).jsonEncodePayload(),
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.executed);
      final persisted = await readTaskFromSqlite(task.id);
      expect(persisted!.reminderTime, baseNow.add(const Duration(minutes: 15)));
      expect(persisted.notificationId, task.notificationId);
      expect(persisted.reminderMode, ReminderMode.alarm);
      expect(persisted.status, TaskStatus.waiting);

      final cancelCalls =
          notificationCalls.where((c) => c.method == 'cancel').toList();
      expect(cancelCalls, isNotEmpty);

      final zonedCalls =
          notificationCalls.where((c) => c.method == 'zonedSchedule').toList();
      expect(zonedCalls.length, 1);
      final args = Map<String, dynamic>.from(zonedCalls.single.arguments as Map);
      expect(args['id'], task.notificationId);
      final specs =
          Map<String, dynamic>.from(args['platformSpecifics'] as Map);
      expect(specs['scheduleMode'], 'exactAllowWhileIdle');
      expect(specs['channelId'], AndroidReminderScheduler.channelId);
    });

    test(
        'C2: snooze when canScheduleExactNotifications is false cancels stale alarm, never calls zonedSchedule or requestExactAlarmsPermission, and returns exactAlarmDenied',
        () async {
      const userId = 'usr_local_c2';
      final baseNow = DateTime.now().toUtc();
      final task = buildTask(
        id: 'task-c2',
        userId: userId,
        reminderTime: baseNow.subtract(const Duration(minutes: 1)),
        notificationId: 3002,
      );
      await seedTasksInSqlite([task]);
      SharedPreferences.setMockInitialValues({
        'active_user_id': userId,
        'session_type': SessionType.offline.toValue(),
      });

      final clock = TestClock(baseNow);
      await resetAllToColdState(clockOverride: clock);
      exactAlarmsAllowed = false;
      pendingRequests.add({
        'id': task.notificationId,
        'title': task.title,
        'body': task.description,
        'payload': '',
      });

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: task.notificationId,
          actionId: 'action_snooze',
          payload: NotificationPayload(
            taskId: task.id,
            action: NotificationAction.snooze,
          ).jsonEncodePayload(),
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.exactAlarmDenied);
      expect(
        NotificationActionHandler.lastBackgroundStatus,
        BackgroundActionOutcomeStatus.exactAlarmDenied,
      );
      expect(
        notificationCalls.where((c) => c.method == 'zonedSchedule'),
        isEmpty,
      );
      expect(
        notificationCalls
            .where((c) => c.method == 'requestExactAlarmsPermission'),
        isEmpty,
      );
      expect(
        notificationCalls.where((c) => c.method == 'cancel'),
        isNotEmpty,
      );
      expect(pendingRequests, isEmpty);

      final persisted = await readTaskFromSqlite(task.id);
      expect(persisted!.status, TaskStatus.waiting);
    });

    test(
        'C3: snooze when areNotificationsEnabled == false and exactAlarmsAllowed == true still schedules exactAllowWhileIdle and succeeds',
        () async {
      const userId = 'usr_local_c3';
      final baseNow = DateTime.now().toUtc();
      final task = buildTask(
        id: 'task-c3',
        userId: userId,
        reminderTime: baseNow.subtract(const Duration(minutes: 1)),
        notificationId: 3003,
      );
      await seedTasksInSqlite([task]);
      SharedPreferences.setMockInitialValues({
        'active_user_id': userId,
        'session_type': SessionType.offline.toValue(),
      });

      final clock = TestClock(baseNow);
      await resetAllToColdState(clockOverride: clock);
      notificationsEnabled = false;
      exactAlarmsAllowed = true;

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: task.notificationId,
          actionId: 'action_snooze',
          payload: NotificationPayload(
            taskId: task.id,
            action: NotificationAction.snooze,
          ).jsonEncodePayload(),
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.executed);
      final zonedCalls =
          notificationCalls.where((c) => c.method == 'zonedSchedule').toList();
      expect(zonedCalls.length, 1);
      final specs = Map<String, dynamic>.from(
        (zonedCalls.single.arguments as Map)['platformSpecifics'] as Map,
      );
      expect(specs['scheduleMode'], 'exactAllowWhileIdle');
    });

    test(
        'C4: duplicate action_snooze within dedup window returns duplicateOrNotActionable (same isolate AND after cold reset), while advancing clock past snoozed reminderTime permits second snooze',
        () async {
      const userId = 'usr_local_c4';
      final baseNow = DateTime.now().toUtc();
      final task = buildTask(
        id: 'task-c4',
        userId: userId,
        reminderTime: baseNow.subtract(const Duration(minutes: 1)),
        notificationId: 3004,
      );
      await seedTasksInSqlite([task]);
      SharedPreferences.setMockInitialValues({
        'active_user_id': userId,
        'session_type': SessionType.offline.toValue(),
      });

      final clock = TestClock(baseNow);
      await resetAllToColdState(clockOverride: clock);

      final snoozeResponse = buildResponse(
        id: task.notificationId,
        actionId: 'action_snooze',
        payload: NotificationPayload(
          taskId: task.id,
          action: NotificationAction.snooze,
        ).jsonEncodePayload(),
      );

      // 1. First snooze succeeds: reminderTime -> baseNow + 15m.
      final firstOutcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
              snoozeResponse);
      expect(firstOutcome.status, BackgroundActionOutcomeStatus.executed);
      final firstSnoozeTime = baseNow.add(const Duration(minutes: 15));
      expect((await readTaskFromSqlite(task.id))!.reminderTime, firstSnoozeTime);
      notificationCalls.clear();

      // 2. Immediate duplicate in same isolate is rejected.
      final sameIsolateDup =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
              snoozeResponse);
      expect(
        sameIsolateDup.status,
        BackgroundActionOutcomeStatus.duplicateOrNotActionable,
      );
      expect(
        notificationCalls.where((c) => c.method == 'zonedSchedule'),
        isEmpty,
      );
      expect((await readTaskFromSqlite(task.id))!.reminderTime, firstSnoozeTime);

      // 3. Cold singleton reset (simulating fresh isolate) within dedup window is also rejected.
      await resetAllToColdState(clockOverride: clock);
      final coldDup =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
              snoozeResponse);
      expect(
        coldDup.status,
        BackgroundActionOutcomeStatus.duplicateOrNotActionable,
      );
      expect(
        notificationCalls.where((c) => c.method == 'zonedSchedule'),
        isEmpty,
      );
      expect((await readTaskFromSqlite(task.id))!.reminderTime, firstSnoozeTime);

      // 4. Advance clock past snoozed reminderTime (15m 1s later) -> legitimate second snooze allowed.
      clock.advance(const Duration(minutes: 15, seconds: 1));
      final secondSnooze =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
              snoozeResponse);
      expect(secondSnooze.status, BackgroundActionOutcomeStatus.executed);
      expect(
        (await readTaskFromSqlite(task.id))!.reminderTime,
        clock.now.add(const Duration(minutes: 15)),
      );
      expect(
        notificationCalls.where((c) => c.method == 'zonedSchedule').length,
        1,
      );
    });

    test(
        'C5: terminal states (completed, archived, cancelled, isDeleted) cannot be snoozed',
        () async {
      const userId = 'usr_local_c5';
      final completedTask = buildTask(
        id: 'task-c5-completed',
        userId: userId,
        status: TaskStatus.completed,
        notificationId: 3005,
      );
      final archivedTask = buildTask(
        id: 'task-c5-archived',
        userId: userId,
        status: TaskStatus.archived,
        notificationId: 3006,
      );
      final cancelledTask = buildTask(
        id: 'task-c5-cancelled',
        userId: userId,
        status: TaskStatus.cancelled,
        notificationId: 3007,
      );
      final deletedTask = buildTask(
        id: 'task-c5-deleted',
        userId: userId,
        status: TaskStatus.waiting,
        isDeleted: true,
        notificationId: 3008,
      );
      await seedTasksInSqlite([
        completedTask,
        archivedTask,
        cancelledTask,
        deletedTask,
      ]);
      SharedPreferences.setMockInitialValues({
        'active_user_id': userId,
        'session_type': SessionType.offline.toValue(),
      });
      await resetAllToColdState();

      for (final task in [completedTask, archivedTask, cancelledTask]) {
        final outcome =
            await NotificationActionHandler.handleBackgroundResponseWithOutcome(
          buildResponse(
            id: task.notificationId,
            actionId: 'action_snooze',
            payload: NotificationPayload(
              taskId: task.id,
              action: NotificationAction.snooze,
            ).jsonEncodePayload(),
          ),
        );
        expect(
          outcome.status,
          BackgroundActionOutcomeStatus.duplicateOrNotActionable,
        );
      }

      // Soft-deleted tasks are excluded by getTasks(), so they are rejected safely.
      final deletedOutcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: deletedTask.notificationId,
          actionId: 'action_snooze',
          payload: NotificationPayload(
            taskId: deletedTask.id,
            action: NotificationAction.snooze,
          ).jsonEncodePayload(),
        ),
      );
      expect(
        deletedOutcome.status,
        anyOf(
          BackgroundActionOutcomeStatus.duplicateOrNotActionable,
          BackgroundActionOutcomeStatus.taskNotFound,
        ),
      );

      expect(
        notificationCalls.where((c) => c.method == 'zonedSchedule'),
        isEmpty,
      );
      expect(await readOutboxRows(), isEmpty);
    });
  });

  group('Test Group D — Account Isolation', () {
    test(
        'D1: offline session updates only offline user task and records sync_outbox with usr_local_...',
        () async {
      const offlineUser = 'usr_local_d1';
      const otherUser = 'usr_google_other';
      final offlineTask = buildTask(
        id: 'task-d1-offline',
        userId: offlineUser,
        notificationId: 4001,
      );
      final otherTask = buildTask(
        id: 'task-d1-other',
        userId: otherUser,
        notificationId: 4002,
      );
      await seedTasksInSqlite([offlineTask, otherTask]);
      SharedPreferences.setMockInitialValues({
        'active_user_id': offlineUser,
        'session_type': SessionType.offline.toValue(),
      });
      await resetAllToColdState();

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: offlineTask.notificationId,
          actionId: 'action_done',
          payload: NotificationPayload(
            taskId: offlineTask.id,
            action: NotificationAction.done,
          ).jsonEncodePayload(),
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.executed);
      expect((await readTaskFromSqlite(offlineTask.id))!.completed, isTrue);
      expect((await readTaskFromSqlite(otherTask.id))!.completed, isFalse);

      final outbox = await readOutboxRows();
      expect(outbox.length, 1);
      expect(outbox.single['userId'], offlineUser);
      expect(outbox.single['entityId'], offlineTask.id);
    });

    test(
        'D2: Google session updates only Google user task and records sync_outbox with usr_google_...',
        () async {
      const googleUser = 'usr_google_d2';
      const offlineUser = 'usr_local_other';
      final googleTask = buildTask(
        id: 'task-d2-google',
        userId: googleUser,
        notificationId: 4003,
      );
      final offlineTask = buildTask(
        id: 'task-d2-offline',
        userId: offlineUser,
        notificationId: 4004,
      );
      await seedTasksInSqlite([googleTask, offlineTask]);
      SharedPreferences.setMockInitialValues({
        'active_user_id': googleUser,
        'session_type': SessionType.google.toValue(),
      });
      await resetAllToColdState();

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: googleTask.notificationId,
          actionId: 'action_done',
          payload: NotificationPayload(
            taskId: googleTask.id,
            action: NotificationAction.done,
          ).jsonEncodePayload(),
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.executed);
      expect((await readTaskFromSqlite(googleTask.id))!.completed, isTrue);
      expect((await readTaskFromSqlite(offlineTask.id))!.completed, isFalse);

      final outbox = await readOutboxRows();
      expect(outbox.length, 1);
      expect(outbox.single['userId'], googleUser);
      expect(outbox.single['entityId'], googleTask.id);
    });

    test(
        'D3: cross-user stale notification (payload userId null AND explicit userId usr_local_a) leaves both accounts and alarms untouched',
        () async {
      const userA = 'usr_local_a';
      const userB = 'usr_google_b';
      final taskA = buildTask(
        id: 'task-d3-a',
        userId: userA,
        notificationId: 4005,
      );
      final taskB = buildTask(
        id: 'task-d3-b',
        userId: userB,
        notificationId: 4006,
      );
      await seedTasksInSqlite([taskA, taskB]);
      SharedPreferences.setMockInitialValues({
        'active_user_id': userB,
        'session_type': SessionType.google.toValue(),
      });
      await resetAllToColdState();

      // Case 1: payload.userId is null.
      final nullOwnerOutcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: taskA.notificationId,
          actionId: 'action_done',
          payload: NotificationPayload(
            taskId: taskA.id,
            action: NotificationAction.done,
            userId: null,
          ).jsonEncodePayload(),
        ),
      );
      expect(
        nullOwnerOutcome.status,
        BackgroundActionOutcomeStatus.taskNotFound,
      );

      // Case 2: payload.userId explicitly belongs to User A.
      final explicitOwnerOutcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: taskA.notificationId,
          actionId: 'action_done',
          payload: NotificationPayload(
            taskId: taskA.id,
            action: NotificationAction.done,
            userId: userA,
          ).jsonEncodePayload(),
        ),
      );
      expect(
        explicitOwnerOutcome.status,
        BackgroundActionOutcomeStatus.accountMismatch,
      );

      expect((await readTaskFromSqlite(taskA.id))!.completed, isFalse);
      expect((await readTaskFromSqlite(taskB.id))!.completed, isFalse);
      expect(await readOutboxRows(), isEmpty);
      expect(
        notificationCalls.where(
            (c) => c.method == 'cancel' || c.method == 'zonedSchedule'),
        isEmpty,
      );
    });

    test(
        'D4: missing session (absent or empty active_user_id) fails safely with missingSession and zero mutations',
        () async {
      final task = buildTask(
        id: 'task-d4',
        userId: 'usr_local_d4',
        notificationId: 4007,
      );
      await seedTasksInSqlite([task]);

      for (final prefsValues in <Map<String, Object>>[
        {},
        {'active_user_id': '', 'session_type': SessionType.offline.toValue()},
      ]) {
        SharedPreferences.setMockInitialValues(prefsValues);
        await resetAllToColdState();
        notificationCalls.clear();

        final outcome =
            await NotificationActionHandler.handleBackgroundResponseWithOutcome(
          buildResponse(
            id: task.notificationId,
            actionId: 'action_done',
            payload: NotificationPayload(
              taskId: task.id,
              action: NotificationAction.done,
            ).jsonEncodePayload(),
          ),
        );

        expect(outcome.status, BackgroundActionOutcomeStatus.missingSession);
        expect((await readTaskFromSqlite(task.id))!.completed, isFalse);
        expect(await readOutboxRows(), isEmpty);
        expect(notificationCalls, isEmpty);
      }
    });

    test(
        'D5: corrupt session storage (active_user_id stored as int) fails safely with missingSession and zero exceptions',
        () async {
      final task = buildTask(
        id: 'task-d5',
        userId: 'usr_local_d5',
        notificationId: 4008,
      );
      await seedTasksInSqlite([task]);
      SharedPreferences.setMockInitialValues({
        'active_user_id': 12345,
        'session_type': SessionType.offline.toValue(),
      });
      await resetAllToColdState();

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: task.notificationId,
          actionId: 'action_done',
          payload: NotificationPayload(
            taskId: task.id,
            action: NotificationAction.done,
          ).jsonEncodePayload(),
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.missingSession);
      expect((await readTaskFromSqlite(task.id))!.completed, isFalse);
      expect(await readOutboxRows(), isEmpty);
      expect(notificationCalls, isEmpty);
    });
  });

  group('Test Group E — Idempotency & Failure Handling', () {
    test(
        'E1: action_open returns ignoredOpenAction without initializing DB or touching alarms',
        () async {
      SharedPreferences.setMockInitialValues({
        'active_user_id': 'usr_local_e1',
        'session_type': SessionType.offline.toValue(),
      });
      await resetAllToColdState();
      pathProviderCalls.clear();
      notificationCalls.clear();

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 5001,
          actionId: 'action_open',
          payload: const NotificationPayload(
            taskId: 'task-e1',
            action: NotificationAction.open,
          ).jsonEncodePayload(),
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.ignoredOpenAction);
      expect(pathProviderCalls, isEmpty);
      expect(notificationCalls, isEmpty);
    });

    test(
        'E2: malformed payloads return invalidPayload without crashing or mutating state',
        () async {
      const userId = 'usr_local_e2';
      final task = buildTask(
        id: 'task-e2',
        userId: userId,
        notificationId: 5002,
      );
      await seedTasksInSqlite([task]);
      SharedPreferences.setMockInitialValues({
        'active_user_id': userId,
        'session_type': SessionType.offline.toValue(),
      });
      await resetAllToColdState();
      notificationCalls.clear();

      for (final rawPayload in <String?>[
        null,
        '',
        'not-json',
        jsonEncode({'taskId': ''}),
      ]) {
        final outcome =
            await NotificationActionHandler.handleBackgroundResponseWithOutcome(
          buildResponse(
            id: 5002,
            actionId: 'action_done',
            payload: rawPayload,
          ),
        );
        expect(outcome.status, BackgroundActionOutcomeStatus.invalidPayload);
      }

      expect((await readTaskFromSqlite(task.id))!.completed, isFalse);
      expect(await readOutboxRows(), isEmpty);
      expect(notificationCalls, isEmpty);
    });

    test(
        'E3: unsupported actionId returns unsupportedAction without crashing or mutating state',
        () async {
      const userId = 'usr_local_e3';
      final task = buildTask(
        id: 'task-e3',
        userId: userId,
        notificationId: 5003,
      );
      await seedTasksInSqlite([task]);
      SharedPreferences.setMockInitialValues({
        'active_user_id': userId,
        'session_type': SessionType.offline.toValue(),
      });
      await resetAllToColdState();
      notificationCalls.clear();

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: task.notificationId,
          actionId: 'action_unknown',
          payload: NotificationPayload(
            taskId: task.id,
            action: NotificationAction.done,
          ).jsonEncodePayload(),
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.unsupportedAction);
      expect((await readTaskFromSqlite(task.id))!.completed, isFalse);
      expect(await readOutboxRows(), isEmpty);
      expect(notificationCalls, isEmpty);
    });

    test(
        'E4: zonedSchedule throwing exact_alarms_not_permitted during snooze returns exactAlarmDenied with no inexact retry',
        () async {
      const userId = 'usr_local_e4';
      final baseNow = DateTime.now().toUtc();
      final task = buildTask(
        id: 'task-e4',
        userId: userId,
        reminderTime: baseNow.subtract(const Duration(minutes: 1)),
        notificationId: 5004,
      );
      await seedTasksInSqlite([task]);
      SharedPreferences.setMockInitialValues({
        'active_user_id': userId,
        'session_type': SessionType.offline.toValue(),
      });

      final clock = TestClock(baseNow);
      await resetAllToColdState(clockOverride: clock);
      zonedScheduleFailure = (_) => PlatformException(
            code: 'exact_alarms_not_permitted',
            message: 'Exact alarms denied by OS',
          );

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: task.notificationId,
          actionId: 'action_snooze',
          payload: NotificationPayload(
            taskId: task.id,
            action: NotificationAction.snooze,
          ).jsonEncodePayload(),
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.exactAlarmDenied);
      expect(outcome.succeeded, isFalse);
      expect(
        NotificationActionHandler.lastBackgroundStatus,
        BackgroundActionOutcomeStatus.exactAlarmDenied,
      );
      expect(
        notificationCalls.where((c) => c.method == 'zonedSchedule').length,
        1,
      );
    });

    test(
        'E5: zonedSchedule throwing generic PlatformException during snooze returns schedulingFailed without crashing',
        () async {
      const userId = 'usr_local_e5';
      final baseNow = DateTime.now().toUtc();
      final task = buildTask(
        id: 'task-e5',
        userId: userId,
        reminderTime: baseNow.subtract(const Duration(minutes: 1)),
        notificationId: 5005,
      );
      await seedTasksInSqlite([task]);
      SharedPreferences.setMockInitialValues({
        'active_user_id': userId,
        'session_type': SessionType.offline.toValue(),
      });

      final clock = TestClock(baseNow);
      await resetAllToColdState(clockOverride: clock);
      zonedScheduleFailure = (_) => PlatformException(
            code: 'alarm_limit_reached',
            message: 'Too many alarms',
          );

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: task.notificationId,
          actionId: 'action_snooze',
          payload: NotificationPayload(
            taskId: task.id,
            action: NotificationAction.snooze,
          ).jsonEncodePayload(),
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.schedulingFailed);
      expect(outcome.succeeded, isFalse);
      expect(
        NotificationActionHandler.lastBackgroundStatus,
        BackgroundActionOutcomeStatus.schedulingFailed,
      );
    });

    test(
        'E6: database initialization failure (path_provider throws PlatformException) returns databaseFailure without crashing',
        () async {
      SharedPreferences.setMockInitialValues({
        'active_user_id': 'usr_local_e6',
        'session_type': SessionType.offline.toValue(),
      });
      await resetAllToColdState();
      pathProviderFailure = PlatformException(
        code: 'unavailable',
        message: 'Documents directory unavailable',
      );

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 5006,
          actionId: 'action_done',
          payload: const NotificationPayload(
            taskId: 'task-e6',
            action: NotificationAction.done,
          ).jsonEncodePayload(),
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.databaseFailure);
      expect(outcome.succeeded, isFalse);
      expect(
        NotificationActionHandler.lastBackgroundStatus,
        BackgroundActionOutcomeStatus.databaseFailure,
      );
    });

    test(
        'E7: repository initialization and operation failures via repositoryFactoryOverride return databaseFailure / unexpectedError cleanly',
        () async {
      const userId = 'usr_local_e7';
      SharedPreferences.setMockInitialValues({
        'active_user_id': userId,
        'session_type': SessionType.offline.toValue(),
      });

      // 1. Repository factory throws during instantiation -> databaseFailure.
      await resetAllToColdState(
        repositoryFactoryOverride: () =>
            throw StateError('Repo factory boom'),
      );
      final factoryFailOutcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 5007,
          actionId: 'action_done',
          payload: const NotificationPayload(
            taskId: 'task-e7',
            action: NotificationAction.done,
          ).jsonEncodePayload(),
        ),
      );
      expect(
        factoryFailOutcome.status,
        BackgroundActionOutcomeStatus.databaseFailure,
      );
      expect(factoryFailOutcome.succeeded, isFalse);

      // 2. Repository getTasks() throws during initializeForBackground -> databaseFailure.
      await resetAllToColdState(
        repositoryFactoryOverride: () =>
            _FailingTasksRepository(failOnGetTasks: true),
      );
      final loadFailOutcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 5007,
          actionId: 'action_done',
          payload: const NotificationPayload(
            taskId: 'task-e7',
            action: NotificationAction.done,
          ).jsonEncodePayload(),
        ),
      );
      expect(
        loadFailOutcome.status,
        BackgroundActionOutcomeStatus.databaseFailure,
      );
      expect(loadFailOutcome.succeeded, isFalse);

      // 3. Repository updateTask() throws during execution -> unexpectedError.
      final task = buildTask(
        id: 'task-e7',
        userId: userId,
        notificationId: 5007,
      );
      await resetAllToColdState(
        repositoryFactoryOverride: () => _FailingTasksRepository(
          failOnUpdateTask: true,
          seededTasks: [task],
        ),
      );
      final updateFailOutcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: task.notificationId,
          actionId: 'action_done',
          payload: NotificationPayload(
            taskId: task.id,
            action: NotificationAction.done,
          ).jsonEncodePayload(),
        ),
      );
      expect(
        updateFailOutcome.status,
        BackgroundActionOutcomeStatus.unexpectedError,
      );
      expect(updateFailOutcome.succeeded, isFalse);
    });
  });
}
