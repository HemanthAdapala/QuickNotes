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
/// `flutter_local_notifications-22.0.1`, plus Android O+ channel immutability
/// and alarm-fire channel resurrection.
///
/// Mock boundaries vs real Android behaviour:
/// - Store 1 (`alarmManagerTriggers`) models OS `AlarmManager` `PendingIntent`s;
///   cleared on `simulateForceStop()` and `simulateReboot()`.
/// - Store 2 (`scheduledNotificationsCache` / `persistedNotificationsCacheDisk`)
///   models `SharedPreferences("scheduled_notifications")`, supporting `.apply()`
///   lag simulation, and is the ONLY store read by `pendingNotificationRequests()`
///   and `simulateBootReceiver()`.
/// - `osChannels` models Android O+ `NotificationManager` channel immutability by
///   ignoring attribute overwrites when `createNotificationChannel` targets an
///   already-existing channel ID.
/// - `simulateAlarmFire(id)` models `ScheduledNotificationReceiver ->
///   createNotification -> canCreateNotificationChannel -> setupNotificationChannel`
///   to prove whether a leftover `v3` `PendingIntent` would resurrect the `v3`
///   channel if not replaced in-place.
/// - Dart mocks cannot execute real Android JVM/OS code (`AlarmManager`,
///   `BootReceiver`, Doze, OEM battery killers, or real `SharedPreferences` IPC).
class MockAndroidNotificationHarness {
  final Map<String, Map<String, dynamic>> osChannels = {};

  /// Store 1: Actual OS AlarmManager PendingIntents + trigger metadata.
  final Map<int, Map<String, dynamic>> alarmManagerTriggers = {};

  /// Store 2 (in-memory view): SharedPreferences("scheduled_notifications").
  final Map<int, Map<String, dynamic>> scheduledNotificationsCache = {};

  /// Store 2 (disk backing): supports `.apply()` lag simulation.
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
    String title = 'Legacy Reminder',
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

  void simulateForceStop() {
    alarmManagerTriggers.clear();
  }

  void simulateReboot() {
    alarmManagerTriggers.clear();
    activeNotifications.clear();
  }

  void simulateBootReceiver() {
    for (final entry in persistedNotificationsCacheDisk.entries) {
      alarmManagerTriggers[entry.key] = Map<String, dynamic>.from(entry.value);
    }
  }

  void simulateRebootWithBootReceiver() {
    simulateReboot();
    simulateBootReceiver();
  }

  /// Simulates `ScheduledNotificationReceiver` -> `createNotification` ->
  /// `canCreateNotificationChannel` -> `setupNotificationChannel` when an
  /// armed OS `AlarmManager` trigger fires.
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
    // `setupNotificationChannel` creates the channel if missing (which is how
    // a stale v3 PendingIntent resurrects a deleted v3 channel!).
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
        // Android O+ ignores channel attribute mutations once created.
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
        // Faithfully reads ONLY Store 2 (scheduled_notifications SharedPreferences).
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

  const String defaultUserId = 'usr_v4_migration_test';

  late Directory tempDbDir;
  late MockAndroidNotificationHarness harness;

