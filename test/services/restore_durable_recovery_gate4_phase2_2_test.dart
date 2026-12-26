import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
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
import 'package:quick_notes/repositories/folders_repository.dart';
import 'package:quick_notes/repositories/notes_repository.dart';
import 'package:quick_notes/repositories/tasks_repository.dart';
import 'package:quick_notes/services/android_reminder_scheduler.dart';
import 'package:quick_notes/services/backup/backup_engine.dart';
import 'package:quick_notes/services/backup/backup_operation_lock.dart';
import 'package:quick_notes/services/backup/restore_engine.dart';
import 'package:quick_notes/services/backup/restore_result.dart';
import 'package:quick_notes/services/clock_service.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/notification_action_handler.dart';
import 'package:quick_notes/services/notification_id_manager.dart';
import 'package:quick_notes/services/reminder_scheduler.dart';
import 'package:quick_notes/services/session_manager.dart';
import 'package:quick_notes/services/task_engine.dart';

/// In-memory Android notification/AlarmManager MethodChannel harness.
class _MockAndroidPlatformHarness {
  final Map<String, Map<String, dynamic>> osChannels = {};
  final Map<int, Map<String, dynamic>> alarmManagerTriggers = {};
  final Map<int, Map<String, dynamic>> scheduledNotificationsCache = {};
  final List<MethodCall> methodCalls = [];

  bool exactAlarmsAllowed = true;
  bool notificationsEnabled = true;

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
          osChannels[channelId] = {
            'id': channelId,
            'name': args['name'] ?? channelId,
            'description': args['description'],
            'importance': args['importance'] ?? Importance.defaultImportance.value,
            'audioAttributesUsage': args['audioAttributesUsage'] ??
                AudioAttributesUsage.notification.value,
            'playSound': args['playSound'] ?? true,
            'enableVibration': args['enableVibration'] ?? true,
            'sound': args['sound'],
            'soundSource': args['soundSource'],
          };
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
        return const <Map<String, dynamic>>[];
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
        if (!exactAlarmsAllowed) {
          throw PlatformException(
            code: 'exact_alarms_not_permitted',
            message: 'Exact alarms are not permitted.',
          );
        }
        final specs =
            Map<String, dynamic>.from(args['platformSpecifics'] as Map);
        final entry = <String, dynamic>{
          'id': id,
          'title': args['title'],
          'body': args['body'],
          'channelId': specs['channelId'],
          'scheduledDateTimeISO8601': args['scheduledDateTimeISO8601'],
          'matchDateTimeComponents': args['matchDateTimeComponents'],
          'audioAttributesUsage': specs['audioAttributesUsage'],
          'scheduleMode': specs['scheduleMode'],
          'fullScreenIntent': specs['fullScreenIntent'],
          'actions': specs['actions'],
          'payload': args['payload'],
        };
        alarmManagerTriggers[id] = Map<String, dynamic>.from(entry);
        scheduledNotificationsCache[id] = Map<String, dynamic>.from(entry);
        return null;
      case 'cancel':
        final rawArgs = call.arguments;
        final int? id =
            rawArgs is Map ? rawArgs['id'] as int? : rawArgs as int?;
        if (id != null) {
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

  void seedPendingAlarm(int id, {String? payload}) {
    final entry = <String, dynamic>{
      'id': id,
      'title': 'Seeded Alarm $id',
      'body': 'Seeded Body',
      'payload': payload,
    };
    alarmManagerTriggers[id] = Map<String, dynamic>.from(entry);
    scheduledNotificationsCache[id] = Map<String, dynamic>.from(entry);
  }
}

/// Maintenance scheduler wrapper for injecting reconciliation failures.
class _FaultyMaintenanceScheduler implements ReminderMaintenanceScheduler {
  final AndroidReminderScheduler _delegate;
  bool failEnsureAlarmChannelReady = false;
  bool throwOnGetPendingPayloads = false;

  _FaultyMaintenanceScheduler(this._delegate);

  @override
  Future<void> initialize() => _delegate.initialize();

  @override
  Future<bool> scheduleReminder(TaskItem task) =>
      _delegate.scheduleReminder(task);

  @override
  Future<void> cancelReminder(int notificationId) =>
      _delegate.cancelReminder(notificationId);

  @override
  Future<List<int>> getPendingNotificationIds() =>
      _delegate.getPendingNotificationIds();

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
  Future<ReminderPermissionStatus> checkPermissionStatus() =>
      _delegate.checkPermissionStatus();

  @override
  Future<bool> requestNotificationPermission() =>
      _delegate.requestNotificationPermission();

  @override
  Future<bool> requestExactAlarmPermission() =>
      _delegate.requestExactAlarmPermission();

  @override
  Future<bool> ensureAlarmChannelReady() async {
    if (failEnsureAlarmChannelReady) return false;
    return _delegate.ensureAlarmChannelReady();
  }

  @override
  Future<List<({int id, String? payload})>> getPendingNotificationPayloads() {
    if (throwOnGetPendingPayloads) {
      throw StateError('Simulated getPendingNotificationPayloads failure');
    }
    return _delegate.getPendingNotificationPayloads();
  }

  @override
  Future<bool> cancelReminderStrict(int notificationId) =>
      _delegate.cancelReminderStrict(notificationId);

