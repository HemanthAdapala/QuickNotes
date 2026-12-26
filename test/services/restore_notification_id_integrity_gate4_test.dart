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
import 'package:quick_notes/services/backup/restore_engine.dart';
import 'package:quick_notes/services/backup/restore_result.dart';
import 'package:quick_notes/services/clock_service.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/notification_action_handler.dart';
import 'package:quick_notes/services/notification_id_manager.dart';
import 'package:quick_notes/services/session_manager.dart';
import 'package:quick_notes/services/task_engine.dart';

/// In-memory Android notification/AlarmManager MethodChannel harness for Gate 4.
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
}

/// Delegating repository that simulates `generateUniqueNotificationId()` failure.
class _FailingIdTasksRepository
    implements TasksRepository, ReservedNotificationIdRepository {
  final SqliteTasksRepository _delegate;
  final Object errorToThrow;

  _FailingIdTasksRepository(this._delegate, this.errorToThrow);

  @override
  Future<int> generateUniqueNotificationId() async {
    throw errorToThrow;
  }

  @override
  Future<Set<int>> getReservedNotificationIds() =>
      _delegate.getReservedNotificationIds();

  @override
  Future<int> deleteTask(String id) => _delegate.deleteTask(id);

  @override
  Future<int> emptyTrash() => _delegate.emptyTrash();

  @override
  Future<List<TaskItem>> getTasks() => _delegate.getTasks();

  @override
  Future<List<TaskItem>> getTasksForDate(DateTime date) =>
      _delegate.getTasksForDate(date);

  @override
  Future<List<TaskItem>> getTrashTasks() => _delegate.getTrashTasks();

  @override
  Future<int> insertTask(TaskItem task) => _delegate.insertTask(task);

  @override
  Future<int> restoreTask(String id) => _delegate.restoreTask(id);

  @override
  Future<int> trashTask(String id) => _delegate.trashTask(id);

  @override
  Future<int> updateTask(TaskItem task) => _delegate.updateTask(task);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const notificationsChannel =
      MethodChannel('dexterous.com/flutter/local_notifications');
  const pathProviderChannel =
      MethodChannel('plugins.flutter.io/path_provider');
  const secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  const userA = 'usr_gate4_account_a';
  const userB = 'usr_gate4_account_b';

  late Directory tempTestDir;
  late Directory tempBackupDir;
  late Directory tempDocsDir;
  late _MockAndroidPlatformHarness harness;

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
    String title = 'Gate 4 Task',
    String description = 'Gate 4 Description',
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

  Future<List<TaskItem>> readTasksForUser(String userId) async {
    final db = await DatabaseService.instance.database;
    final rows = await db.query(
      'tasks',
      where: 'userId = ?',
      whereArgs: [userId],
    );
    return rows.map(TaskItem.fromMap).toList();
  }

  Future<TaskItem?> readTaskById(String id) async {
    final db = await DatabaseService.instance.database;
    final rows = await db.query('tasks', where: 'id = ?', whereArgs: [id]);
    if (rows.isEmpty) return null;
    return TaskItem.fromMap(rows.first);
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
  }) {
    return RestoreEngine(
      dbService: DatabaseService.instance,
      sessionManager: SessionManager(),
      backupEngine: createBackupEngine(),
      notificationIdAllocator: notificationIdAllocator,
    );
  }

  TaskEngine createTaskEngine({
    ClockService? clock,
    TasksRepository? repository,
  }) {
    return TaskEngine(
      repository: repository ?? SqliteTasksRepository(),
      clock: clock ?? TestClock(DateTime.now().toUtc()),
      scheduler: AndroidReminderScheduler(),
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
    tempTestDir = Directory.systemTemp.createTempSync('qnb_gate4_test_');
    tempBackupDir = Directory(p.join(tempTestDir.path, 'backups'))
      ..createSync(recursive: true);
    tempDocsDir = Directory(p.join(tempTestDir.path, 'docs'))
      ..createSync(recursive: true);

    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    SharedPreferences.setMockInitialValues({});

    await resetAllToColdState();
    harness = _MockAndroidPlatformHarness();

    final secureStorageStore = <String, String>{};
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (call) async {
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

  group('Test Group 1 — Restore Allocation', () {
    test(
        '1.1 Restoring 1 task with active future reminder allocates valid non-zero notificationId in [1, 700000000]',
        () async {
      final now = DateTime.now().toUtc();
      final task = buildTask(
        id: 'g4-1-single',
        notificationId: 0,
        reminderTime: now.add(const Duration(hours: 3)),
      );
      final backupPath = await createBackupForTasks(userA, [task]);

      final restoreResult = await createRestoreEngine().restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(restoreResult.success, isTrue, reason: restoreResult.error?.message);

      final restored = await readTaskById('g4-1-single');
      expect(restored, isNotNull);
      expect(restored!.notificationId, greaterThanOrEqualTo(1));
      expect(
        restored.notificationId,
        lessThanOrEqualTo(NotificationIdManager.maxBaseId),
      );
    });

    test(
        '1.2 Restoring 5 active tasks allocates 5 unique non-zero IDs and TaskEngine schedules 5 distinct OS alarms',
        () async {
      final now = DateTime.now().toUtc();
      final tasks = List.generate(
        5,
        (i) => buildTask(
          id: 'g4-1-five-$i',
          // Intentionally seed colliding/zero IDs in backup payload.
          notificationId: i < 2 ? 0 : 77,
          title: 'Restored Task $i',
          reminderTime: now.add(Duration(hours: i + 1)),
        ),
      );
      final backupPath = await createBackupForTasks(userA, tasks);

      final restoreResult = await createRestoreEngine().restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(restoreResult.success, isTrue, reason: restoreResult.error?.message);

      final restoredTasks = await readTasksForUser(userA);
      expect(restoredTasks, hasLength(5));
      final ids = restoredTasks.map((t) => t.notificationId).toSet();
      expect(ids, hasLength(5));
      for (final id in ids) {
        expect(id, greaterThanOrEqualTo(1));
        expect(id, lessThanOrEqualTo(NotificationIdManager.maxBaseId));
      }

      final engine = createTaskEngine(clock: TestClock(now));
      await engine.initialize();
      await engine.reconcileAlarmsWithScheduler();

      expect(harness.alarmManagerTriggers.containsKey(0), isFalse);
      expect(harness.alarmManagerTriggers.keys.toSet(), equals(ids));
      await engine.dispose();
    });

    test(
        '1.3 Restoring multiple custom-interval recurring tasks yields disjoint base and horizon1/horizon2 IDs',
        () async {
      final now = DateTime.now().toUtc();
      final tasks = List.generate(
        3,
        (i) => buildTask(
          id: 'g4-1-rec-$i',
          notificationId: 99,
          title: 'Custom Recurrence $i',
          reminderTime: now.add(Duration(hours: i + 2)),
          isRecurring: true,
          recurrence: RecurrenceRule(
            type: RecurrenceType.daily,
            interval: 2 + i,
          ),
          recurringSeriesId: 'series-g4-$i',
        ),
      );
      final backupPath = await createBackupForTasks(userA, tasks);

      final restoreResult = await createRestoreEngine().restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(restoreResult.success, isTrue);

      final restoredTasks = await readTasksForUser(userA);
      expect(restoredTasks, hasLength(3));

      final allAssociatedIds = <int>{};
      for (final task in restoredTasks) {
        expect(task.notificationId, greaterThanOrEqualTo(1));
        expect(
          task.notificationId,
          lessThanOrEqualTo(NotificationIdManager.maxBaseId),
        );
        allAssociatedIds.addAll(
          NotificationIdManager.getAllAssociatedIds(task.notificationId),
        );
      }
      // 3 tasks * (base + horizon1 + horizon2) = 9 strictly disjoint IDs
      expect(allAssociatedIds, hasLength(9));

      final engine = createTaskEngine(clock: TestClock(now));
      await engine.initialize();

      expect(harness.alarmManagerTriggers.keys.toSet(), equals(allAssociatedIds));
      expect(harness.alarmManagerTriggers.containsKey(0), isFalse);
      await engine.dispose();
    });

    test(
        '1.4 Restoring tasks with reminders disabled allocates valid unique non-zero IDs and schedules 0 OS alarms',
        () async {
      final tasks = [
        buildTask(
          id: 'g4-1-off-1',
          notificationId: 0,
          reminderEnabled: false,
          reminderMode: ReminderMode.off,
        ),
        buildTask(
          id: 'g4-1-off-2',
          notificationId: 0,
          reminderEnabled: false,
          reminderMode: ReminderMode.off,
        ),
      ];
      final backupPath = await createBackupForTasks(userA, tasks);

      final restoreResult = await createRestoreEngine().restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(restoreResult.success, isTrue);

      final restored = await readTasksForUser(userA);
      expect(restored, hasLength(2));
      final ids = restored.map((t) => t.notificationId).toSet();
      expect(ids, hasLength(2));
      for (final id in ids) {
        expect(id, greaterThanOrEqualTo(1));
        expect(id, lessThanOrEqualTo(NotificationIdManager.maxBaseId));
      }

      final engine = createTaskEngine();
      await engine.initialize();
      expect(harness.alarmManagerTriggers, isEmpty);
      await engine.dispose();
    });
  });

  group('Test Group 2 — Cross-Account Safety', () {
    test(
        '2.1 Restoring Account B passes Account A IDs in usedIds, allocates distinct IDs for B, and leaves A untouched',
        () async {
      final now = DateTime.now().toUtc();
      // 1. Create Account B backup first while Account B is active, then clear B.
      final bTasks = [
        buildTask(
          id: 'g4-2-b1',
          userId: userB,
          notificationId: 101,
          reminderTime: now.add(const Duration(hours: 2)),
        ),
        buildTask(
          id: 'g4-2-b2',
          userId: userB,
          notificationId: 102,
          reminderTime: now.add(const Duration(hours: 3)),
        ),
      ];
      final backupBPath = await createBackupForTasks(userB, bTasks);

      // 2. Seed Account A with tasks having notificationIds 101 and 102.
      final aTasks = [
        buildTask(
          id: 'g4-2-a1',
          userId: userA,
          notificationId: 101,
          title: 'Account A Task 1',
          reminderTime: now.add(const Duration(hours: 4)),
        ),
        buildTask(
          id: 'g4-2-a2',
          userId: userA,
          notificationId: 102,
          title: 'Account A Task 2',
          reminderTime: now.add(const Duration(hours: 5)),
        ),
      ];
      await seedTasksInSqlite(aTasks);

      // 3. Switch to Account B and restore B's backup with an observing allocator.
      await initSession(userB);
      final observedUsedIdSnapshots = <Set<int>>[];
      var nextCandidate = 101;
      final restoreResult = await createRestoreEngine(
        notificationIdAllocator: (usedIds) {
          observedUsedIdSnapshots.add(Set<int>.from(usedIds));
          while (usedIds.contains(nextCandidate)) {
            nextCandidate++;
          }
          return nextCandidate;
        },
      ).restoreFromBackup(
        backupFilePath: backupBPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(restoreResult.success, isTrue, reason: restoreResult.error?.message);

      // Verify usedIds passed to allocator already contained Account A's 101 & 102.
      expect(observedUsedIdSnapshots, hasLength(2));
      expect(observedUsedIdSnapshots.first, containsAll(<int>[101, 102]));

      // Account B's restored tasks received IDs != 101 and != 102.
      final restoredB = await readTasksForUser(userB);
      expect(restoredB, hasLength(2));
      final bIds = restoredB.map((t) => t.notificationId).toSet();
      expect(bIds, hasLength(2));
      expect(bIds.contains(101), isFalse);
      expect(bIds.contains(102), isFalse);

      // Account A's records and notificationIds remain completely untouched.
      final persistedA = await readTasksForUser(userA);
      expect(persistedA, hasLength(2));
      expect(
        persistedA.firstWhere((t) => t.id == 'g4-2-a1').notificationId,
        101,
      );
      expect(
        persistedA.firstWhere((t) => t.id == 'g4-2-a2').notificationId,
        102,
      );
    });
  });

  group('Test Group 3 — TaskEngine Repair', () {
    test(
        '3.1 TaskEngine repairs notificationId 0 and negative notificationId (-42) in SQLite and schedules on repaired IDs',
        () async {
      final now = DateTime.now().toUtc();
      await initSession(userA);
      await seedTasksInSqlite([
        buildTask(
          id: 'g4-3-zero',
          notificationId: 0,
          reminderTime: now.add(const Duration(hours: 2)),
        ),
        buildTask(
          id: 'g4-3-neg',
          notificationId: -42,
          reminderTime: now.add(const Duration(hours: 3)),
        ),
      ]);

      final engine = createTaskEngine(clock: TestClock(now));
      await engine.initialize();

      final repairedZero = await readTaskById('g4-3-zero');
      final repairedNeg = await readTaskById('g4-3-neg');
      expect(repairedZero!.notificationId, greaterThanOrEqualTo(1));
      expect(
        repairedZero.notificationId,
        lessThanOrEqualTo(NotificationIdManager.maxBaseId),
      );
      expect(repairedNeg!.notificationId, greaterThanOrEqualTo(1));
      expect(
        repairedNeg.notificationId,
        lessThanOrEqualTo(NotificationIdManager.maxBaseId),
      );
      expect(repairedZero.notificationId, isNot(repairedNeg.notificationId));

      expect(harness.alarmManagerTriggers.containsKey(0), isFalse);
      expect(harness.alarmManagerTriggers.containsKey(-42), isFalse);
      expect(
        harness.alarmManagerTriggers.keys.toSet(),
        equals({repairedZero.notificationId, repairedNeg.notificationId}),
      );
      await engine.dispose();
    });

    test(
        '3.2 TaskEngine repairs same-account duplicates (505) and cross-account duplicate (606) while preserving task config',
        () async {
      final now = DateTime.now().toUtc();
      final reminder1 = now.add(const Duration(hours: 2));
      final reminder2 = now.add(const Duration(hours: 3));
      final reminder3 = now.add(const Duration(hours: 4));

      // Seed Account B with 606, and Account A with (505, 505, 606).
      await seedTasksInSqlite([
        buildTask(
          id: 'g4-3-b-606',
          userId: userB,
          notificationId: 606,
          title: 'B Task 606',
          reminderTime: reminder1,
        ),
        buildTask(
          id: 'g4-3-a-505-1',
          userId: userA,
          notificationId: 505,
          title: 'A Task 505 First',
          reminderTime: reminder1,
        ),
        buildTask(
          id: 'g4-3-a-505-2',
          userId: userA,
          notificationId: 505,
          title: 'A Task 505 Second',
          description: 'Preserved Description',
          reminderMode: ReminderMode.notification,
          reminderTime: reminder2,
        ),
        buildTask(
          id: 'g4-3-a-606',
          userId: userA,
          notificationId: 606,
          title: 'A Task 606 Cross-Account',
          description: 'Preserved Cross Description',
          reminderTime: reminder3,
        ),
      ]);

      await initSession(userA);
      final engine = createTaskEngine(clock: TestClock(now));
      await engine.initialize();

      final a1 = await readTaskById('g4-3-a-505-1');
      final a2 = await readTaskById('g4-3-a-505-2');
      final a3 = await readTaskById('g4-3-a-606');
      final b1 = await readTaskById('g4-3-b-606');

      // Account B's 606 remains untouched.
      expect(b1!.notificationId, 606);

      // Account A's 606 was repaired away from 606; one of A's 505 tasks was repaired away from 505.
      expect(a3!.notificationId, isNot(606));
      expect(a3.notificationId, greaterThanOrEqualTo(1));
      expect({a1!.notificationId, a2!.notificationId}, hasLength(2));
      expect(a1.notificationId, greaterThanOrEqualTo(1));
      expect(a2.notificationId, greaterThanOrEqualTo(1));

      // All 4 tasks now have strictly unique IDs.
      expect(
        {
          a1.notificationId,
          a2.notificationId,
          a3.notificationId,
          b1.notificationId,
        },
        hasLength(4),
      );

      // Identity and reminder configuration preserved on repaired tasks.
      expect(a2.title, 'A Task 505 Second');
      expect(a2.description, 'Preserved Description');
      expect(a2.reminderMode, ReminderMode.notification);
      expect(a2.reminderEnabled, isTrue);
      expect(
        a2.reminderTime!.millisecondsSinceEpoch,
        reminder2.millisecondsSinceEpoch,
      );
      expect(a3.title, 'A Task 606 Cross-Account');
      expect(a3.description, 'Preserved Cross Description');
      expect(a3.reminderMode, ReminderMode.alarm);

      await engine.dispose();
    });

    test(
        '3.3 TaskEngine repairs duplicate IDs on custom-interval recurring tasks with disjoint horizon1/horizon2 IDs',
        () async {
      final now = DateTime.now().toUtc();
      await initSession(userA);
      await seedTasksInSqlite([
        buildTask(
          id: 'g4-3-rec-1',
          notificationId: 808,
          reminderTime: now.add(const Duration(hours: 2)),
          isRecurring: true,
          recurrence: const RecurrenceRule(type: RecurrenceType.daily, interval: 3),
          recurringSeriesId: 's-808-1',
        ),
        buildTask(
          id: 'g4-3-rec-2',
          notificationId: 808,
          reminderTime: now.add(const Duration(hours: 4)),
          isRecurring: true,
          recurrence: const RecurrenceRule(type: RecurrenceType.weekly, interval: 2),
          recurringSeriesId: 's-808-2',
        ),
      ]);

      final engine = createTaskEngine(clock: TestClock(now));
      await engine.initialize();

      final r1 = await readTaskById('g4-3-rec-1');
      final r2 = await readTaskById('g4-3-rec-2');
      expect(r1!.notificationId, isNot(r2!.notificationId));

      final allIds = <int>{
        ...NotificationIdManager.getAllAssociatedIds(r1.notificationId),
        ...NotificationIdManager.getAllAssociatedIds(r2.notificationId),
      };
      expect(allIds, hasLength(6));
      expect(harness.alarmManagerTriggers.keys.toSet(), equals(allIds));
      await engine.dispose();
    });
  });

  group('Test Group 4 — Regression', () {
    test(
        '4.1 createTask, updateTask, delete/complete cancel isolation, snoozeTask, background Snooze+Done, daily/custom recurrence, and Gate 1 exact-alarm denial work on restored tasks',
        () async {
      final baseNow = DateTime.now().toUtc();
      final seedTasks = [
        buildTask(
          id: 'g4-4-upd',
          notificationId: 11,
          title: 'Updatable Restored',
          reminderTime: baseNow.add(const Duration(hours: 2)),
        ),
        buildTask(
          id: 'g4-4-del',
          notificationId: 12,
          title: 'Deletable Restored',
          reminderTime: baseNow.add(const Duration(hours: 3)),
        ),
        buildTask(
          id: 'g4-4-keep',
          notificationId: 13,
          title: 'Keep Intact Restored',
          reminderTime: baseNow.add(const Duration(hours: 4)),
        ),
        buildTask(
          id: 'g4-4-snooze',
          notificationId: 14,
          title: 'Snooze Restored',
          reminderTime: baseNow.add(const Duration(hours: 5)),
        ),
        buildTask(
          id: 'g4-4-daily',
          notificationId: 15,
          title: 'Daily Restored',
          dueDate: baseNow.add(const Duration(days: 1, hours: 1)),
          reminderTime: baseNow.add(const Duration(days: 1, hours: 1)),
          isRecurring: true,
          recurrence: const RecurrenceRule(type: RecurrenceType.daily, interval: 1),
          recurringSeriesId: 's-g4-daily',
        ),
        buildTask(
          id: 'g4-4-custom',
          notificationId: 16,
          title: 'Custom Interval Restored',
          reminderTime: baseNow.add(const Duration(hours: 6)),
          isRecurring: true,
          recurrence: const RecurrenceRule(type: RecurrenceType.daily, interval: 3),
          recurringSeriesId: 's-g4-custom',
        ),
      ];

      final backupPath = await createBackupForTasks(userA, seedTasks);
      final restoreResult = await createRestoreEngine().restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(restoreResult.success, isTrue);

      final engine = createTaskEngine(clock: TestClock(baseNow));
      await engine.initialize();

      // 1. createTask alongside restored tasks
      final created = await engine.createTask(
        title: 'Newly Created',
        dueDate: baseNow.add(const Duration(hours: 7)),
        reminderTime: baseNow.add(const Duration(hours: 7)),
        reminderMode: ReminderMode.alarm,
      );
      expect(created.notificationId, greaterThanOrEqualTo(1));
      expect(harness.alarmManagerTriggers.containsKey(created.notificationId), isTrue);

      // 2. updateTask on a restored task
      final updTask = (await readTaskById('g4-4-upd'))!;
      final newTime = baseNow.add(const Duration(hours: 8));
      await engine.updateTask(updTask.copyWith(reminderTime: newTime));
      expect(
        DateTime.parse(
          harness.alarmManagerTriggers[updTask.notificationId]!['scheduledDateTimeISO8601']
              as String,
        ).toUtc().millisecondsSinceEpoch,
        newTime.millisecondsSinceEpoch,
      );

      // 3. deleteTask cancels only its own ID and leaves other restored tasks intact
      final delTask = (await readTaskById('g4-4-del'))!;
      final keepTask = (await readTaskById('g4-4-keep'))!;
      await engine.deleteTask(delTask.id);
      expect(harness.alarmManagerTriggers.containsKey(delTask.notificationId), isFalse);
      expect(harness.alarmManagerTriggers.containsKey(keepTask.notificationId), isTrue);

      // 4. snoozeTask on a restored task
      final snzTask = (await readTaskById('g4-4-snooze'))!;
      await engine.snoozeTask(snzTask.id, const Duration(minutes: 15));
      expect(
        DateTime.parse(
          harness.alarmManagerTriggers[snzTask.notificationId]!['scheduledDateTimeISO8601']
              as String,
        ).toUtc().millisecondsSinceEpoch,
        baseNow.add(const Duration(minutes: 15)).millisecondsSinceEpoch,
      );

      // 5. Daily Gate 3A.3 tomorrow-from-now & Custom recurrence horizon IDs
      final dailyTask = (await readTaskById('g4-4-daily'))!;
      expect(
        harness.alarmManagerTriggers[dailyTask.notificationId]!['matchDateTimeComponents'],
        isNull,
      );
      final customTask = (await readTaskById('g4-4-custom'))!;
      for (final id in NotificationIdManager.getAllAssociatedIds(customTask.notificationId)) {
        expect(harness.alarmManagerTriggers.containsKey(id), isTrue);
      }

      // 6. Background Snooze + Mark Done on restored tasks
      await engine.dispose();
      NotificationActionHandler.clockOverride = TestClock(baseNow);
      notificationTapBackground(
        NotificationResponse(
          notificationResponseType:
              NotificationResponseType.selectedNotificationAction,
          id: keepTask.notificationId,
          actionId: 'action_snooze',
          payload: NotificationPayload(
            taskId: keepTask.id,
            action: NotificationAction.snooze,
            userId: userA,
          ).jsonEncodePayload(),
        ),
      );
      await NotificationActionHandler.lastBackgroundFuture!;
      expect(
        NotificationActionHandler.lastBackgroundStatus,
        BackgroundActionOutcomeStatus.executed,
      );

      notificationTapBackground(
        NotificationResponse(
          notificationResponseType:
              NotificationResponseType.selectedNotificationAction,
          id: updTask.notificationId,
          actionId: 'action_done',
          payload: NotificationPayload(
            taskId: updTask.id,
            action: NotificationAction.done,
            userId: userA,
          ).jsonEncodePayload(),
        ),
      );
      await NotificationActionHandler.lastBackgroundFuture!;
      expect(
        NotificationActionHandler.lastBackgroundStatus,
        BackgroundActionOutcomeStatus.executed,
      );
      expect((await readTaskById(updTask.id))!.completed, isTrue);
      expect(harness.alarmManagerTriggers.containsKey(updTask.notificationId), isFalse);

      // 7. Gate 1 exact-alarm denial -> TaskStatus.waiting, zero inexact fallback
      harness.exactAlarmsAllowed = false;
      final engineDenied = createTaskEngine(clock: TestClock(baseNow));
      await engineDenied.initialize();
      final deniedKeep = (await readTaskById(keepTask.id))!;
      expect(deniedKeep.status, TaskStatus.waiting);
      expect(harness.alarmManagerTriggers.containsKey(keepTask.notificationId), isFalse);
      await engineDenied.dispose();
    });
  });

  group('Test Group 5 — Failure Handling', () {
    test(
        '5.1 RestoreEngine allocation failure (throwing, 0, or duplicate ID) returns databaseRestoreFailed with zero partial commit',
        () async {
      final now = DateTime.now().toUtc();
      // Create backup containing 2 tasks.
      final backupTasks = [
        buildTask(
          id: 'g4-5-bak-1',
          notificationId: 10,
          reminderTime: now.add(const Duration(hours: 2)),
        ),
        buildTask(
          id: 'g4-5-bak-2',
          notificationId: 20,
          reminderTime: now.add(const Duration(hours: 3)),
        ),
      ];
      final backupPath = await createBackupForTasks(userA, backupTasks);

      // Seed pre-restore tasks in SQLite that must survive any failed restore.
      final preRestoreTask = buildTask(
        id: 'g4-5-pre',
        notificationId: 333,
        title: 'Pre-Restore Survivor',
        reminderTime: now.add(const Duration(hours: 5)),
      );
      await seedTasksInSqlite([preRestoreTask]);

      // Case A: Allocator throws StateError
      final failThrow = await createRestoreEngine(
        notificationIdAllocator: (_) => throw StateError('boom'),
      ).restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(failThrow.success, isFalse);
      expect(failThrow.error?.type, RestoreErrorType.databaseRestoreFailed);
      var currentTasks = await readTasksForUser(userA);
      expect(currentTasks.map((t) => t.id), equals(['g4-5-pre']));
      expect(currentTasks.first.notificationId, 333);

      // Case B: Allocator returns 0
      final failZero = await createRestoreEngine(
        notificationIdAllocator: (_) => 0,
      ).restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(failZero.success, isFalse);
      expect(failZero.error?.type, RestoreErrorType.databaseRestoreFailed);
      currentTasks = await readTasksForUser(userA);
      expect(currentTasks.map((t) => t.id), equals(['g4-5-pre']));

      // Case C: Allocator returns duplicate ID on second task
      var calls = 0;
      final failDup = await createRestoreEngine(
        notificationIdAllocator: (_) {
          calls++;
          return 444;
        },
      ).restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(calls, greaterThanOrEqualTo(2));
      expect(failDup.success, isFalse);
      expect(failDup.error?.type, RestoreErrorType.databaseRestoreFailed);
      currentTasks = await readTasksForUser(userA);
      expect(currentTasks.map((t) => t.id), equals(['g4-5-pre']));
    });

    test(
        '5.2 TaskEngine repair failure fails closed: never schedules id == 0, downgrades scheduled -> waiting, and sets platformFailure',
        () async {
      final now = DateTime.now().toUtc();
      await initSession(userA);
      await seedTasksInSqlite([
        buildTask(
          id: 'g4-5-unrepairable',
          notificationId: 0,
          status: TaskStatus.scheduled,
          reminderTime: now.add(const Duration(hours: 2)),
        ),
      ]);

      final failingRepo = _FailingIdTasksRepository(
        SqliteTasksRepository(),
        StateError('DB ID allocation failed'),
      );
      final engine = createTaskEngine(
        clock: TestClock(now),
        repository: failingRepo,
      );
      await engine.initialize();

      // Never called zonedSchedule with id == 0
      final zonedCalls = harness.methodCalls
          .where((c) => c.method == 'zonedSchedule')
          .toList();
      expect(zonedCalls, isEmpty);
      expect(harness.alarmManagerTriggers.containsKey(0), isFalse);

      // Downgraded scheduled -> waiting and set platformFailure
      final persisted = await readTaskById('g4-5-unrepairable');
      expect(persisted!.status, TaskStatus.waiting);
      expect(
        engine.lastScheduleResult?.status,
        ReminderScheduleStatus.platformFailure,
      );

      await engine.dispose();
    });
  });
}