  TaskItem buildTask({
    required String id,
    required int notificationId,
    String userId = defaultUserId,
    String title = 'Migration Test Task',
    String description = 'Migration description',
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
    expect(alarm['sound'], 'content://settings/system/alarm_alert');
    expect(alarm['soundSource'], 1);
    final rawActions = alarm['actions'] as List<dynamic>?;
    expect(rawActions, isNotNull);
    expect(rawActions!.length, 3);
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
    tempDbDir = Directory.systemTemp.createTempSync('quicknotes_v4_mig_');
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    AndroidFlutterLocalNotificationsPlugin.registerWith();

    SharedPreferences.setMockInitialValues({});
    await resetAllToColdState();
    harness = MockAndroidNotificationHarness();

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

  group('Clean v4 Alarm Channel Migration & Replacement', () {
    test(
        'Scenario 1 — Fresh installation creates v4 alarm & v3 notification channels, enforces O+ channel immutability, never deletes v3 when absent, zero permission prompts',
        () async {
      final engine = createEngine();
      await engine.initialize();

      final v4 = harness.osChannels[AndroidReminderScheduler.channelId];
      expect(v4, isNotNull);
      expect(v4!['audioAttributesUsage'], 4);
      expect(v4['importance'], 5);
      expect(v4['sound'], 'content://settings/system/alarm_alert');
      expect(v4['soundSource'], 1);
      expect(v4['enableVibration'], isTrue);

      // Android O+ ignores attribute mutations on an already-created channel ID.
      final androidPlugin = FlutterLocalNotificationsPlugin()
          .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>();
      await androidPlugin!.createNotificationChannel(
        const AndroidNotificationChannel(
          AndroidReminderScheduler.channelId,
          'Attempted Downgrade',
          importance: Importance.low,
          audioAttributesUsage: AudioAttributesUsage.notification,
        ),
      );
      expect(
        harness.osChannels[AndroidReminderScheduler.channelId]!['importance'],
        5,
      );
      expect(
        harness.osChannels[AndroidReminderScheduler.channelId]![
            'audioAttributesUsage'],
        4,
      );

      final notif =
          harness.osChannels[AndroidReminderScheduler.notificationChannelIdV3];
      expect(notif, isNotNull);
      expect(notif!['audioAttributesUsage'], 5);
      expect(notif['importance'], 4);

      final deletedChannels = harness.methodCalls
          .where((c) => c.method == 'deleteNotificationChannel')
          .map((c) => c.arguments as String)
          .toList();
      expect(
        deletedChannels,
        isNot(contains(AndroidReminderScheduler.legacyAlarmChannelIdV3)),
      );
      expect(
        deletedChannels,
        isNot(contains(AndroidReminderScheduler.channelId)),
      );

      expectZeroPermissionPrompts(harness.methodCalls);
      await engine.dispose();
    });

    test(
        'Scenario 2 — Existing v3 installation replaces active alarms in-place onto v4 with ZERO pre-cancel on active IDs, cancels inactive & orphaned tasks, spares NotesProvider entry, deletes v3, and never resurrects v3 on alarm fire',
        () async {
      // Control proof: an unreplaced v3 PendingIntent firing after v3 deletion
      // DOES resurrect v3 via setupNotificationChannel.
      harness.seedScheduledAlarm(
        id: 7777,
        channelId: AndroidReminderScheduler.legacyAlarmChannelIdV3,
        scheduledTimeUtc: DateTime.now().toUtc().add(const Duration(minutes: 5)),
        title: 'Unreplaced v3 Control',
      );
      expect(
        harness.osChannels
            .containsKey(AndroidReminderScheduler.legacyAlarmChannelIdV3),
        isFalse,
      );
      expect(harness.simulateAlarmFire(7777), isTrue);
      expect(
        harness.osChannels
            .containsKey(AndroidReminderScheduler.legacyAlarmChannelIdV3),
        isTrue,
      );
      harness.osChannels.clear();
      harness.activeNotifications.clear();

      final baseNow = DateTime.now().toUtc();
      harness.seedLegacyV3Channel();
      harness.seedNotificationChannelV3();

      final t1 = buildTask(
        id: 'task-active-1',
        notificationId: 101,
        title: 'Morning Alarm',
        reminderTime: baseNow.add(const Duration(hours: 1)),
      );
      final t2 = buildTask(
        id: 'task-active-2',
        notificationId: 102,
        title: 'Evening Alarm',
        reminderTime: baseNow.add(const Duration(hours: 4)),
      );
      final t3 = buildTask(
        id: 'task-completed-3',
        notificationId: 103,
        title: 'Completed Alarm',
        status: TaskStatus.completed,
        completedAt: baseNow.subtract(const Duration(minutes: 30)),
        reminderTime: baseNow.add(const Duration(hours: 2)),
      );
      final t4 = buildTask(
        id: 'task-archived-4',
        notificationId: 104,
        title: 'Archived Alarm',
        status: TaskStatus.archived,
        reminderTime: baseNow.add(const Duration(hours: 3)),
      );

      await seedTasksInSqlite([t1, t2, t3, t4]);

      for (final t in [t1, t2, t3, t4]) {
        harness.seedScheduledAlarm(
          id: t.notificationId,
          channelId: AndroidReminderScheduler.legacyAlarmChannelIdV3,
          scheduledTimeUtc: t.reminderTime!,
          title: t.title,
          payload: NotificationPayload(
            taskId: t.id,
            action: NotificationAction.open,
          ).jsonEncodePayload(),
        );
      }

      // Orphaned v3 task PendingNotificationRequest (absent from SQLite)
      harness.seedScheduledAlarm(
        id: 999,
        channelId: AndroidReminderScheduler.legacyAlarmChannelIdV3,
        scheduledTimeUtc: baseNow.add(const Duration(hours: 5)),
        title: 'Orphan Task',
        payload: const NotificationPayload(
          taskId: 'orphan-task-999',
          action: NotificationAction.open,
        ).jsonEncodePayload(),
      );

      // Unrelated NotesProvider note reminder (non-JSON string payload)
      harness.seedScheduledAlarm(
        id: 888,
        channelId: AndroidReminderScheduler.notificationChannelIdV3,
        scheduledTimeUtc: baseNow.add(const Duration(hours: 6)),
        title: 'Note Reminder',
        payload: 'note-abc',
      );

      final engine = createEngine(clock: TestClock(baseNow));
      await engine.initialize();

      // Clean v4 ordering:
      // create(v4) < zonedSchedule(101 on v4) < verification pendingNotificationRequests < delete(v3)
      // AND ZERO pre-cancel on active IDs 101 & 102!
      final createV4Idx = harness.methodCalls.indexWhere(
        (c) =>
            c.method == 'createNotificationChannel' &&
            (c.arguments as Map)['id'] == AndroidReminderScheduler.channelId,
      );
      final schedule101Idx = harness.methodCalls.indexWhere(
        (c) =>
            c.method == 'zonedSchedule' &&
            ((c.arguments as Map)['id'] == 101) &&
            ((c.arguments as Map)['platformSpecifics'] as Map)['channelId'] ==
                AndroidReminderScheduler.channelId,
      );
      final deleteV3Idx = harness.methodCalls.indexWhere(
        (c) =>
            c.method == 'deleteNotificationChannel' &&
            c.arguments == AndroidReminderScheduler.legacyAlarmChannelIdV3,
      );
      final verifyPendingIdx = harness.methodCalls.indexWhere(
        (c) => c.method == 'pendingNotificationRequests',
        schedule101Idx + 1,
      );

      expect(createV4Idx, greaterThanOrEqualTo(0));
      expect(schedule101Idx, greaterThan(createV4Idx));
      expect(verifyPendingIdx, greaterThan(schedule101Idx));
      expect(deleteV3Idx, greaterThan(verifyPendingIdx));

      // ZERO cancel calls on active IDs 101, 102, or unrelated note 888
      final cancelledIds = cancelIdsFor(harness.methodCalls);
      expect(cancelledIds, isNot(contains(101)));
      expect(cancelledIds, isNot(contains(102)));
      expect(cancelledIds, isNot(contains(888)));

      // Active alarms moved in-place to v4 in BOTH stores
      for (final id in [101, 102]) {
        expect(harness.alarmManagerTriggers.containsKey(id), isTrue);
        expect(harness.scheduledNotificationsCache.containsKey(id), isTrue);
        expectV4AlarmShape(harness.alarmManagerTriggers[id]!);
      }

      // Inactive & orphaned tasks cancelled from BOTH stores
      for (final id in [103, 104, 999]) {
        expect(harness.alarmManagerTriggers.containsKey(id), isFalse);
        expect(harness.scheduledNotificationsCache.containsKey(id), isFalse);
      }

      // Unrelated note reminder preserved untouched
      expect(harness.alarmManagerTriggers.containsKey(888), isTrue);
      expect(harness.alarmManagerTriggers[888]!['payload'], 'note-abc');

      // Channels state
      expect(
        harness.osChannels.containsKey(AndroidReminderScheduler.channelId),
        isTrue,
      );
      expect(
        harness.osChannels
            .containsKey(AndroidReminderScheduler.notificationChannelIdV3),
        isTrue,
      );
      expect(
        harness.osChannels
            .containsKey(AndroidReminderScheduler.legacyAlarmChannelIdV3),
        isFalse,
      );

      // Firing replaced v4 alarm posts on v4 and NEVER resurrects v3!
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

      expectZeroPermissionPrompts(harness.methodCalls);
      await engine.dispose();
    });

    test(
        'Scenario 3 — Existing snoozed reminder (TaskStatus.waiting) preserves exact millisecond timestamp with zero +15m drift, updates in-place onto v4 without pre-cancel, promotes to scheduled, and deletes v3',
        () async {
      final baseNow = DateTime.now().toUtc();
      final exactSnoozedUtc =
          baseNow.add(const Duration(minutes: 15, milliseconds: 432));

      harness.seedLegacyV3Channel();
      harness.seedNotificationChannelV3();

      final snoozedTask = buildTask(
        id: 'task-snoozed-1',
        notificationId: 201,
        title: 'Snoozed Alarm',
        status: TaskStatus.waiting,
        reminderTime: exactSnoozedUtc,
      );
      await seedTasksInSqlite([snoozedTask]);
      harness.seedScheduledAlarm(
        id: 201,
        channelId: AndroidReminderScheduler.legacyAlarmChannelIdV3,
        scheduledTimeUtc: exactSnoozedUtc,
        title: snoozedTask.title,
        payload: NotificationPayload(
          taskId: snoozedTask.id,
          action: NotificationAction.open,
        ).jsonEncodePayload(),
      );

      final engine = createEngine(clock: TestClock(baseNow));
      await engine.initialize();

      expect(cancelIdsFor(harness.methodCalls), isNot(contains(201)));
      final zonedFor201 = harness.methodCalls
          .where(
            (c) =>
                c.method == 'zonedSchedule' &&
                (c.arguments as Map)['id'] == 201,
          )
          .toList();
      expect(zonedFor201.length, 1);

      final migratedAlarm = harness.alarmManagerTriggers[201];
      expect(migratedAlarm, isNotNull);
      expectV4AlarmShape(migratedAlarm!);

      final scheduledIso = migratedAlarm['scheduledDateTimeISO8601'] as String;
      expect(
        DateTime.parse(scheduledIso).toUtc().millisecondsSinceEpoch,
        exactSnoozedUtc.millisecondsSinceEpoch,
      );
      expect(
        DateTime.parse(scheduledIso).toUtc().toIso8601String(),
        exactSnoozedUtc.toIso8601String(),
      );

      final persisted = await readTaskFromSqlite(snoozedTask.id);
      expect(persisted, isNotNull);
      expect(persisted!.status, TaskStatus.scheduled);
      expect(
        persisted.reminderTime!.toUtc().millisecondsSinceEpoch,
        exactSnoozedUtc.millisecondsSinceEpoch,
      );

      expect(
        harness.osChannels
            .containsKey(AndroidReminderScheduler.legacyAlarmChannelIdV3),
        isFalse,
      );

      await engine.dispose();
    });

    test(
        'Scenario 4 — Recurring tasks (Daily interval:1, Custom interval:2 horizons) replace onto v4 cleanly without pre-cancel and ReminderMode.notification stays on notification_v3',
        () async {
      final baseNow = DateTime.now().toUtc();
      final dailyTime = baseNow.add(const Duration(hours: 2));
      final customTime = baseNow.add(const Duration(hours: 3));
      final notifTime = baseNow.add(const Duration(hours: 4));

      harness.seedLegacyV3Channel();
      harness.seedNotificationChannelV3();

      final dailyTask = buildTask(
        id: 'task-rec-daily',
        notificationId: 301,
        title: 'Daily Alarm',
        reminderMode: ReminderMode.alarm,
        reminderTime: dailyTime,
        isRecurring: true,
        recurrence: const RecurrenceRule(
          type: RecurrenceType.daily,
          interval: 1,
        ),
        recurringSeriesId: 'series-daily-1',
      );

      final customIntervalTask = buildTask(
        id: 'task-rec-custom-2',
        notificationId: 302,
        title: 'Every 2 Days Alarm',
        reminderMode: ReminderMode.alarm,
        reminderTime: customTime,
        isRecurring: true,
        recurrence: const RecurrenceRule(
          type: RecurrenceType.daily,
          interval: 2,
        ),
        recurringSeriesId: 'series-custom-2',
      );

      final notifTask = buildTask(
        id: 'task-notif-only',
        notificationId: 303,
        title: 'Standard Notification',
        reminderMode: ReminderMode.notification,
        reminderTime: notifTime,
      );

      await seedTasksInSqlite([dailyTask, customIntervalTask, notifTask]);

      harness.seedScheduledAlarm(
        id: 301,
        channelId: AndroidReminderScheduler.legacyAlarmChannelIdV3,
        scheduledTimeUtc: dailyTime,
        matchDateTimeComponents: DateTimeComponents.time.index,
      );
      for (final id in NotificationIdManager.getAllAssociatedIds(302)) {
        harness.seedScheduledAlarm(
          id: id,
          channelId: AndroidReminderScheduler.legacyAlarmChannelIdV3,
          scheduledTimeUtc: customTime,
        );
      }
      harness.seedScheduledAlarm(
        id: 303,
        channelId: AndroidReminderScheduler.notificationChannelIdV3,
        scheduledTimeUtc: notifTime,
      );

      final engine = createEngine(clock: TestClock(baseNow));
      await engine.initialize();

      final cancelled = cancelIdsFor(harness.methodCalls);
      expect(cancelled, isNot(contains(301)));
      expect(cancelled, isNot(contains(302)));
      expect(cancelled, isNot(contains(303)));

      // Daily interval:1 preserves exact next occurrence & DateTimeComponents.time
      final dailyAlarm = harness.alarmManagerTriggers[301];
      expect(dailyAlarm, isNotNull);
      expectV4AlarmShape(dailyAlarm!);
      expect(
        dailyAlarm['matchDateTimeComponents'],
        DateTimeComponents.time.index,
      );
      expect(
        DateTime.parse(dailyAlarm['scheduledDateTimeISO8601'] as String)
            .toUtc()
            .millisecondsSinceEpoch,
        dailyTime.millisecondsSinceEpoch,
      );

      // Custom interval:2 replaces primary + 2 horizon IDs onto v4
      final h1 = NotificationIdManager.getHorizonId(302, 1);
      final h2 = NotificationIdManager.getHorizonId(302, 2);
      expect(h1, 700000302);
      expect(h2, 1400000302);

      for (final id in [302, h1, h2]) {
        expect(harness.alarmManagerTriggers.containsKey(id), isTrue);
        expectV4AlarmShape(harness.alarmManagerTriggers[id]!);
      }

      expect(
        DateTime.parse(
                harness.alarmManagerTriggers[302]!['scheduledDateTimeISO8601']
                    as String)
            .toUtc()
            .millisecondsSinceEpoch,
        customTime.millisecondsSinceEpoch,
      );
      expect(
        DateTime.parse(
                harness.alarmManagerTriggers[h1]!['scheduledDateTimeISO8601']
                    as String)
            .toUtc()
            .millisecondsSinceEpoch,
        customTime.add(const Duration(days: 2)).millisecondsSinceEpoch,
      );
      expect(
        DateTime.parse(
                harness.alarmManagerTriggers[h2]!['scheduledDateTimeISO8601']
                    as String)
            .toUtc()
            .millisecondsSinceEpoch,
        customTime.add(const Duration(days: 4)).millisecondsSinceEpoch,
      );

      // SQLite reminderTime not advanced
      final persistedCustom = await readTaskFromSqlite(customIntervalTask.id);
      expect(
        persistedCustom!.reminderTime!.toUtc().millisecondsSinceEpoch,
        customTime.millisecondsSinceEpoch,
      );

      // ReminderMode.notification stays on notification_v3 (audioAttributesUsage == 5)
      final notifAlarm = harness.alarmManagerTriggers[303];
      expect(notifAlarm, isNotNull);
      expect(
        notifAlarm!['channelId'],
        AndroidReminderScheduler.notificationChannelIdV3,
      );
      expect(notifAlarm['audioAttributesUsage'], 5);

      await engine.dispose();
    });

    group('Scenario 5 — Interrupted replacement & crash/restart recovery', () {
      test(
          '5a: Failure creating v4 channel keeps v3 & existing alarms intact and recovers cleanly on cold restart',
          () async {
        final baseNow = DateTime.now().toUtc();
        harness.seedLegacyV3Channel();
        harness.seedNotificationChannelV3();

        final task = buildTask(
          id: 'task-5a',
          notificationId: 401,
          reminderTime: baseNow.add(const Duration(hours: 2)),
        );
        await seedTasksInSqlite([task]);
        harness.seedScheduledAlarm(
          id: 401,
          channelId: AndroidReminderScheduler.legacyAlarmChannelIdV3,
          scheduledTimeUtc: task.reminderTime!,
        );

        harness.onCreateChannel = (args) {
          if (args['id'] == AndroidReminderScheduler.channelId) {
            throw PlatformException(
              code: 'channel_create_failed',
              message: 'Simulated OS error creating v4 channel',
            );
          }
        };

        final engine1 = createEngine(clock: TestClock(baseNow));
        await engine1.initialize();

        expect(
          harness.osChannels
              .containsKey(AndroidReminderScheduler.legacyAlarmChannelIdV3),
          isTrue,
        );
        expect(
          harness.osChannels.containsKey(AndroidReminderScheduler.channelId),
          isFalse,
        );
        expect(harness.alarmManagerTriggers.containsKey(401), isTrue);
        expect(
          harness.alarmManagerTriggers[401]!['channelId'],
          AndroidReminderScheduler.legacyAlarmChannelIdV3,
        );
        await engine1.dispose();

        // Clear fault and cold-restart
        harness.onCreateChannel = null;
        await resetAllToColdState();
        await initOfflineSession();

        final engine2 = createEngine(clock: TestClock(baseNow));
        await engine2.initialize();

        expect(harness.alarmManagerTriggers.containsKey(401), isTrue);
        expectV4AlarmShape(harness.alarmManagerTriggers[401]!);
        expect(
          harness.osChannels
              .containsKey(AndroidReminderScheduler.legacyAlarmChannelIdV3),
          isFalse,
        );
        await engine2.dispose();
      });

      test(
          '5b: Transient zonedSchedule failure on active alarm preserves existing OS trigger, downgrades status to waiting, keeps v3 intact, and recovers cleanly',
          () async {
        final baseNow = DateTime.now().toUtc();
        harness.seedLegacyV3Channel();
        harness.seedNotificationChannelV3();

        final task = buildTask(
          id: 'task-5b',
          notificationId: 402,
          status: TaskStatus.scheduled,
          reminderTime: baseNow.add(const Duration(hours: 2)),
        );
        await seedTasksInSqlite([task]);
        harness.seedScheduledAlarm(
          id: 402,
          channelId: AndroidReminderScheduler.legacyAlarmChannelIdV3,
          scheduledTimeUtc: task.reminderTime!,
        );

        harness.onZonedSchedule = (args) {
          if (args['id'] == 402) {
            throw PlatformException(
              code: 'alarm_service_error',
              message: 'Simulated OS error scheduling v4 alarm',
            );
          }
        };

        final engine1 = createEngine(clock: TestClock(baseNow));
        await engine1.initialize();

        // Zero destructive cancel calls; existing trigger preserved; v3 kept; status truthful.
        expect(cancelIdsFor(harness.methodCalls), isNot(contains(402)));
        expect(harness.alarmManagerTriggers.containsKey(402), isTrue);
        expect(
          harness.alarmManagerTriggers[402]!['channelId'],
          AndroidReminderScheduler.legacyAlarmChannelIdV3,
        );
        expect(
          harness.osChannels
              .containsKey(AndroidReminderScheduler.legacyAlarmChannelIdV3),
          isTrue,
        );
        expect((await readTaskFromSqlite(task.id))!.status, TaskStatus.waiting);
        await engine1.dispose();

        // Clear fault and cold-restart
        harness.onZonedSchedule = null;
        await resetAllToColdState();
        await initOfflineSession();

        final engine2 = createEngine(clock: TestClock(baseNow));
        await engine2.initialize();

        expect(harness.alarmManagerTriggers.containsKey(402), isTrue);
        expectV4AlarmShape(harness.alarmManagerTriggers[402]!);
        expect(
          harness.osChannels
              .containsKey(AndroidReminderScheduler.legacyAlarmChannelIdV3),
          isFalse,
        );
        expect((await readTaskFromSqlite(task.id))!.status, TaskStatus.scheduled);
        await engine2.dispose();
      });

      test(
          '5c: Partial failure mid-reconcile (2nd of 3 tasks fails zonedSchedule) keeps v3, preserves 502 existing trigger, and recovers all 3 on cold restart without duplicates',
          () async {
        final baseNow = DateTime.now().toUtc();
        harness.seedLegacyV3Channel();
        harness.seedNotificationChannelV3();

        final tasks = [
          buildTask(
            id: 'task-5c-1',
            notificationId: 501,
            reminderTime: baseNow.add(const Duration(hours: 1)),
          ),
          buildTask(
            id: 'task-5c-2',
            notificationId: 502,
            reminderTime: baseNow.add(const Duration(hours: 2)),
          ),
          buildTask(
            id: 'task-5c-3',
            notificationId: 503,
            reminderTime: baseNow.add(const Duration(hours: 3)),
          ),
        ];
        await seedTasksInSqlite(tasks);
        for (final t in tasks) {
          harness.seedScheduledAlarm(
            id: t.notificationId,
            channelId: AndroidReminderScheduler.legacyAlarmChannelIdV3,
            scheduledTimeUtc: t.reminderTime!,
          );
        }

        harness.onZonedSchedule = (args) {
          if (args['id'] == 502) {
            throw PlatformException(
              code: 'schedule_failed',
              message: 'Simulated mid-reconcile zonedSchedule failure',
            );
          }
        };

        final engine1 = createEngine(clock: TestClock(baseNow));
        await engine1.initialize();

        expect(
          harness.osChannels
              .containsKey(AndroidReminderScheduler.legacyAlarmChannelIdV3),
          isTrue,
        );
        expect(harness.alarmManagerTriggers.containsKey(502), isTrue);
        expect(
          (await readTaskFromSqlite('task-5c-2'))!.status,
          TaskStatus.waiting,
        );
        await engine1.dispose();

        // Clear fault and cold-restart
        harness.onZonedSchedule = null;
        harness.methodCalls.clear();
        await resetAllToColdState();
        await initOfflineSession();

        final engine2 = createEngine(clock: TestClock(baseNow));
        await engine2.initialize();

        for (final id in [501, 502, 503]) {
          expect(harness.alarmManagerTriggers.containsKey(id), isTrue);
          expectV4AlarmShape(harness.alarmManagerTriggers[id]!);
          final scheduleCalls = harness.methodCalls
              .where((c) =>
                  c.method == 'zonedSchedule' &&
                  (c.arguments as Map)['id'] == id)
              .length;
          expect(scheduleCalls, 1);
        }
        expect(
          (await readTaskFromSqlite('task-5c-2'))!.status,
          TaskStatus.scheduled,
        );
        expect(
          harness.osChannels
              .containsKey(AndroidReminderScheduler.legacyAlarmChannelIdV3),
          isFalse,
        );
        await engine2.dispose();
      });

      test(
          '5d: Failure deleting v3 channel keeps alarms on v4 and v3 intact, then deletes v3 cleanly on restart without duplicating alarms',
          () async {
        final baseNow = DateTime.now().toUtc();
        harness.seedLegacyV3Channel();
        harness.seedNotificationChannelV3();

        final task = buildTask(
          id: 'task-5d',
          notificationId: 601,
          reminderTime: baseNow.add(const Duration(hours: 2)),
        );
        await seedTasksInSqlite([task]);
        harness.seedScheduledAlarm(
          id: 601,
          channelId: AndroidReminderScheduler.legacyAlarmChannelIdV3,
          scheduledTimeUtc: task.reminderTime!,
        );

        harness.onDeleteChannel = (channelId) {
          if (channelId == AndroidReminderScheduler.legacyAlarmChannelIdV3) {
            throw PlatformException(
              code: 'delete_channel_failed',
              message: 'Simulated OS error deleting v3 channel',
            );
          }
        };

        final engine1 = createEngine(clock: TestClock(baseNow));
        await engine1.initialize();

        expect(harness.alarmManagerTriggers.containsKey(601), isTrue);
        expectV4AlarmShape(harness.alarmManagerTriggers[601]!);
        expect(
          harness.osChannels
              .containsKey(AndroidReminderScheduler.legacyAlarmChannelIdV3),
          isTrue,
        );
        await engine1.dispose();

        // Clear fault and cold-restart
        harness.onDeleteChannel = null;
        harness.methodCalls.clear();
        await resetAllToColdState();
        await initOfflineSession();

        final engine2 = createEngine(clock: TestClock(baseNow));
        await engine2.initialize();

        expect(harness.alarmManagerTriggers.containsKey(601), isTrue);
        expectV4AlarmShape(harness.alarmManagerTriggers[601]!);
        expect(
          harness.methodCalls
              .where((c) =>
                  c.method == 'zonedSchedule' &&
                  (c.arguments as Map)['id'] == 601)
              .length,
          1,
        );
        expect(
          harness.osChannels
              .containsKey(AndroidReminderScheduler.legacyAlarmChannelIdV3),
          isFalse,
        );
        await engine2.dispose();
      });

      test(
          '5e: Crash after v3 deleted restores missing alarm onto v4 cleanly without calling deleteNotificationChannel(v3)',
          () async {
        final baseNow = DateTime.now().toUtc();
        harness.seedAlarmChannelV4();
        harness.seedNotificationChannelV3();

        final taskMissing = buildTask(
          id: 'task-5e-missing',
          notificationId: 701,
          reminderTime: baseNow.add(const Duration(hours: 2)),
        );
        final taskPresent = buildTask(
          id: 'task-5e-present',
          notificationId: 702,
          reminderTime: baseNow.add(const Duration(hours: 3)),
        );
        await seedTasksInSqlite([taskMissing, taskPresent]);
        harness.seedScheduledAlarm(
          id: 702,
          channelId: AndroidReminderScheduler.channelId,
          scheduledTimeUtc: taskPresent.reminderTime!,
        );

        final engine = createEngine(clock: TestClock(baseNow));
        await engine.initialize();

        expect(harness.alarmManagerTriggers.containsKey(701), isTrue);
        expectV4AlarmShape(harness.alarmManagerTriggers[701]!);
        expect(harness.alarmManagerTriggers.containsKey(702), isTrue);
        expectV4AlarmShape(harness.alarmManagerTriggers[702]!);

        expect(
          harness.methodCalls.where(
            (c) =>
                c.method == 'deleteNotificationChannel' &&
                c.arguments == AndroidReminderScheduler.legacyAlarmChannelIdV3,
          ),
          isEmpty,
        );

        await engine.dispose();
      });

      test(
          '5f: Live v3 notification active in shade defers v3 deletion until cleared, then completes on reloadFromRepository()',
          () async {
        final baseNow = DateTime.now().toUtc();
        harness.seedLegacyV3Channel();
        harness.seedNotificationChannelV3();
        harness.activeNotifications.add({
          'id': 501,
          'channelId': AndroidReminderScheduler.legacyAlarmChannelIdV3,
          'title': 'Active Ringing Alarm',
          'body': 'Tap Done or Snooze',
        });

        final task = buildTask(
          id: 'task-5f',
          notificationId: 705,
          reminderTime: baseNow.add(const Duration(hours: 2)),
        );
        await seedTasksInSqlite([task]);
        harness.seedScheduledAlarm(
          id: 705,
          channelId: AndroidReminderScheduler.legacyAlarmChannelIdV3,
          scheduledTimeUtc: task.reminderTime!,
        );

        final engine = createEngine(clock: TestClock(baseNow));
        await engine.initialize();

        // Future alarm moved to v4, but v3 deletion deferred due to live shade notification
        expect(harness.alarmManagerTriggers.containsKey(705), isTrue);
        expectV4AlarmShape(harness.alarmManagerTriggers[705]!);
        expect(
          harness.osChannels
              .containsKey(AndroidReminderScheduler.legacyAlarmChannelIdV3),
          isTrue,
        );

        // Clear live shade notification and reload
        harness.activeNotifications.clear();
        await engine.reloadFromRepository();

        expect(
          harness.osChannels
              .containsKey(AndroidReminderScheduler.legacyAlarmChannelIdV3),
          isFalse,
        );

        await engine.dispose();
      });
    });

    test(
        'Scenario 6 — Exact-alarm denial refuses zonedSchedule, cancels stale v3 entry, keeps v3 channel intact, downgrades to waiting, then completes exact v4 scheduling once permission is granted',
        () async {
      final baseNow = DateTime.now().toUtc();
      harness.exactAlarmsAllowed = false;
      harness.seedLegacyV3Channel();
      harness.seedNotificationChannelV3();

      final task = buildTask(
        id: 'task-exact-denied-mig',
        notificationId: 801,
        status: TaskStatus.scheduled,
        reminderTime: baseNow.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([task]);
      harness.seedScheduledAlarm(
        id: 801,
        channelId: AndroidReminderScheduler.legacyAlarmChannelIdV3,
        scheduledTimeUtc: task.reminderTime!,
      );

      final engine = createEngine(clock: TestClock(baseNow));
      await engine.initialize();

      expect(
        harness.methodCalls.where((c) => c.method == 'zonedSchedule'),
        isEmpty,
      );
      expectZeroPermissionPrompts(harness.methodCalls);
      expect(harness.alarmManagerTriggers.containsKey(801), isFalse);
      expect(harness.scheduledNotificationsCache.containsKey(801), isFalse);
      expect(
        harness.osChannels
            .containsKey(AndroidReminderScheduler.legacyAlarmChannelIdV3),
        isTrue,
      );
      final downgraded = await readTaskFromSqlite(task.id);
      expect(downgraded!.status, TaskStatus.waiting);

      // Grant exact-alarm permission and reconcile
      harness.exactAlarmsAllowed = true;
      await engine.reconcileAlarmsWithScheduler();

      expect(harness.alarmManagerTriggers.containsKey(801), isTrue);
      expectV4AlarmShape(harness.alarmManagerTriggers[801]!);
      expect(
        harness.osChannels
            .containsKey(AndroidReminderScheduler.legacyAlarmChannelIdV3),
        isFalse,
      );
      final promoted = await readTaskFromSqlite(task.id);
      expect(promoted!.status, TaskStatus.scheduled);
      expectZeroPermissionPrompts(harness.methodCalls);

      await engine.dispose();
    });

    test(
        'Scenario 7 — Repeated initialization and reconciliation on clean v4 state are idempotent: zero duplicate triggers, zero pre-cancels, zero v3 deletions, and zero SQLite/outbox mutations',
        () async {
      final baseNow = DateTime.now().toUtc();
      harness.seedAlarmChannelV4();
      harness.seedNotificationChannelV3();

      final task = buildTask(
        id: 'task-idempotent-1',
        notificationId: 851,
        status: TaskStatus.scheduled,
        reminderTime: baseNow.add(const Duration(hours: 3)),
      );
      await seedTasksInSqlite([task]);
      harness.seedScheduledAlarm(
        id: 851,
        channelId: AndroidReminderScheduler.channelId,
        scheduledTimeUtc: task.reminderTime!,
      );

      expect(await readOutboxRows(), isEmpty);

      final engine1 = createEngine(clock: TestClock(baseNow));
      await engine1.initialize();
      await engine1.reloadFromRepository();
      await engine1.reconcileAlarmsWithScheduler();

      expect(cancelIdsFor(harness.methodCalls), isNot(contains(851)));
      expect(
        harness.methodCalls.where(
          (c) =>
              c.method == 'deleteNotificationChannel' &&
              c.arguments == AndroidReminderScheduler.legacyAlarmChannelIdV3,
        ),
        isEmpty,
      );
      expect(harness.alarmManagerTriggers.keys, [851]);
      expect(harness.scheduledNotificationsCache.keys, [851]);
      expectV4AlarmShape(harness.alarmManagerTriggers[851]!);
      await engine1.dispose();

      // Second initialization after cold reset
      harness.methodCalls.clear();
      await resetAllToColdState();
      await initOfflineSession();

      final engine2 = createEngine(clock: TestClock(baseNow));
      await engine2.initialize();

      expect(cancelIdsFor(harness.methodCalls), isNot(contains(851)));
      expect(
        harness.methodCalls.where(
          (c) =>
              c.method == 'deleteNotificationChannel' &&
              c.arguments == AndroidReminderScheduler.legacyAlarmChannelIdV3,
        ),
        isEmpty,
      );
      expect(harness.alarmManagerTriggers.keys, [851]);
      expect(await readOutboxRows(), isEmpty);

      final persisted = await readTaskFromSqlite(task.id);
      expect(persisted!.status, TaskStatus.scheduled);
      expect(persisted.updatedAt, task.updatedAt);

      await engine2.dispose();
    });

    test(
        'Scenario 8 — Background notification actions (action_snooze, action_done, action_open) post-migration target v4 cleanly with zero prompts',
        () async {
      final baseNow = DateTime.now().toUtc();
      harness.seedAlarmChannelV4();
      harness.seedNotificationChannelV3();

      final snoozeTask = buildTask(
        id: 'task-bg-snooze-v4',
        notificationId: 901,
        title: 'Snooze Alarm Post-Migration',
        status: TaskStatus.scheduled,
        reminderMode: ReminderMode.alarm,
        reminderTime: baseNow.subtract(const Duration(minutes: 2)),
      );
      final originalRecTime = baseNow.subtract(const Duration(minutes: 1));
      final recDoneTask = buildTask(
        id: 'task-bg-done-v4',
        notificationId: 902,
        title: 'Daily Recurring Post-Migration',
        status: TaskStatus.scheduled,
        dueDate: originalRecTime,
        reminderMode: ReminderMode.alarm,
        reminderTime: originalRecTime,
        isRecurring: true,
        recurrence: const RecurrenceRule(
          type: RecurrenceType.daily,
          interval: 1,
        ),
        recurringSeriesId: 'series-bg-v4',
      );
      final openTask = buildTask(
        id: 'task-bg-open-v4',
        notificationId: 903,
        title: 'Open Action Task',
        status: TaskStatus.scheduled,
        reminderMode: ReminderMode.alarm,
        reminderTime: baseNow.add(const Duration(hours: 1)),
      );

      await seedTasksInSqlite([snoozeTask, recDoneTask, openTask]);
      await resetAllToColdState(clockOverride: TestClock(baseNow));
      harness.methodCalls.clear();

      // 1. action_snooze
      notificationTapBackground(
        buildActionResponse(
          id: 901,
          actionId: 'action_snooze',
          payload: NotificationPayload(
            taskId: snoozeTask.id,
            action: NotificationAction.snooze,
            userId: defaultUserId,
          ).jsonEncodePayload(),
        ),
      );
      expect(NotificationActionHandler.lastBackgroundFuture, isNotNull);
      await NotificationActionHandler.lastBackgroundFuture!;
      expect(
        NotificationActionHandler.lastBackgroundStatus,
        BackgroundActionOutcomeStatus.executed,
      );

      final snoozedAlarm = harness.alarmManagerTriggers[901];
      expect(snoozedAlarm, isNotNull);
      expectV4AlarmShape(snoozedAlarm!);
      expect(
        DateTime.parse(snoozedAlarm['scheduledDateTimeISO8601'] as String)
            .toUtc()
            .millisecondsSinceEpoch,
        baseNow.add(const Duration(minutes: 15)).millisecondsSinceEpoch,
      );
      final persistedSnoozed = await readTaskFromSqlite(snoozeTask.id);
      expect(
        persistedSnoozed!.reminderTime,
        baseNow.add(const Duration(minutes: 15)),
      );

      // 2. action_done on daily recurring task
      harness.methodCalls.clear();
      notificationTapBackground(
        buildActionResponse(
          id: 902,
          actionId: 'action_done',
          payload: NotificationPayload(
            taskId: recDoneTask.id,
            action: NotificationAction.done,
            userId: defaultUserId,
          ).jsonEncodePayload(),
        ),
      );
      expect(NotificationActionHandler.lastBackgroundFuture, isNotNull);
      await NotificationActionHandler.lastBackgroundFuture!;
      expect(
        NotificationActionHandler.lastBackgroundStatus,
        BackgroundActionOutcomeStatus.executed,
      );

      final recAlarm = harness.alarmManagerTriggers[902];
      expect(recAlarm, isNotNull);
      expectV4AlarmShape(recAlarm!);
      expect(
        DateTime.parse(recAlarm['scheduledDateTimeISO8601'] as String)
            .toUtc()
            .millisecondsSinceEpoch,
        originalRecTime.add(const Duration(days: 1)).millisecondsSinceEpoch,
      );
      final persistedRec = await readTaskFromSqlite(recDoneTask.id);
      expect(
        persistedRec!.reminderTime,
        originalRecTime.add(const Duration(days: 1)),
      );

      // 3. action_open
      harness.methodCalls.clear();
      notificationTapBackground(
        buildActionResponse(
          id: 903,
          actionId: 'action_open',
          payload: NotificationPayload(
            taskId: openTask.id,
            action: NotificationAction.open,
            userId: defaultUserId,
          ).jsonEncodePayload(),
        ),
      );
      expect(NotificationActionHandler.lastBackgroundFuture, isNotNull);
      await NotificationActionHandler.lastBackgroundFuture!;
      expect(
        NotificationActionHandler.lastBackgroundStatus,
        BackgroundActionOutcomeStatus.ignoredOpenAction,
      );
      expect(
        harness.methodCalls.where((c) => c.method == 'zonedSchedule'),
        isEmpty,
      );
      expect(await readOutboxRows(entityId: openTask.id), isEmpty);

      expectZeroPermissionPrompts(harness.methodCalls);
    });
  });
}