  @override
  Future<bool> cleanupLegacyAlarmChannelV3() =>
      _delegate.cleanupLegacyAlarmChannelV3();
}

/// Throwing TasksRepository double for lock-release tests.
class _ThrowingTasksRepository extends SqliteTasksRepository {
  @override
  Future<List<TaskItem>> getTasks() async {
    throw StateError('Simulated SQLite getTasks failure');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const notificationsChannel =
      MethodChannel('dexterous.com/flutter/local_notifications');
  const pathProviderChannel =
      MethodChannel('plugins.flutter.io/path_provider');
  const secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  const userA = 'usr_gate4_p22_a';
  const userB = 'usr_gate4_p22_b';

  late Directory tempTestDir;
  late Directory tempBackupDir;
  late Directory tempDocsDir;
  late _MockAndroidPlatformHarness harness;
  bool throwOnPathProvider = false;

  Future<void> resetAllToColdState({ClockService? clockOverride}) async {
    await DatabaseService.instance.resetForTesting();
    SessionManager().resetForTesting();
    AndroidReminderScheduler().resetForTesting();
    NotificationActionHandler.resetForTesting();
    NotificationActionHandler.clockOverride = clockOverride;
  }

  Future<void> initSession(String userId) async {
    final session = SessionManager();
    await session.init();
    await session.saveSession(
      userId: userId,
      sessionType: SessionType.offline,
    );
  }

  TaskItem buildTask({
    required String id,
    required int notificationId,
    String userId = userA,
    String title = 'Gate 4 Phase 2.2 Task',
    String description = 'Gate 4 Phase 2.2 Description',
    DateTime? dueDate,
    DateTime? reminderTime,
    TaskStatus status = TaskStatus.scheduled,
    bool reminderEnabled = true,
    ReminderMode reminderMode = ReminderMode.alarm,
    bool isRecurring = false,
    RecurrenceRule? recurrence,
    String? recurringSeriesId,
    bool completed = false,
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
      completed: completed,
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

  Future<TaskItem?> readTaskById(String id) async {
    final db = await DatabaseService.instance.database;
    final rows = await db.query('tasks', where: 'id = ?', whereArgs: [id]);
    if (rows.isEmpty) return null;
    return TaskItem.fromMap(rows.first);
  }

  Future<void> seedSyncOutboxRows(List<Map<String, dynamic>> rows) async {
    final db = await DatabaseService.instance.database;
    for (final row in rows) {
      await db.insert(
        'sync_outbox',
        row,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
  }

  Future<List<Map<String, dynamic>>> readSyncOutboxRows() async {
    final db = await DatabaseService.instance.database;
    return db.query('sync_outbox', orderBy: 'id ASC');
  }

  File writeRecoveryJournal({
    required String fileUserId,
    String? payloadUserId,
    String stage = 'committed',
    List<int> oldBaseIds = const [101],
    List<int> oldAssociatedIds = const [101, 700000101, 1400000101],
    bool asBak = false,
  }) {
    final basePath =
        RestoreEngine.recoveryJournalPathForUser(tempDocsDir.path, fileUserId);
    final file = File(asBak ? '$basePath.bak' : basePath);
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(jsonEncode({
      'version': 1,
      'userId': payloadUserId ?? fileUserId,
      'stage': stage,
      'oldBaseNotificationIds': oldBaseIds,
      'oldAllAssociatedIds': oldAssociatedIds,
      'createdAt': DateTime.now().toUtc().toIso8601String(),
    }));
    return file;
  }

  Future<void> setRecoveryPendingFlag(String userId, bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(RestoreEngine.recoveryPendingFlagKey(userId), value);
  }

  Future<bool?> getRecoveryPendingFlag(String userId) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return prefs.getBool(RestoreEngine.recoveryPendingFlagKey(userId));
  }

  NotificationResponse buildResponse({
    required int? id,
    required String taskId,
    required NotificationAction action,
    String? userId = userA,
    int? payloadNotificationId,
  }) {
    final payload = NotificationPayload(
      taskId: taskId,
      action: action,
      userId: userId,
      notificationId: payloadNotificationId,
    );
    return NotificationResponse(
      notificationResponseType:
          NotificationResponseType.selectedNotificationAction,
      id: id,
      actionId: action.toActionString(),
      payload: payload.jsonEncodePayload(),
    );
  }

  BackupEngine createBackupEngine() {
    final dbService = DatabaseService.instance;
    return BackupEngine(
      foldersRepo: SqliteFoldersRepository(dbService: dbService),
      notesRepo: SqliteNotesRepository(dbService: dbService),
      tasksRepo: SqliteTasksRepository(dbService: dbService),
      sessionManager: SessionManager(),
      dbService: dbService,
    );
  }

  RestoreEngine createRestoreEngine({
    int Function(Set<int> usedIds)? notificationIdAllocator,
    bool Function()? forcePostCommitVerificationFailure,
  }) {
    return RestoreEngine(
      dbService: DatabaseService.instance,
      sessionManager: SessionManager(),
      backupEngine: createBackupEngine(),
      notificationIdAllocator: notificationIdAllocator,
      forcePostCommitVerificationFailure: forcePostCommitVerificationFailure,
    );
  }

  Future<String> createBackupForTasks(
    String userId,
    List<TaskItem> tasks, {
    bool clearUserTasksAfterBackup = true,
  }) async {
    await initSession(userId);
    await seedTasksInSqlite(tasks);
    final backupResult = await createBackupEngine().createBackup(
      customBackupDir: tempBackupDir,
      customDocumentsDir: tempDocsDir,
    );
    expect(backupResult.success, isTrue, reason: backupResult.error?.toString());
    if (clearUserTasksAfterBackup) {
      final db = await DatabaseService.instance.database;
      await db.delete('tasks', where: 'userId = ?', whereArgs: [userId]);
      await db.delete('sync_outbox');
    }
    return backupResult.filePath!;
  }

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    tempTestDir = Directory.systemTemp.createTempSync('qnb_gate4_p22_test_');
    tempBackupDir = Directory(p.join(tempTestDir.path, 'backups'))
      ..createSync(recursive: true);
    tempDocsDir = Directory(p.join(tempTestDir.path, 'docs'))
      ..createSync(recursive: true);

    throwOnPathProvider = false;
    BackupOperationLock()
        .setCustomLockFile(File(p.join(tempTestDir.path, 'backup_op.lock')));

    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    SharedPreferences.setMockInitialValues({});

    await resetAllToColdState();
    NotificationActionHandler.customDocumentsDirOverride = tempDocsDir;
    harness = _MockAndroidPlatformHarness();

    final secureStorageStore = <String, String>{};
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (call) async {
      if (throwOnPathProvider) {
        throw PlatformException(
          code: 'path_provider_error',
          message: 'Simulated path_provider failure',
        );
      }
      return tempDocsDir.path;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, (call) async {
      if (call.method == 'write') {
        final args = Map<String, dynamic>.from(call.arguments as Map);
        secureStorageStore[args['key'] as String] = args['value'] as String;
      } else if (call.method == 'read') {
        final args = Map<String, dynamic>.from(call.arguments as Map);
        return secureStorageStore[args['key'] as String];
      } else if (call.method == 'delete') {
        final args = Map<String, dynamic>.from(call.arguments as Map);
        secureStorageStore.remove(args['key'] as String);
      }
      return null;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(notificationsChannel, harness.handleMethodCall);
  });

  tearDown(() async {
    NotificationActionHandler.resetForTesting();
    await BackupOperationLock().release();
    BackupOperationLock().setCustomLockFile(null);
    await resetAllToColdState();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(notificationsChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, null);
    debugDefaultTargetPlatformOverride = null;

    if (tempTestDir.existsSync()) {
      try {
        tempTestDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  group('Group A — Background recovery', () {
    test(
        'A.1 Mark Done and Snooze with valid pending journal recover alarms and reconcile restored tasks before mutating DB',
        () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      await initSession(userA);

      // 1) Mark Done path
      final restoredDoneTask = buildTask(
        id: 'bg-rec-done',
        notificationId: 2001,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      final otherRestoredTask = buildTask(
        id: 'bg-rec-other',
        notificationId: 2002,
        reminderTime: now.add(const Duration(hours: 3)),
      );
      await seedTasksInSqlite([restoredDoneTask, otherRestoredTask]);

      const oldAssocDone = [1001, 700001001, 1400001001];
      for (final id in oldAssocDone) {
        harness.seedPendingAlarm(id);
      }
      final journal1 = writeRecoveryJournal(
        fileUserId: userA,
        oldBaseIds: [1001],
        oldAssociatedIds: oldAssocDone,
      );
      await setRecoveryPendingFlag(userA, true);

      final doneOutcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 2001,
          taskId: 'bg-rec-done',
          action: NotificationAction.done,
          payloadNotificationId: 2001,
        ),
      );

      expect(doneOutcome.status, BackgroundActionOutcomeStatus.executed);
      for (final id in oldAssocDone) {
        expect(harness.alarmManagerTriggers.containsKey(id), isFalse);
      }
      expect(harness.alarmManagerTriggers.containsKey(2002), isTrue);
      expect(journal1.existsSync(), isFalse);
      expect(await getRecoveryPendingFlag(userA), isNull);
      final doneInDb = await readTaskById('bg-rec-done');
      expect(doneInDb?.completed, isTrue);

      // 2) Snooze path
      final restoredSnoozeTask = buildTask(
        id: 'bg-rec-snooze',
        notificationId: 2003,
        reminderTime: now.add(const Duration(hours: 1)),
      );
      await seedTasksInSqlite([restoredSnoozeTask]);
      const oldAssocSnooze = [1003, 700001003];
      for (final id in oldAssocSnooze) {
        harness.seedPendingAlarm(id);
      }
      final journal2 = writeRecoveryJournal(
        fileUserId: userA,
        oldBaseIds: [1003],
        oldAssociatedIds: oldAssocSnooze,
      );
      await setRecoveryPendingFlag(userA, true);

      final snoozeOutcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 2003,
          taskId: 'bg-rec-snooze',
          action: NotificationAction.snooze,
          payloadNotificationId: 2003,
        ),
      );

      expect(snoozeOutcome.status, BackgroundActionOutcomeStatus.executed);
      for (final id in oldAssocSnooze) {
        expect(harness.alarmManagerTriggers.containsKey(id), isFalse);
      }
      expect(journal2.existsSync(), isFalse);
      expect(await getRecoveryPendingFlag(userA), isNull);
      final snoozedInDb = await readTaskById('bg-rec-snooze');
      expect(
        snoozedInDb?.reminderTime,
        now.add(const Duration(minutes: 15)),
      );
    });

    test(
        'A.2 Valid journal on disk with missing/false prefs flag STILL recovers (journal is authoritative)',
        () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      await initSession(userA);

      final task = buildTask(
        id: 'bg-rec-auth',
        notificationId: 2101,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([task]);
      harness.seedPendingAlarm(301);
      harness.seedPendingAlarm(700000301);

      final journal = writeRecoveryJournal(
        fileUserId: userA,
        oldBaseIds: [301],
        oldAssociatedIds: [301, 700000301],
      );
      await setRecoveryPendingFlag(userA, false);

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 2101,
          taskId: 'bg-rec-auth',
          action: NotificationAction.done,
          payloadNotificationId: 2101,
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.executed);
      expect(harness.alarmManagerTriggers.containsKey(301), isFalse);
      expect(harness.alarmManagerTriggers.containsKey(700000301), isFalse);
      expect(journal.existsSync(), isFalse);
      expect((await readTaskById('bg-rec-auth'))?.completed, isTrue);
    });

    test(
        'A.3 Prefs pending flag true with missing journal fails closed without mutating SQLite or alarms',
        () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      await initSession(userA);

      final task = buildTask(
        id: 'bg-missing-journal',
        notificationId: 2201,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([task]);
      harness.seedPendingAlarm(2201);
      await setRecoveryPendingFlag(userA, true);

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 2201,
          taskId: 'bg-missing-journal',
          action: NotificationAction.done,
          payloadNotificationId: 2201,
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.databaseFailure);
      expect((await readTaskById('bg-missing-journal'))?.completed, isFalse);
      expect(harness.alarmManagerTriggers.containsKey(2201), isTrue);
      expect(await getRecoveryPendingFlag(userA), isTrue);
    });

    test(
        'A.4 Malformed JSON journal fails closed, preserves malformed journal, and blocks Mark Done & Snooze',
        () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      await initSession(userA);

      final task = buildTask(
        id: 'bg-malformed-journal',
        notificationId: 2301,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([task]);

      final journalFile = File(
        RestoreEngine.recoveryJournalPathForUser(tempDocsDir.path, userA),
      );
      const rawMalformed = '{not valid json';
      journalFile.writeAsStringSync(rawMalformed);

      final doneOutcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 2301,
          taskId: 'bg-malformed-journal',
          action: NotificationAction.done,
          payloadNotificationId: 2301,
        ),
      );
      final snoozeOutcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 2301,
          taskId: 'bg-malformed-journal',
          action: NotificationAction.snooze,
          payloadNotificationId: 2301,
        ),
      );

      expect(doneOutcome.status, BackgroundActionOutcomeStatus.databaseFailure);
      expect(
          snoozeOutcome.status, BackgroundActionOutcomeStatus.databaseFailure);
      expect(journalFile.existsSync(), isTrue);
      expect(journalFile.readAsStringSync(), rawMalformed);
      expect((await readTaskById('bg-malformed-journal'))?.completed, isFalse);
    });

