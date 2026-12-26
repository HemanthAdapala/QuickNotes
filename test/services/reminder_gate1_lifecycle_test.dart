import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:quick_notes/models/reminder_mode.dart';
import 'package:quick_notes/models/reminder_schedule_result.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/models/task_status.dart';
import 'package:quick_notes/providers/tasks_provider.dart';
import 'package:quick_notes/repositories/tasks_repository.dart';
import 'package:quick_notes/services/android_reminder_scheduler.dart';
import 'package:quick_notes/services/clock_service.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/session_manager.dart';
import 'package:quick_notes/services/task_engine.dart';
import 'package:quick_notes/services/widget_data_adapter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const MethodChannel notificationsChannel =
      MethodChannel('dexterous.com/flutter/local_notifications');
  const MethodChannel pathProviderChannel =
      MethodChannel('plugins.flutter.io/path_provider');
  const MethodChannel secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  const MethodChannel homeWidgetChannel = MethodChannel('home_widget');
  const EventChannel homeWidgetUpdatesChannel =
      EventChannel('home_widget/updates');

  late Directory tempDbDir;
  late List<MethodCall> notificationCalls;
  late Map<int, Map<String, dynamic>> scheduledAlarms;
  late bool notificationsEnabled;
  late bool exactAlarmsAllowed;
  late PlatformException? Function(MethodCall call)? zonedScheduleFailure;

  late SqliteTasksRepository repository;
  late AndroidReminderScheduler scheduler;
  late TaskEngine engine;
  late TasksProvider provider;

  setUpAll(() async {
    tempDbDir = Directory.systemTemp.createTempSync('quicknotes_gate1_life_');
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
    WidgetDataAdapter.instance.resetForTesting();
    SharedPreferences.setMockInitialValues({});

    notificationCalls = [];
    scheduledAlarms = {};
    notificationsEnabled = true;
    exactAlarmsAllowed = true;
    zonedScheduleFailure = null;

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (call) async {
      return tempDbDir.path;
    });

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, (call) async => null);

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(homeWidgetChannel, (call) async => true);

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(
      homeWidgetUpdatesChannel,
      MockStreamHandler.inline(onListen: (_, __) {}),
    );

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(notificationsChannel, (MethodCall call) async {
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
          return notificationsEnabled;
        case 'requestExactAlarmsPermission':
          return exactAlarmsAllowed;
        case 'zonedSchedule':
          final error = zonedScheduleFailure?.call(call);
          if (error != null) {
            throw error;
          }
          final args = Map<String, dynamic>.from(call.arguments as Map);
          final id = args['id'] as int;
          scheduledAlarms[id] = args;
          return null;
        case 'cancel':
          final args = call.arguments;
          final int? id = args is Map ? args['id'] as int? : args as int?;
          if (id != null) {
            scheduledAlarms.remove(id);
          }
          return null;
        case 'pendingNotificationRequests':
          return scheduledAlarms.values
              .map((args) => <String, dynamic>{
                    'id': args['id'],
                    'title': args['title'],
                    'body': args['body'],
                    'payload': args['payload'],
                  })
              .toList();
        default:
          return null;
      }
    });

    final session = SessionManager();
    await session.init();
    await session.saveSession(
      userId: 'usr_gate1_lifecycle',
      sessionType: SessionType.offline,
    );

    final db = await DatabaseService.instance.database;
    await db.delete('tasks');
    await db.delete('sync_outbox');

    repository = SqliteTasksRepository();
    scheduler = AndroidReminderScheduler();
    engine = TaskEngine(
      repository: repository,
      clock: const SystemClock(),
      scheduler: scheduler,
    );
    provider = TasksProvider(engine: engine);
    await provider.loadTasks();
  });

  tearDown(() async {
    provider.dispose();
    AndroidReminderScheduler().resetForTesting();
    WidgetDataAdapter.instance.resetForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(notificationsChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(homeWidgetChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(homeWidgetUpdatesChannel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  group('Gate 1 — End-to-End TaskEngine + TasksProvider + SQLite + Scheduler Lifecycle', () {
    test(
        'new future task, edit reminder, disable, re-enable, complete, and delete keep SQLite and OS alarms in sync',
        () async {
      final future1 = DateTime.now().toUtc().add(const Duration(hours: 4));
      final future2 = DateTime.now().toUtc().add(const Duration(hours: 8));

      // 1. Create new future task with reminder
      final createResult = await provider.addTask(
        title: 'Lifecycle Task',
        description: 'Gate 1 full lifecycle',
        dueDate: future1,
        priority: 'High',
        reminderTime: future1,
        reminderEnabled: true,
        reminderMode: ReminderMode.alarm,
      );
      expect(createResult.status, ReminderScheduleStatus.scheduled);
      expect(provider.tasks.length, 1);
      final created = provider.tasks.single;
      expect(created.status, TaskStatus.scheduled);
      expect(scheduledAlarms.containsKey(created.notificationId), isTrue);

      var persisted = await repository.getTasks();
      expect(persisted.single.status, TaskStatus.scheduled);

      // 2. Edit reminder time & mode
      final editResult = await provider.updateTask(
        created.copyWith(
          dueDate: future2,
          reminderTime: future2,
          reminderMode: ReminderMode.notification,
          status: TaskStatus.scheduled,
        ),
      );
      expect(editResult.status, ReminderScheduleStatus.scheduled);
      expect(scheduledAlarms.containsKey(created.notificationId), isTrue);
      final scheduledArgs = scheduledAlarms[created.notificationId]!;
      expect(scheduledArgs['platformSpecifics']['channelId'],
          'quick_notes_notification_channel_v3');

      // 3. Disable reminder
      final disableResult = await provider.updateTask(
        provider.tasks.single.copyWith(
          reminderEnabled: false,
          reminderMode: ReminderMode.off,
          clearReminderTime: true,
        ),
      );
      expect(disableResult.status, ReminderScheduleStatus.notRequired);
      expect(scheduledAlarms.containsKey(created.notificationId), isFalse);
      expect(provider.tasks.single.status, TaskStatus.waiting);
      expect(provider.tasks.single.reminderEnabled, isFalse);

      persisted = await repository.getTasks();
      expect(persisted.single.status, TaskStatus.waiting);

      // 4. Re-enable reminder
      final reenableResult = await provider.updateTask(
        provider.tasks.single.copyWith(
          reminderEnabled: true,
          reminderMode: ReminderMode.alarm,
          reminderTime: future2,
          status: TaskStatus.scheduled,
        ),
      );
      expect(reenableResult.status, ReminderScheduleStatus.scheduled);
      expect(scheduledAlarms.containsKey(created.notificationId), isTrue);
      expect(provider.tasks.single.status, TaskStatus.scheduled);

      // 5. Complete task -> cancels alarm & persists completed
      await provider.toggleTaskCompletion(created.id);
      expect(scheduledAlarms.containsKey(created.notificationId), isFalse);
      expect(provider.tasks.single.completed, isTrue);
      expect(provider.tasks.single.status, TaskStatus.completed);

      persisted = await repository.getTasks();
      expect(persisted.single.status, TaskStatus.completed);

      // 6. Delete task -> removes from SQLite and ensures alarm cancelled
      await provider.deleteTask(created.id);
      expect(provider.tasks, isEmpty);
      expect(await repository.getTasks(), isEmpty);
      expect(scheduledAlarms.containsKey(created.notificationId), isFalse);
    });

    test(
        'past reminder time does not schedule OS alarm and preserves task with TaskStatus.waiting',
        () async {
      final pastTime =
          DateTime.now().toUtc().subtract(const Duration(minutes: 30));

      final result = await provider.addTask(
        title: 'Past Reminder Task',
        dueDate: DateTime.now().toUtc().add(const Duration(hours: 2)),
        priority: 'Medium',
        reminderTime: pastTime,
        reminderEnabled: true,
        reminderMode: ReminderMode.notification,
      );

      expect(result.status, ReminderScheduleStatus.pastReminderTime);
      expect(result.isScheduled, isFalse);
      expect(
        notificationCalls.where((c) => c.method == 'zonedSchedule'),
        isEmpty,
      );
      expect(provider.tasks.single.status, TaskStatus.waiting);

      final persisted = await repository.getTasks();
      expect(persisted.single.status, TaskStatus.waiting);
    });

    test(
        'scheduling failure (exact alarm denied or zonedSchedule throw) preserves task in SQLite with TaskStatus.waiting',
        () async {
      // Case A: Exact alarm permission denied at preflight
      exactAlarmsAllowed = false;
      final futureTime1 = DateTime.now().toUtc().add(const Duration(hours: 5));

      final deniedResult = await provider.addTask(
        title: 'Denied Exact Alarm Task',
        dueDate: futureTime1,
        priority: 'High',
        reminderTime: futureTime1,
        reminderEnabled: true,
        reminderMode: ReminderMode.alarm,
      );

      expect(deniedResult.status,
          ReminderScheduleStatus.exactAlarmPermissionDenied);
      expect(deniedResult.isScheduled, isFalse);

      final deniedTask = provider.tasks.firstWhere(
        (t) => t.title == 'Denied Exact Alarm Task',
      );
      expect(deniedTask.status, TaskStatus.waiting);
      expect(scheduledAlarms.containsKey(deniedTask.notificationId), isFalse);

      // Case B: Preflight true, but zonedSchedule throws PlatformException
      exactAlarmsAllowed = true;
      zonedScheduleFailure = (_) => PlatformException(
            code: 'exact_alarms_not_permitted',
            message: 'OS denied exact alarm',
          );
      final futureTime2 = DateTime.now().toUtc().add(const Duration(hours: 6));

      final throwResult = await provider.addTask(
        title: 'Platform Throw Task',
        dueDate: futureTime2,
        priority: 'High',
        reminderTime: futureTime2,
        reminderEnabled: true,
        reminderMode: ReminderMode.alarm,
      );

      expect(
          throwResult.status, ReminderScheduleStatus.exactAlarmPermissionDenied);
      expect(throwResult.isScheduled, isFalse);

      final thrownTask = provider.tasks.firstWhere(
        (t) => t.title == 'Platform Throw Task',
      );
      expect(thrownTask.status, TaskStatus.waiting);

      final persisted = await repository.getTasks();
      expect(persisted.length, 2);
      expect(
        persisted.every((t) => t.status == TaskStatus.waiting),
        isTrue,
      );
    });

    test(
        'returning from Settings (AppLifecycleState.resumed) rechecks permissions, reconciles pending future tasks, and promotes waiting -> scheduled',
        () async {
      // 1. Start with exact alarms denied & notifications disabled
      exactAlarmsAllowed = false;
      notificationsEnabled = false;
      await provider.checkReminderPermissions();
      expect(provider.lastPermissionStatus?.exactAlarmsAllowed, isFalse);
      expect(provider.lastPermissionStatus?.notificationsEnabled, isFalse);

      final futureTime = DateTime.now().toUtc().add(const Duration(hours: 3));
      final addResult = await provider.addTask(
        title: 'Pending Permission Task',
        dueDate: futureTime,
        priority: 'High',
        reminderTime: futureTime,
        reminderEnabled: true,
        reminderMode: ReminderMode.alarm,
      );
      expect(addResult.status,
          ReminderScheduleStatus.exactAlarmPermissionDenied);
      final pendingTask = provider.tasks.single;
      expect(pendingTask.status, TaskStatus.waiting);
      expect(scheduledAlarms, isEmpty);

      // 2. Simulate user granting permissions in Android Settings and returning to app
      exactAlarmsAllowed = true;
      notificationsEnabled = true;

      final resumeDone1 = Completer<void>();
      void onResume1() {
        if (!resumeDone1.isCompleted &&
            provider.lastPermissionStatus?.exactAlarmsAllowed == true &&
            provider.tasks.single.status == TaskStatus.scheduled) {
          resumeDone1.complete();
        }
      }

      provider.addListener(onResume1);
      provider.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await resumeDone1.future.timeout(const Duration(seconds: 5));
      provider.removeListener(onResume1);

      expect(provider.lastPermissionStatus?.exactAlarmsAllowed, isTrue);
      expect(provider.lastPermissionStatus?.notificationsEnabled, isTrue);
      expect(provider.lastPermissionStatus?.canDeliverExactReminders, isTrue);

      // Task must now have its OS alarm scheduled and be promoted waiting -> scheduled
      expect(scheduledAlarms.containsKey(pendingTask.notificationId), isTrue);
      expect(provider.tasks.single.status, TaskStatus.scheduled);

      final persisted = await repository.getTasks();
      expect(persisted.single.status, TaskStatus.scheduled);

      // 3. Simulate revoking exact alarm permission and resuming -> stale alarm cancelled and scheduled -> waiting
      exactAlarmsAllowed = false;
      final resumeDone2 = Completer<void>();
      void onResume2() {
        if (!resumeDone2.isCompleted &&
            provider.lastPermissionStatus?.exactAlarmsAllowed == false &&
            provider.tasks.single.status == TaskStatus.waiting) {
          resumeDone2.complete();
        }
      }

      provider.addListener(onResume2);
      provider.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await resumeDone2.future.timeout(const Duration(seconds: 5));
      provider.removeListener(onResume2);

      expect(provider.lastPermissionStatus?.exactAlarmsAllowed, isFalse);
      expect(scheduledAlarms.containsKey(pendingTask.notificationId), isFalse);
      expect(provider.tasks.single.status, TaskStatus.waiting);

      final persistedAfterRevoke = await repository.getTasks();
      expect(persistedAfterRevoke.single.status, TaskStatus.waiting);
    });
  });
}