    test(
        'A.5 Journal belonging to another user fails closed without touching journal or cancelling its alarms',
        () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      await initSession(userA);

      final task = buildTask(
        id: 'bg-wrong-user-journal',
        notificationId: 2401,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([task]);
      harness.seedPendingAlarm(9001);

      final journalFile = writeRecoveryJournal(
        fileUserId: userA,
        payloadUserId: userB,
        oldBaseIds: [9001],
        oldAssociatedIds: [9001],
      );
      final originalContents = journalFile.readAsStringSync();

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 2401,
          taskId: 'bg-wrong-user-journal',
          action: NotificationAction.done,
          payloadNotificationId: 2401,
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.databaseFailure);
      expect(journalFile.existsSync(), isTrue);
      expect(journalFile.readAsStringSync(), originalContents);
      expect(harness.alarmManagerTriggers.containsKey(9001), isTrue);
      expect(
          (await readTaskById('bg-wrong-user-journal'))?.completed, isFalse);
    });

    test(
        'A.6 Background recovery is idempotent and serialized across concurrent calls',
        () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      await initSession(userA);

      final t1 = buildTask(
        id: 'bg-conc-1',
        notificationId: 2501,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      final t2 = buildTask(
        id: 'bg-conc-2',
        notificationId: 2502,
        reminderTime: now.add(const Duration(hours: 3)),
      );
      await seedTasksInSqlite([t1, t2]);
      harness.seedPendingAlarm(1501);
      final journal = writeRecoveryJournal(
        fileUserId: userA,
        oldBaseIds: [1501],
        oldAssociatedIds: [1501],
      );
      await setRecoveryPendingFlag(userA, true);

      final results = await Future.wait([
        NotificationActionHandler.handleBackgroundResponseWithOutcome(
          buildResponse(
            id: 2501,
            taskId: 'bg-conc-1',
            action: NotificationAction.done,
            payloadNotificationId: 2501,
          ),
        ),
        NotificationActionHandler.handleBackgroundResponseWithOutcome(
          buildResponse(
            id: 2502,
            taskId: 'bg-conc-2',
            action: NotificationAction.snooze,
            payloadNotificationId: 2502,
          ),
        ),
      ]);

      expect(results[0].status, BackgroundActionOutcomeStatus.executed);
      expect(results[1].status, BackgroundActionOutcomeStatus.executed);
      expect(harness.alarmManagerTriggers.containsKey(1501), isFalse);
      expect(journal.existsSync(), isFalse);
      expect((await readTaskById('bg-conc-1'))?.completed, isTrue);
      expect(
        (await readTaskById('bg-conc-2'))?.reminderTime,
        now.add(const Duration(minutes: 15)),
      );
    });
  });

  group('Group B — Notification identity', () {
    test('B.1 Valid current notificationId executes Mark Done and Snooze',
        () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      await initSession(userA);

      final doneTask = buildTask(
        id: 'id-valid-done',
        notificationId: 3001,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      final snoozeTask = buildTask(
        id: 'id-valid-snooze',
        notificationId: 3002,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([doneTask, snoozeTask]);

      final doneRes =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 3001,
          taskId: 'id-valid-done',
          action: NotificationAction.done,
          payloadNotificationId: 3001,
        ),
      );
      final snoozeRes =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 3002,
          taskId: 'id-valid-snooze',
          action: NotificationAction.snooze,
          payloadNotificationId: 3002,
        ),
      );

      expect(doneRes.status, BackgroundActionOutcomeStatus.executed);
      expect(snoozeRes.status, BackgroundActionOutcomeStatus.executed);
      expect((await readTaskById('id-valid-done'))?.completed, isTrue);
      expect(
        (await readTaskById('id-valid-snooze'))?.reminderTime,
        now.add(const Duration(minutes: 15)),
      );
    });

    test(
        'B.2 Old notificationId for the SAME taskId (pre-restore notification) is rejected without mutating restored task',
        () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      await initSession(userA);

      final restoredTask = buildTask(
        id: 'task_123',
        notificationId: 5002,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([restoredTask]);

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 5001,
          taskId: 'task_123',
          action: NotificationAction.done,
          payloadNotificationId: 5001,
        ),
      );

      expect(
        outcome.status,
        BackgroundActionOutcomeStatus.duplicateOrNotActionable,
      );
      final after = await readTaskById('task_123');
      expect(after?.completed, isFalse);
      expect(after?.notificationId, 5002);
    });

    test('B.3 Unknown notificationId (<= 0 or mismatched) is rejected',
        () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      await initSession(userA);

      final task = buildTask(
        id: 'id-unknown',
        notificationId: 3101,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([task]);

      for (final badId in [0, -7, 9999]) {
        final outcome =
            await NotificationActionHandler.handleBackgroundResponseWithOutcome(
          buildResponse(
            id: badId,
            taskId: 'id-unknown',
            action: NotificationAction.done,
          ),
        );
        expect(
          outcome.status,
          BackgroundActionOutcomeStatus.duplicateOrNotActionable,
          reason: 'Expected rejection for response.id=$badId',
        );
      }
      expect((await readTaskById('id-unknown'))?.completed, isFalse);
    });

    test('B.4 Cross-user notification (payload.userId != activeUserId) is rejected',
        () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      await initSession(userA);

      final task = buildTask(
        id: 'id-cross-user',
        notificationId: 3201,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([task]);

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 3201,
          taskId: 'id-cross-user',
          action: NotificationAction.done,
          userId: userB,
          payloadNotificationId: 3201,
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.accountMismatch);
      expect((await readTaskById('id-cross-user'))?.completed, isFalse);
    });

    test(
        'B.5 Valid recurrence horizon notification (horizon 1 and 2) resolves to task.notificationId and executes',
        () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      await initSession(userA);

      final rec1 = buildTask(
        id: 'id-horizon-1',
        notificationId: 6001,
        reminderTime: now.add(const Duration(hours: 1)),
        isRecurring: true,
        recurrence: const RecurrenceRule(type: RecurrenceType.daily, interval: 3),
        recurringSeriesId: 'series-h1',
      );
      final rec2 = buildTask(
        id: 'id-horizon-2',
        notificationId: 6002,
        reminderTime: now.add(const Duration(hours: 2)),
        isRecurring: true,
        recurrence: const RecurrenceRule(type: RecurrenceType.daily, interval: 3),
        recurringSeriesId: 'series-h2',
      );
      await seedTasksInSqlite([rec1, rec2]);

      final h1Id = NotificationIdManager.getHorizonId(6001, 1);
      final h2Id = NotificationIdManager.getHorizonId(6002, 2);

      final doneRes =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: h1Id,
          taskId: 'id-horizon-1',
          action: NotificationAction.done,
          payloadNotificationId: h1Id,
        ),
      );
      final snoozeRes =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: h2Id,
          taskId: 'id-horizon-2',
          action: NotificationAction.snooze,
          payloadNotificationId: h2Id,
        ),
      );

      expect(doneRes.status, BackgroundActionOutcomeStatus.executed);
      expect(snoozeRes.status, BackgroundActionOutcomeStatus.executed);
      final updatedRec1 = await readTaskById('id-horizon-1');
      expect(updatedRec1?.completedDates, isNotEmpty);
      expect(
        updatedRec1?.reminderTime?.isAfter(now.add(const Duration(days: 2))),
        isTrue,
      );
      expect(
        (await readTaskById('id-horizon-2'))?.reminderTime,
        now.add(const Duration(minutes: 15)),
      );
    });

    test('B.6 Duplicate Mark Done and duplicate Snooze preserve Gate 2 idempotency',
        () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      await initSession(userA);

      final doneTask = buildTask(
        id: 'id-dup-done',
        notificationId: 3301,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      final snoozeTask = buildTask(
        id: 'id-dup-snooze',
        notificationId: 3302,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([doneTask, snoozeTask]);

      final done1 =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 3301,
          taskId: 'id-dup-done',
          action: NotificationAction.done,
          payloadNotificationId: 3301,
        ),
      );
      final done2 =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 3301,
          taskId: 'id-dup-done',
          action: NotificationAction.done,
          payloadNotificationId: 3301,
        ),
      );

      expect(done1.status, BackgroundActionOutcomeStatus.executed);
      expect(
        done2.status,
        BackgroundActionOutcomeStatus.duplicateOrNotActionable,
      );

      final snooze1 =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 3302,
          taskId: 'id-dup-snooze',
          action: NotificationAction.snooze,
          payloadNotificationId: 3302,
        ),
      );
      final snooze2 =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 3302,
          taskId: 'id-dup-snooze',
          action: NotificationAction.snooze,
          payloadNotificationId: 3302,
        ),
      );

      expect(snooze1.status, BackgroundActionOutcomeStatus.executed);
      expect(
        snooze2.status,
        BackgroundActionOutcomeStatus.duplicateOrNotActionable,
      );
    });

    test(
        'B.7 Legacy payload compatibility (without notificationId or userId) works with response.id == task.notificationId',
        () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      await initSession(userA);

      final task = buildTask(
        id: 'id-legacy',
        notificationId: 3401,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([task]);

      final legacyResponse = NotificationResponse(
        notificationResponseType:
            NotificationResponseType.selectedNotificationAction,
        id: 3401,
        actionId: 'done',
        payload: jsonEncode({
          'version': 1,
          'type': 'task',
          'taskId': 'id-legacy',
          'action': 'done',
        }),
      );

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        legacyResponse,
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.executed);
      expect((await readTaskById('id-legacy'))?.completed, isTrue);
    });

    test(
        'B.8 Malformed payload and mismatched payload.notificationId are rejected safely',
        () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      await initSession(userA);

      final task = buildTask(
        id: 'id-bad-payload',
        notificationId: 3501,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([task]);

      final malformedOutcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        const NotificationResponse(
          notificationResponseType:
              NotificationResponseType.selectedNotificationAction,
          id: 3501,
          actionId: 'done',
          payload: '{not-valid-json',
        ),
      );
      expect(
        malformedOutcome.status,
        BackgroundActionOutcomeStatus.invalidPayload,
      );

      final mismatchedPayloadIdOutcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 3501,
          taskId: 'id-bad-payload',
          action: NotificationAction.done,
          payloadNotificationId: 9999,
        ),
      );
      expect(
        mismatchedPayloadIdOutcome.status,
        BackgroundActionOutcomeStatus.duplicateOrNotActionable,
      );
      expect((await readTaskById('id-bad-payload'))?.completed, isFalse);
    });
  });

  group('Group C — Journal consistency', () {
    test(
        'C.1 Journal on disk with prefs flag false/stale STILL recovers via TaskEngine.initialize(customDocumentsDir: null)',
        () async {
      final now = DateTime.now().toUtc();
      await initSession(userA);

      final task = buildTask(
        id: 'jc-1',
        notificationId: 4001,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([task]);
      harness.seedPendingAlarm(101);

      final journal = writeRecoveryJournal(
        fileUserId: userA,
        oldBaseIds: [101],
        oldAssociatedIds: [101],
      );
      await setRecoveryPendingFlag(userA, false);

      final engine = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: TestClock(now),
        scheduler: AndroidReminderScheduler(),
        // Intentionally null to verify path_provider resolution
        customDocumentsDir: null,
      );
      await engine.initialize();

      expect(harness.alarmManagerTriggers.containsKey(101), isFalse);
      expect(harness.alarmManagerTriggers.containsKey(4001), isTrue);
      expect(journal.existsSync(), isFalse);
      expect(await getRecoveryPendingFlag(userA), isNull);
    });

    test(
        'C.2 Prefs flag true with missing journal throws RestoreRecoveryException and preserves flag',
        () async {
      final now = DateTime.now().toUtc();
      await initSession(userA);
      await setRecoveryPendingFlag(userA, true);

      final engine = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: TestClock(now),
        scheduler: AndroidReminderScheduler(),
        customDocumentsDir: tempDocsDir,
      );

      await expectLater(
        engine.initialize(),
        throwsA(isA<RestoreRecoveryException>()),
      );
      expect(await getRecoveryPendingFlag(userA), isTrue);
    });

    test(
        'C.3 Malformed journal throws RestoreRecoveryException and preserves malformed file on disk',
        () async {
      final now = DateTime.now().toUtc();
      await initSession(userA);

      final journalFile = File(
        RestoreEngine.recoveryJournalPathForUser(tempDocsDir.path, userA),
      );
      journalFile.writeAsStringSync('{corrupt-json');

      final engine = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: TestClock(now),
        scheduler: AndroidReminderScheduler(),
        customDocumentsDir: tempDocsDir,
      );

      await expectLater(
        engine.initialize(),
        throwsA(isA<RestoreRecoveryException>()),
      );
      expect(journalFile.existsSync(), isTrue);
      expect(journalFile.readAsStringSync(), '{corrupt-json');
    });

    test(
        'C.4 .bak fallback recovery recovers and cleans up when main journal is missing',
        () async {
      final now = DateTime.now().toUtc();
      await initSession(userA);

      final task = buildTask(
        id: 'jc-bak',
        notificationId: 4101,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([task]);
      harness.seedPendingAlarm(401);

      final bakFile = writeRecoveryJournal(
        fileUserId: userA,
        oldBaseIds: [401],
        oldAssociatedIds: [401],
        asBak: true,
      );
      final mainFile = File(
        RestoreEngine.recoveryJournalPathForUser(tempDocsDir.path, userA),
      );
      expect(mainFile.existsSync(), isFalse);

      final engine = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: TestClock(now),
        scheduler: AndroidReminderScheduler(),
        customDocumentsDir: tempDocsDir,
      );
      await engine.initialize();

      expect(harness.alarmManagerTriggers.containsKey(401), isFalse);
      expect(harness.alarmManagerTriggers.containsKey(4101), isTrue);
      expect(bakFile.existsSync(), isFalse);
      expect(mainFile.existsSync(), isFalse);
    });

    test(
        'C.5 Failed reconciliation (!v4Ready or getPendingNotificationPayloads throwing) retains journal & prefs flag for retry',
        () async {
      final now = DateTime.now().toUtc();
      await initSession(userA);

      final task = buildTask(
        id: 'jc-retry',
        notificationId: 4201,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([task]);

      final journal = writeRecoveryJournal(
        fileUserId: userA,
        oldBaseIds: [402],
        oldAssociatedIds: [402],
      );
      await setRecoveryPendingFlag(userA, true);

      final faultyScheduler =
          _FaultyMaintenanceScheduler(AndroidReminderScheduler());
      faultyScheduler.failEnsureAlarmChannelReady = true;

      final engine = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: TestClock(now),
        scheduler: faultyScheduler,
        customDocumentsDir: tempDocsDir,
      );
      await engine.initialize();

      // Journal & flag retained because !v4Ready
      expect(journal.existsSync(), isTrue);
      expect(await getRecoveryPendingFlag(userA), isTrue);

      // Next, test getPendingNotificationPayloads throwing during reloadFromRepository
      faultyScheduler.failEnsureAlarmChannelReady = false;
      faultyScheduler.throwOnGetPendingPayloads = true;
      await engine.reloadFromRepository();
      expect(journal.existsSync(), isTrue);
      expect(await getRecoveryPendingFlag(userA), isTrue);

      // Now allow reconciliation to succeed -> journal & flag are cleared
      faultyScheduler.throwOnGetPendingPayloads = false;
      await engine.reloadFromRepository();
      expect(journal.existsSync(), isFalse);
      expect(await getRecoveryPendingFlag(userA), isNull);
    });

    test(
        'C.6 TaskEngine.initialize() and reloadFromRepository() clear both journal and prefs flag only after cancellation + reconciliation succeed',
        () async {
      final now = DateTime.now().toUtc();
      await initSession(userA);

      final task = buildTask(
        id: 'jc-6',
        notificationId: 4301,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([task]);
      harness.seedPendingAlarm(403);

      final journal1 = writeRecoveryJournal(
        fileUserId: userA,
        oldBaseIds: [403],
        oldAssociatedIds: [403],
      );
      await setRecoveryPendingFlag(userA, true);

      final engine = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: TestClock(now),
        scheduler: AndroidReminderScheduler(),
        customDocumentsDir: tempDocsDir,
      );
      await engine.initialize();

      expect(journal1.existsSync(), isFalse);
      expect(await getRecoveryPendingFlag(userA), isNull);

      // Now test reloadFromRepository() cleanup path
      harness.seedPendingAlarm(404);
      final journal2 = writeRecoveryJournal(
        fileUserId: userA,
        oldBaseIds: [404],
        oldAssociatedIds: [404],
      );
      await setRecoveryPendingFlag(userA, true);

      await engine.reloadFromRepository();

      expect(harness.alarmManagerTriggers.containsKey(404), isFalse);
      expect(journal2.existsSync(), isFalse);
      expect(await getRecoveryPendingFlag(userA), isNull);
    });
  });

  group('Group D — Locking', () {
    test(
        'D.1 Foreground restore lock blocks TaskEngine.initialize() (RestoreInProgressException) and reloadFromRepository() (no-op)',
        () async {
      final now = DateTime.now().toUtc();
      await initSession(userA);

      final initialTask = buildTask(
        id: 'lock-init-task',
        notificationId: 5001,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([initialTask]);

      final initializedEngine = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: TestClock(now),
        scheduler: AndroidReminderScheduler(),
        customDocumentsDir: tempDocsDir,
      );
      await initializedEngine.initialize();

      final acquired = await BackupOperationLock().acquire(
        operation: 'restore',
        userId: userA,
      );
      expect(acquired, isTrue);

      // New TaskEngine.initialize() throws RestoreInProgressException
      final blockedEngine = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: TestClock(now),
        scheduler: AndroidReminderScheduler(),
        customDocumentsDir: tempDocsDir,
      );
      await expectLater(
        blockedEngine.initialize(),
        throwsA(isA<RestoreInProgressException>()),
      );

      // Existing engine's reloadFromRepository() is a no-op while lock is held
      final newTaskInDb = buildTask(
        id: 'lock-new-task',
        notificationId: 5002,
        reminderTime: now.add(const Duration(hours: 3)),
      );
      await seedTasksInSqlite([newTaskInDb]);
      await initializedEngine.reloadFromRepository();
      expect(initializedEngine.getTaskById('lock-new-task'), isNull);

      // After lock release, reloadFromRepository() reloads the task
      await BackupOperationLock().release();
      await initializedEngine.reloadFromRepository();
      expect(initializedEngine.getTaskById('lock-new-task'), isNotNull);
    });

    test(
        'D.2 Background action acquires BackupOperationLock and releases it even if TaskEngine / DB throws',
        () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      await initSession(userA);

      NotificationActionHandler.repositoryFactoryOverride =
          () => _ThrowingTasksRepository();

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 5101,
          taskId: 'lock-throw-task',
          action: NotificationAction.done,
          payloadNotificationId: 5101,
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.databaseFailure);
      expect(BackupOperationLock().isLocked, isFalse);
      expect(await BackupOperationLock().isLockedGlobally(), isFalse);
    });

    test(
        'D.3 TaskEngine constructed by NotificationActionHandler (allowBackgroundActionLock: true) does NOT deadlock against its own lock',
        () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      await initSession(userA);

      final task = buildTask(
        id: 'lock-no-deadlock',
        notificationId: 5201,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([task]);
      harness.seedPendingAlarm(5200);
      final journal = writeRecoveryJournal(
        fileUserId: userA,
        oldBaseIds: [5200],
        oldAssociatedIds: [5200],
      );

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 5201,
          taskId: 'lock-no-deadlock',
          action: NotificationAction.done,
          payloadNotificationId: 5201,
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.executed);
      expect(journal.existsSync(), isFalse);
      expect(harness.alarmManagerTriggers.containsKey(5200), isFalse);
      expect(BackupOperationLock().isLocked, isFalse);
      expect(await BackupOperationLock().isLockedGlobally(), isFalse);
    });

    test(
        'D.4 Lock acquisition failure (PlatformException from path_provider) fails closed',
        () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      await initSession(userA);

      final task = buildTask(
        id: 'lock-platform-fail',
        notificationId: 5301,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([task]);

      BackupOperationLock().setCustomLockFile(null);
      throwOnPathProvider = true;

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 5301,
          taskId: 'lock-platform-fail',
          action: NotificationAction.done,
          payloadNotificationId: 5301,
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.databaseFailure);
      expect((await readTaskById('lock-platform-fail'))?.completed, isFalse);
    });

    test('D.5 Two concurrent background actions serialize cleanly', () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      await initSession(userA);

      final t1 = buildTask(
        id: 'lock-conc-1',
        notificationId: 5401,
        reminderTime: now.add(const Duration(hours: 1)),
      );
      final t2 = buildTask(
        id: 'lock-conc-2',
        notificationId: 5402,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([t1, t2]);

      final outcomes = await Future.wait([
        NotificationActionHandler.handleBackgroundResponseWithOutcome(
          buildResponse(
            id: 5401,
            taskId: 'lock-conc-1',
            action: NotificationAction.done,
            payloadNotificationId: 5401,
          ),
        ),
        NotificationActionHandler.handleBackgroundResponseWithOutcome(
          buildResponse(
            id: 5402,
            taskId: 'lock-conc-2',
            action: NotificationAction.snooze,
            payloadNotificationId: 5402,
          ),
        ),
      ]);

      expect(outcomes[0].status, BackgroundActionOutcomeStatus.executed);
      expect(outcomes[1].status, BackgroundActionOutcomeStatus.executed);
      expect(BackupOperationLock().isLocked, isFalse);
      expect(await BackupOperationLock().isLockedGlobally(), isFalse);
    });
  });

  group('Group E — Rollback', () {
    test(
        'E.1 Missing safetySnapshotPath during Stage 4 rollback fails BEFORE reverting attachments, preserves evidence, writes marker, and returns rollbackFailed',
        () async {
      final now = DateTime.now().toUtc();
      final backupTask = buildTask(
        id: 'rb-missing-snap-task',
        notificationId: 7001,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      final backupPath = await createBackupForTasks(userA, [backupTask]);

      // Seed a pre-restore attachment file on disk
      final preRestoreAtt =
          File(p.join(tempDocsDir.path, 'images', 'pre_restore.bin'))
            ..parent.createSync(recursive: true)
            ..writeAsBytesSync(utf8.encode('pre-restore-attachment-bytes'));

      final restoreEngine = createRestoreEngine(
        forcePostCommitVerificationFailure: () {
          // Delete safety snapshot created in docsDir/backups during Stage 1
          final backupsSubdir = Directory(p.join(tempDocsDir.path, 'backups'));
          if (backupsSubdir.existsSync()) {
            for (final entity in backupsSubdir.listSync()) {
              if (entity is File) {
                entity.deleteSync();
              }
            }
          }
          return true;
        },
      );

      final result = await restoreEngine.restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );

      expect(result.success, isFalse);
      expect(result.error?.type, RestoreErrorType.rollbackFailed);
      expect(result.safetySnapshotPath, isNotNull);

      // Attachment on disk remained untouched by rollback
      expect(preRestoreAtt.existsSync(), isTrue);
      expect(
        utf8.decode(preRestoreAtt.readAsBytesSync()),
        'pre-restore-attachment-bytes',
      );

      // Journal and attachment rollback workspace preserved
      final journalFile = File(
        RestoreEngine.recoveryJournalPathForUser(tempDocsDir.path, userA),
      );
      expect(journalFile.existsSync(), isTrue);
      final rollbackWorkspaces = tempDocsDir
          .listSync()
          .whereType<Directory>()
          .where((d) => p.basename(d.path).startsWith('attachments_backup_'))
          .toList();
      expect(rollbackWorkspaces, isNotEmpty);

      // Rollback-failed marker file + prefs flag written
      final markerFile = File(
        RestoreEngine.rollbackFailedMarkerPathForUser(tempDocsDir.path, userA),
      );
      expect(markerFile.existsSync(), isTrue);
      final markerJson = jsonDecode(markerFile.readAsStringSync()) as Map;
      expect(markerJson['userId'], userA);
      expect(markerJson['safetySnapshotPath'], result.safetySnapshotPath);

      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      expect(
        prefs.getBool(RestoreEngine.rollbackFailedFlagKey(userA)),
        isTrue,
      );
    });

    test(
        'E.2 Corrupt safetySnapshotPath during Stage 4 rollback fails BEFORE reverting attachments and returns rollbackFailed',
        () async {
      final now = DateTime.now().toUtc();
      final backupTask = buildTask(
        id: 'rb-corrupt-snap-task',
        notificationId: 7101,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      final backupPath = await createBackupForTasks(userA, [backupTask]);

      final preRestoreAtt =
          File(p.join(tempDocsDir.path, 'images', 'corrupt_test_att.bin'))
            ..parent.createSync(recursive: true)
            ..writeAsBytesSync(utf8.encode('untouched-bytes'));

      final restoreEngine = createRestoreEngine(
        forcePostCommitVerificationFailure: () {
          final backupsSubdir = Directory(p.join(tempDocsDir.path, 'backups'));
          if (backupsSubdir.existsSync()) {
            for (final entity in backupsSubdir.listSync()) {
              if (entity is File) {
                entity.writeAsBytesSync(utf8.encode('corrupted-zip-payload'));
              }
            }
          }
          return true;
        },
      );

      final result = await restoreEngine.restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );

      expect(result.success, isFalse);
      expect(result.error?.type, RestoreErrorType.rollbackFailed);
      expect(preRestoreAtt.existsSync(), isTrue);
      expect(
        utf8.decode(preRestoreAtt.readAsBytesSync()),
        'untouched-bytes',
      );
      final markerFile = File(
        RestoreEngine.rollbackFailedMarkerPathForUser(tempDocsDir.path, userA),
      );
      expect(markerFile.existsSync(), isTrue);
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      expect(
        prefs.getBool(RestoreEngine.rollbackFailedFlagKey(userA)),
        isTrue,
      );
    });

    test(
        'E.3 Rollback-failed marker survives restart: blocks TaskEngine.initialize() and mutations, and blocks NotificationActionHandler',
        () async {
      final now = DateTime.now().toUtc();
      final backupTask = buildTask(
        id: 'rb-survives-task',
        notificationId: 7201,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      final backupPath = await createBackupForTasks(userA, [backupTask]);

      final restoreEngine = createRestoreEngine(
        forcePostCommitVerificationFailure: () {
          final backupsSubdir = Directory(p.join(tempDocsDir.path, 'backups'));
          if (backupsSubdir.existsSync()) {
            for (final entity in backupsSubdir.listSync()) {
              if (entity is File) entity.deleteSync();
            }
          }
          return true;
        },
      );
      final failedRes = await restoreEngine.restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(failedRes.error?.type, RestoreErrorType.rollbackFailed);

      // Fresh TaskEngine after simulated restart
      final engine = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: TestClock(now),
        scheduler: AndroidReminderScheduler(),
        customDocumentsDir: tempDocsDir,
      );

      await expectLater(
        Future.sync(() => engine.initialize()),
        throwsA(isA<RestoreRollbackFailedException>()),
      );
      await expectLater(
        Future.sync(() => engine.createTask(title: 'Blocked Create')),
        throwsA(isA<RestoreRollbackFailedException>()),
      );
      await expectLater(
        Future.sync(() => engine.updateTask(backupTask)),
        throwsA(isA<RestoreRollbackFailedException>()),
      );
      await expectLater(
        Future.sync(() => engine.toggleCompletion('rb-survives-task')),
        throwsA(isA<RestoreRollbackFailedException>()),
      );
      await expectLater(
        Future.sync(() => engine.deleteTask('rb-survives-task')),
        throwsA(isA<RestoreRollbackFailedException>()),
      );
      await expectLater(
        Future.sync(
          () => engine.snoozeTask('rb-survives-task', const Duration(minutes: 15)),
        ),
        throwsA(isA<RestoreRollbackFailedException>()),
      );

      // Background notification handler also returns restoreRollbackFailed
      final bgOutcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 7201,
          taskId: 'rb-survives-task',
          action: NotificationAction.done,
          payloadNotificationId: 7201,
        ),
      );
      expect(
        bgOutcome.status,
        BackgroundActionOutcomeStatus.restoreRollbackFailed,
      );
    });

    test(
        'E.4 Subsequent clean RestoreEngine.restoreFromBackup clears rollback-failed marker so TaskEngine.initialize() succeeds',
        () async {
      final now = DateTime.now().toUtc();
      final backupTask = buildTask(
        id: 'rb-clear-task',
        notificationId: 7301,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      final backupPath = await createBackupForTasks(userA, [backupTask]);

      // Persist rollback-failed marker + prefs flag
      final markerFile = File(
        RestoreEngine.rollbackFailedMarkerPathForUser(tempDocsDir.path, userA),
      );
      markerFile.writeAsStringSync(jsonEncode({
        'version': 1,
        'userId': userA,
        'error': 'Simulated prior rollback failure',
      }));
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(RestoreEngine.rollbackFailedFlagKey(userA), true);

      // Clean restore
      final cleanResult = await createRestoreEngine().restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(cleanResult.success, isTrue, reason: cleanResult.error?.toString());

      expect(markerFile.existsSync(), isFalse);
      await prefs.reload();
      expect(prefs.getBool(RestoreEngine.rollbackFailedFlagKey(userA)), isNull);

      final engine = TaskEngine(
        repository: SqliteTasksRepository(),
        clock: TestClock(now),
        scheduler: AndroidReminderScheduler(),
        customDocumentsDir: tempDocsDir,
      );
      await engine.initialize();
      expect(engine.getTaskById('rb-clear-task'), isNotNull);
    });

    test(
        'E.5 sync_outbox rows remain intact across Stage 3 failure and Stage 4 rollback',
        () async {
      final now = DateTime.now().toUtc();
      final backupTask = buildTask(
        id: 'rb-outbox-task',
        notificationId: 7401,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      final backupPath = await createBackupForTasks(userA, [backupTask]);

      final outboxRows = [
        {
          'id': 'outbox-1',
          'operationId': 'op-1',
          'userId': userA,
          'entityType': 'task',
          'entityId': 'local-task-1',
          'operation': 'upsert',
          'payload': '{"id":"local-task-1"}',
          'localVersion': 1,
          'createdAt': now.toIso8601String(),
          'attemptCount': 0,
          'status': 'pending',
        },
        {
          'id': 'outbox-2',
          'operationId': 'op-2',
          'userId': userA,
          'entityType': 'note',
          'entityId': 'local-note-1',
          'operation': 'delete',
          'payload': '{"id":"local-note-1"}',
          'localVersion': 1,
          'createdAt': now.toIso8601String(),
          'attemptCount': 0,
          'status': 'pending',
        },
      ];
      await seedSyncOutboxRows(outboxRows);

      // 1) Stage 3 failure (allocator throws inside transaction)
      final stage3FailEngine = createRestoreEngine(
        notificationIdAllocator: (_) =>
            throw StateError('Simulated Stage 3 failure'),
      );
      final stage3Res = await stage3FailEngine.restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(stage3Res.success, isFalse);
      final afterStage3 = await readSyncOutboxRows();
      expect(afterStage3.length, 2);
      expect(afterStage3.map((r) => r['id']).toList(), ['outbox-1', 'outbox-2']);

      // 2) Stage 4 rollback (verification failure triggers _rollbackRestore)
      final stage4FailEngine = createRestoreEngine(
        forcePostCommitVerificationFailure: () => true,
      );
      final stage4Res = await stage4FailEngine.restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(stage4Res.success, isFalse);
      expect(stage4Res.rolledBack, isTrue);
      final afterStage4 = await readSyncOutboxRows();
      expect(afterStage4.length, 2);
      expect(afterStage4.map((r) => r['id']).toList(), ['outbox-1', 'outbox-2']);
    });
  });
}
