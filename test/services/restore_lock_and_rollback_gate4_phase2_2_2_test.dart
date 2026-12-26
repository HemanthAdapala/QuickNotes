import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:quick_notes/models/note.dart';
import 'package:quick_notes/models/notification_action.dart';
import 'package:quick_notes/models/notification_payload.dart';
import 'package:quick_notes/models/recurrence_rule.dart';
import 'package:quick_notes/models/reminder_mode.dart';
import 'package:quick_notes/models/reminder_schedule_result.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/models/task_item.dart';
import 'package:quick_notes/models/task_status.dart';
import 'package:quick_notes/providers/tasks_provider.dart';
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

/// Spy TasksRepository that records whether BackupOperationLock was held during mutations.
class _LockObservingTasksRepository extends SqliteTasksRepository {
  bool? lockHeldDuringUpdate;
  String? operationDuringUpdate;

  _LockObservingTasksRepository({super.dbService});

  @override
  Future<int> updateTask(TaskItem task) async {
    lockHeldDuringUpdate = BackupOperationLock().isLocked;
    operationDuringUpdate = BackupOperationLock().currentOperation;
    return super.updateTask(task);
  }
}

/// Throwing TasksRepository double for lock-release tests.
class _ThrowingTasksRepository extends SqliteTasksRepository {
  @override
  Future<int> updateTask(TaskItem task) async {
    throw StateError('Simulated SQLite updateTask failure');
  }
}

/// Spy scheduler that records whether BackupOperationLock was held during alarm scheduling.
class _LockObservingScheduler implements DetailedReminderScheduler {
  final AndroidReminderScheduler _delegate;
  bool? lockHeldDuringSchedule;
  bool? lockHeldDuringCancel;

  _LockObservingScheduler(this._delegate);

  @override
  Future<void> initialize() => _delegate.initialize();

  @override
  Future<bool> scheduleReminder(TaskItem task) {
    lockHeldDuringSchedule = BackupOperationLock().isLocked;
    return _delegate.scheduleReminder(task);
  }

  @override
  Future<void> cancelReminder(int notificationId) {
    lockHeldDuringCancel = BackupOperationLock().isLocked;
    return _delegate.cancelReminder(notificationId);
  }

  @override
  Future<List<int>> getPendingNotificationIds() =>
      _delegate.getPendingNotificationIds();

  @override
  Future<ReminderScheduleResult> scheduleReminderDetailed(
    TaskItem task, {
    bool preserveExistingOnFailure = false,
  }) {
    lockHeldDuringSchedule = BackupOperationLock().isLocked;
    return _delegate.scheduleReminderDetailed(
      task,
      preserveExistingOnFailure: preserveExistingOnFailure,
    );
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

/// SharedPreferencesStorePlatform wrapper that fails `remove()` for a target key.
class _FailingRemoveSharedPreferencesStore
    extends SharedPreferencesStorePlatform {
  final SharedPreferencesStorePlatform _delegate;
  final String failingKey;

  _FailingRemoveSharedPreferencesStore(this._delegate, this.failingKey);

  @override
  Future<bool> clear() => _delegate.clear();

  @override
  Future<Map<String, Object>> getAll() => _delegate.getAll();

  @override
  Future<bool> remove(String key) async {
    if (key == failingKey || key == 'flutter.$failingKey') {
      return false;
    }
    return _delegate.remove(key);
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) =>
      _delegate.setValue(valueType, key, value);
}

/// Top-level isolate entrypoint for Group B.1 cross-isolate lock contention.
Future<void> _spawnedLockOwnerIsolate(List<dynamic> args) async {
  final SendPort replyPort = args[0] as SendPort;
  final String lockFilePath = args[1] as String;
  final String userId = args[2] as String;

  final commandPort = ReceivePort();
  final lock = BackupOperationLock();
  final acquired = await lock.acquire(
    operation: 'manual_restore',
    userId: userId,
    lockFile: File(lockFilePath),
  );
  replyPort.send(<String, dynamic>{
    'event': 'acquired',
    'acquired': acquired,
    'commandPort': commandPort.sendPort,
  });

  await for (final msg in commandPort) {
    if (msg == 'release') {
      await lock.release();
      replyPort.send(<String, dynamic>{'event': 'released'});
      commandPort.close();
      break;
    }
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

  const userA = 'usr_gate4_p222_a';
  const userB = 'usr_gate4_p222_b';

  late Directory tempTestDir;
  late Directory tempBackupDir;
  late Directory tempDocsDir;
  late _MockAndroidPlatformHarness harness;
  Object? pathProviderException;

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
    String title = 'Gate 4 Phase 2.2.2 Task',
    String description = 'Gate 4 Phase 2.2.2 Description',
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

  Future<void> seedNotesInSqlite(List<Note> notes) async {
    final db = await DatabaseService.instance.database;
    for (final note in notes) {
      await db.insert(
        'notes',
        note.toMap(),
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
  }) {
    final basePath =
        RestoreEngine.recoveryJournalPathForUser(tempDocsDir.path, fileUserId);
    final file = File(basePath);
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

  File writeRollbackMarker({
    required String fileUserId,
    String? payloadUserId,
    String? safetySnapshotPath,
    String? rawContents,
  }) {
    final path = RestoreEngine.rollbackFailedMarkerPathForUser(
      tempDocsDir.path,
      fileUserId,
    );
    final file = File(path);
    file.parent.createSync(recursive: true);
    if (rawContents != null) {
      file.writeAsStringSync(rawContents);
    } else {
      file.writeAsStringSync(jsonEncode({
        'version': 1,
        'userId': payloadUserId ?? fileUserId,
        'safetySnapshotPath': safetySnapshotPath,
        'attachmentRollbackWorkspacePath': null,
        'oldBaseNotificationIds': <int>[],
        'oldAllAssociatedIds': <int>[],
        'failureReason': 'Simulated rollback failure',
        'createdAt': DateTime.now().toUtc().toIso8601String(),
      }));
    }
    return file;
  }

  Future<void> setRollbackFailedFlag(String userId, bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(RestoreEngine.rollbackFailedFlagKey(userId), value);
  }

  Future<bool?> getRollbackFailedFlag(String userId) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return prefs.getBool(RestoreEngine.rollbackFailedFlagKey(userId));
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
    List<Note> notes = const [],
    bool clearUserDataAfterBackup = true,
  }) async {
    await initSession(userId);
    await seedTasksInSqlite(tasks);
    if (notes.isNotEmpty) {
      await seedNotesInSqlite(notes);
    }
    final backupResult = await createBackupEngine().createBackup(
      customBackupDir: tempBackupDir,
      customDocumentsDir: tempDocsDir,
    );
    expect(backupResult.success, isTrue, reason: backupResult.error?.toString());
    if (clearUserDataAfterBackup) {
      final db = await DatabaseService.instance.database;
      await db.delete('tasks', where: 'userId = ?', whereArgs: [userId]);
      await db.delete('notes', where: 'userId = ?', whereArgs: [userId]);
      await db.delete('sync_outbox');
    }
    return backupResult.filePath!;
  }

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    tempTestDir =
        Directory.systemTemp.createTempSync('qnb_gate4_p222_test_');
    tempBackupDir = Directory(p.join(tempTestDir.path, 'backups'))
      ..createSync(recursive: true);
    tempDocsDir = Directory(p.join(tempTestDir.path, 'docs'))
      ..createSync(recursive: true);

    pathProviderException = null;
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
      if (pathProviderException != null) {
        throw pathProviderException!;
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

  group('Group A — Background Lock Safety', () {
    test(
        'A.1 lock.acquire() returns false when BackupOperationLock is held (production customDocumentsDirOverride=null) -> Mark Done and Snooze return restoreInProgress without mutating SQLite or alarms',
        () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      NotificationActionHandler.customDocumentsDirOverride = null;
      BackupOperationLock().setCustomLockFile(null);
      await initSession(userA);

      final task = buildTask(
        id: 'bg-lock-a1',
        notificationId: 3001,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([task]);
      harness.seedPendingAlarm(3001);

      final lock = BackupOperationLock();
      final acquired = await lock.acquire(
        operation: 'manual_restore',
        userId: userA,
      );
      expect(acquired, isTrue);

      final doneOutcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 3001,
          taskId: task.id,
          action: NotificationAction.done,
          payloadNotificationId: 3001,
        ),
      );
      expect(doneOutcome.status, BackgroundActionOutcomeStatus.restoreInProgress);

      final snoozeOutcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 3001,
          taskId: task.id,
          action: NotificationAction.snooze,
          payloadNotificationId: 3001,
        ),
      );
      expect(
          snoozeOutcome.status, BackgroundActionOutcomeStatus.restoreInProgress);

      final persisted = await readTaskById(task.id);
      expect(persisted, isNotNull);
      expect(persisted!.completed, isFalse);
      expect(persisted.status, TaskStatus.scheduled);
      expect(harness.alarmManagerTriggers.containsKey(3001), isTrue);

      await lock.release();
    });

    test(
        'A.2 path_provider throwing MissingPluginException, UnimplementedError, or PlatformException during lock.acquire() fails closed (databaseFailure) without executing Mark Done or Snooze',
        () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      NotificationActionHandler.customDocumentsDirOverride = null;
      BackupOperationLock().setCustomLockFile(null);
      await initSession(userA);

      final task = buildTask(
        id: 'bg-lock-a2',
        notificationId: 3002,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([task]);
      harness.seedPendingAlarm(3002);

      final exceptions = <Object>[
        MissingPluginException('No path_provider in background'),
        UnimplementedError('getApplicationDocumentsDirectory unimplemented'),
        PlatformException(code: 'io_error', message: 'Disk unavailable'),
      ];

      for (final err in exceptions) {
        pathProviderException = err;
        for (final action in [
          NotificationAction.done,
          NotificationAction.snooze,
        ]) {
          final outcome = await NotificationActionHandler
              .handleBackgroundResponseWithOutcome(
            buildResponse(
              id: 3002,
              taskId: task.id,
              action: action,
              payloadNotificationId: 3002,
            ),
          );
          expect(
            outcome.status,
            BackgroundActionOutcomeStatus.databaseFailure,
            reason: 'Expected fail-closed databaseFailure for $err ($action)',
          );
        }
      }

      final persisted = await readTaskById(task.id);
      expect(persisted!.completed, isFalse);
      expect(persisted.status, TaskStatus.scheduled);
      expect(harness.alarmManagerTriggers.containsKey(3002), isTrue);
      expect(BackupOperationLock().isLocked, isFalse);
    });

    test(
        'A.3 Lock remains held through task mutation & alarm scheduling and releases after success and after repository exceptions',
        () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      await initSession(userA);

      final task = buildTask(
        id: 'bg-lock-a3',
        notificationId: 3003,
        reminderTime: now.add(const Duration(hours: 1)),
      );
      await seedTasksInSqlite([task]);
      harness.seedPendingAlarm(3003);

      final observingRepo =
          _LockObservingTasksRepository(dbService: DatabaseService.instance);
      final observingScheduler =
          _LockObservingScheduler(AndroidReminderScheduler());
      NotificationActionHandler.repositoryFactoryOverride = () => observingRepo;
      NotificationActionHandler.schedulerFactoryOverride =
          () => observingScheduler;

      // 1) Success path (Snooze mutates task AND schedules alarm)
      final snoozeOutcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 3003,
          taskId: task.id,
          action: NotificationAction.snooze,
          payloadNotificationId: 3003,
        ),
      );
      expect(snoozeOutcome.status, BackgroundActionOutcomeStatus.executed);
      expect(observingRepo.lockHeldDuringUpdate, isTrue);
      expect(
        observingRepo.operationDuringUpdate,
        'background_notification_action',
      );
      expect(observingScheduler.lockHeldDuringSchedule, isTrue);
      expect(BackupOperationLock().isLocked, isFalse);
      expect(await BackupOperationLock().isLockedGlobally(), isFalse);

      // 2) Exception path (repository throws during updateTask)
      NotificationActionHandler.repositoryFactoryOverride =
          () => _ThrowingTasksRepository();
      final failOutcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 3003,
          taskId: task.id,
          action: NotificationAction.done,
          payloadNotificationId: 3003,
        ),
      );
      expect(failOutcome.status, BackgroundActionOutcomeStatus.unexpectedError);
      expect(BackupOperationLock().isLocked, isFalse);
      expect(await BackupOperationLock().isLockedGlobally(), isFalse);
    });
  });

  group('Group B — Cross-Isolate & Process Lock Safety', () {
    test(
        'B.1 Real Isolate.spawn contending for the same BackupOperationLock lock file enforces mutual exclusion and non-owner release safety',
        () async {
      final lockFile = File(p.join(tempTestDir.path, 'cross_isolate.lock'));
      BackupOperationLock().setCustomLockFile(lockFile);

      final receivePort = ReceivePort();
      final events = StreamIterator<dynamic>(receivePort);

      final isolate = await Isolate.spawn(
        _spawnedLockOwnerIsolate,
        [receivePort.sendPort, lockFile.path, userA],
      );

      expect(await events.moveNext(), isTrue);
      final acquiredMsg = Map<String, dynamic>.from(events.current as Map);
      expect(acquiredMsg['event'], 'acquired');
      expect(acquiredMsg['acquired'], isTrue);
      final SendPort commandPort = acquiredMsg['commandPort'] as SendPort;

      final mainLock = BackupOperationLock();
      expect(await mainLock.isLockedGlobally(), isTrue);
      expect(
        await mainLock.acquire(operation: 'bg_action', userId: userA),
        isFalse,
      );

      // Losing isolate calling release() must be a safe no-op and must NOT drop owner lock.
      await mainLock.release();
      expect(await mainLock.isLockedGlobally(), isTrue);
      expect(
        await mainLock.acquire(operation: 'bg_action', userId: userA),
        isFalse,
      );

      // Instruct owner isolate to release cleanly.
      commandPort.send('release');
      expect(await events.moveNext(), isTrue);
      final releasedMsg = Map<String, dynamic>.from(events.current as Map);
      expect(releasedMsg['event'], 'released');

      expect(await mainLock.isLockedGlobally(), isFalse);
      expect(
        await mainLock.acquire(operation: 'bg_action', userId: userA),
        isTrue,
      );
      await mainLock.release();

      await events.cancel();
      receivePort.close();
      isolate.kill(priority: Isolate.immediate);
    });

    test(
        'B.2 Real OS child process holding FileLock.exclusive blocks BackupOperationLock until child exits',
        () async {
      final lockFile = File(p.join(tempTestDir.path, 'cross_process.lock'));
      BackupOperationLock().setCustomLockFile(lockFile);

      final helperScript = File(p.join(tempTestDir.path, 'hold_lock.dart'));
      helperScript.writeAsStringSync('''
import 'dart:io';
Future<void> main(List<String> args) async {
  final file = File(args[0]);
  if (!file.existsSync()) {
    file.createSync(recursive: true);
  }
  final raf = file.openSync(mode: FileMode.write);
  raf.lockSync(FileLock.exclusive);
  stdout.writeln('LOCKED');
  await stdout.flush();
  await stdin.drain<void>();
}
''');

      final dartExe = () {
        var dir = File(Platform.resolvedExecutable).parent;
        for (var i = 0; i < 6; i++) {
          final candidate = File(p.join(
            dir.path,
            'dart-sdk',
            'bin',
            Platform.isWindows ? 'dart.exe' : 'dart',
          ));
          if (candidate.existsSync()) return candidate.path;
          dir = dir.parent;
        }
        return Platform.isWindows ? 'dart.exe' : 'dart';
      }();
      final process = await Process.start(
        dartExe,
        [helperScript.path, lockFile.path],
      );

      final ready = await process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .firstWhere((line) => line.trim() == 'LOCKED')
          .timeout(const Duration(seconds: 10));
      expect(ready, 'LOCKED');

      final lock = BackupOperationLock();
      expect(await lock.isLockedGlobally(), isTrue);
      expect(
        await lock.acquire(operation: 'manual_restore', userId: userA),
        isFalse,
      );

      process.kill();
      await process.exitCode;

      expect(await lock.isLockedGlobally(), isFalse);
      expect(
        await lock.acquire(operation: 'manual_restore', userId: userA),
        isTrue,
      );
      await lock.release();
    });
  });

  group('Group C — TaskEngine Lock Protection', () {
    test(
        'C.1 Foreground createTask, updateTask, toggleCompletion, deleteTask, snoozeTask throw RestoreInProgressException when BackupOperationLock is held',
        () async {
      final now = DateTime.now().toUtc();
      await initSession(userA);
      final existing = buildTask(
        id: 'fg-lock-c1',
        notificationId: 4001,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([existing]);

      final engine = TaskEngine(
        repository: SqliteTasksRepository(dbService: DatabaseService.instance),
        clock: TestClock(now),
        scheduler: AndroidReminderScheduler(),
        backupLock: BackupOperationLock(),
        customDocumentsDir: tempDocsDir,
      );
      await engine.initialize();

      final acquired = await BackupOperationLock().acquire(
        operation: 'manual_restore',
        userId: userA,
      );
      expect(acquired, isTrue);

      expect(
        () => engine.createTask(
          task: buildTask(id: 'fg-lock-c1-new', notificationId: 4002),
        ),
        throwsA(isA<RestoreInProgressException>()),
      );
      expect(
        () => engine.updateTask(existing.copyWith(title: 'Updated')),
        throwsA(isA<RestoreInProgressException>()),
      );
      expect(
        () => engine.toggleCompletion(existing.id),
        throwsA(isA<RestoreInProgressException>()),
      );
      expect(
        () => engine.deleteTask(existing.id),
        throwsA(isA<RestoreInProgressException>()),
      );
      expect(
        () => engine.snoozeTask(existing.id, const Duration(minutes: 15)),
        throwsA(isA<RestoreInProgressException>()),
      );

      await BackupOperationLock().release();
      engine.dispose();
    });

    test(
        'C.2 initializeForBackground() throws RestoreRollbackFailedException when rollback marker exists and RestoreRecoveryException when pending recovery journal exists',
        () async {
      await initSession(userA);

      // 1) Rollback marker present
      final markerFile = writeRollbackMarker(fileUserId: userA);
      final engine1 = TaskEngine(
        repository: SqliteTasksRepository(dbService: DatabaseService.instance),
        clock: TestClock(DateTime.now().toUtc()),
        scheduler: AndroidReminderScheduler(),
        backupLock: BackupOperationLock(),
        customDocumentsDir: tempDocsDir,
      );
      await expectLater(
        engine1.initializeForBackground(),
        throwsA(isA<RestoreRollbackFailedException>()),
      );
      engine1.dispose();
      markerFile.deleteSync();

      // 2) Pending recovery journal present
      writeRecoveryJournal(fileUserId: userA);
      final engine2 = TaskEngine(
        repository: SqliteTasksRepository(dbService: DatabaseService.instance),
        clock: TestClock(DateTime.now().toUtc()),
        scheduler: AndroidReminderScheduler(),
        backupLock: BackupOperationLock(),
        customDocumentsDir: tempDocsDir,
      );
      await expectLater(
        engine2.initializeForBackground(),
        throwsA(isA<RestoreRecoveryException>()),
      );
      engine2.dispose();
    });

    test(
        'C.3 reconcileTaskStates() and reconcileAlarmsWithScheduler() skip safely when lock is held',
        () async {
      final now = DateTime.now().toUtc();
      await initSession(userA);

      final futureTask = buildTask(
        id: 'fg-lock-c3',
        notificationId: 4003,
        reminderTime: now.add(const Duration(hours: 3)),
      );
      await seedTasksInSqlite([futureTask]);

      final clock = TestClock(now);
      final engine = TaskEngine(
        repository: SqliteTasksRepository(dbService: DatabaseService.instance),
        clock: clock,
        scheduler: AndroidReminderScheduler(),
        backupLock: BackupOperationLock(),
        customDocumentsDir: tempDocsDir,
      );
      await engine.initialize();

      // Clear alarm triggers and advance clock past reminderTime to force work if not skipped.
      harness.alarmManagerTriggers.clear();
      harness.scheduledNotificationsCache.clear();
      clock.setTime(now.add(const Duration(hours: 4)));

      final acquired = await BackupOperationLock().acquire(
        operation: 'manual_restore',
        userId: userA,
      );
      expect(acquired, isTrue);

      final reconciled = await engine.reconcileTaskStates();
      expect(reconciled.single.status, TaskStatus.scheduled);
      final fromDb = await readTaskById(futureTask.id);
      expect(fromDb!.status, TaskStatus.scheduled);

      await engine.reconcileAlarmsWithScheduler();
      expect(harness.alarmManagerTriggers.containsKey(4003), isFalse);

      await BackupOperationLock().release();
      engine.dispose();
    });

    test(
        'C.4 BackupOperationLock.runWithRestoreCompletionCallback allows TaskEngine.reloadFromRepository() and TasksProvider.refresh() without deadlock while keeping the lock held',
        () async {
      final now = DateTime.now().toUtc();
      await initSession(userA);
      final initialTask = buildTask(
        id: 'fg-lock-c4',
        notificationId: 4004,
        title: 'Before Restore',
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([initialTask]);

      final engine = TaskEngine(
        repository: SqliteTasksRepository(dbService: DatabaseService.instance),
        clock: TestClock(now),
        scheduler: AndroidReminderScheduler(),
        backupLock: BackupOperationLock(),
        customDocumentsDir: tempDocsDir,
      );
      await engine.initialize();
      final provider = TasksProvider(engine: engine);
      await provider.refresh();
      expect(provider.tasks.single.title, 'Before Restore');

      final lock = BackupOperationLock();
      final acquired = await lock.acquire(
        operation: 'manual_restore',
        userId: userA,
      );
      expect(acquired, isTrue);

      // Simulate SQLite replacement during restore.
      await seedTasksInSqlite([initialTask.copyWith(title: 'After Restore')]);

      await lock.runWithRestoreCompletionCallback(() async {
        expect(lock.isLocked, isTrue);
        expect(lock.isInRestoreCompletionCallback, isTrue);

        await engine.reloadFromRepository();
        expect(engine.getTaskById(initialTask.id)?.title, 'After Restore');

        await provider.refresh();
        expect(provider.tasks.single.title, 'After Restore');
        expect(lock.isLocked, isTrue);
      });

      expect(lock.isInRestoreCompletionCallback, isFalse);
      expect(lock.isLocked, isTrue);

      await lock.release();
      provider.dispose();
      engine.dispose();
    });
  });

  group('Group D — Rollback Marker Safety', () {
    test(
        'D.1 Marker file only, prefs flag only, both present, malformed marker, and cross-user marker block TaskEngine.initialize() and NotificationActionHandler',
        () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      await initSession(userA);

      final task = buildTask(
        id: 'rb-d1',
        notificationId: 5001,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([task]);

      Future<void> verifyBlocked(String caseName) async {
        final engine = TaskEngine(
          repository:
              SqliteTasksRepository(dbService: DatabaseService.instance),
          clock: TestClock(now),
          scheduler: AndroidReminderScheduler(),
          backupLock: BackupOperationLock(),
          customDocumentsDir: tempDocsDir,
        );
        await expectLater(
          engine.initialize(),
          throwsA(isA<RestoreRollbackFailedException>()),
          reason: '$caseName should block TaskEngine.initialize()',
        );
        engine.dispose();

        final outcome =
            await NotificationActionHandler.handleBackgroundResponseWithOutcome(
          buildResponse(
            id: 5001,
            taskId: task.id,
            action: NotificationAction.done,
            payloadNotificationId: 5001,
          ),
        );
        expect(
          outcome.status,
          BackgroundActionOutcomeStatus.restoreRollbackFailed,
          reason: '$caseName should block NotificationActionHandler',
        );
      }

      // 1) Marker file only
      final markerFile = writeRollbackMarker(fileUserId: userA);
      await verifyBlocked('Marker file only');
      markerFile.deleteSync();

      // 2) Prefs flag only
      await setRollbackFailedFlag(userA, true);
      await verifyBlocked('Prefs flag only');
      await setRollbackFailedFlag(userA, false);

      // 3) Both present
      writeRollbackMarker(fileUserId: userA);
      await setRollbackFailedFlag(userA, true);
      await verifyBlocked('Both marker and prefs flag present');
      markerFile.deleteSync();
      await setRollbackFailedFlag(userA, false);

      // 4) Malformed marker
      writeRollbackMarker(fileUserId: userA, rawContents: '{corrupt-json');
      await verifyBlocked('Malformed marker');
      markerFile.deleteSync();

      // 5) Cross-user marker
      writeRollbackMarker(fileUserId: userA, payloadUserId: userB);
      await verifyBlocked('Cross-user marker');
      markerFile.deleteSync();
    });

    test(
        'D.2 Non-destructive cleanup failure: when SharedPreferences.remove fails during clean restore cleanup, RestoreEngine returns cleanupFailed and preserves the disk marker file',
        () async {
      final now = DateTime.now().toUtc();
      final backupTask = buildTask(
        id: 'rb-d2-task',
        notificationId: 5002,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      final backupPath = await createBackupForTasks(userA, [backupTask]);

      // Create valid prior safety snapshot so _inspectPriorRollbackFailure allows recovery restore.
      final snapBackup = await createBackupEngine().createBackup(
        customBackupDir: tempBackupDir,
        customDocumentsDir: tempDocsDir,
        mode: BackupMode.automatic,
      );
      expect(snapBackup.success, isTrue);

      final markerFile = writeRollbackMarker(
        fileUserId: userA,
        safetySnapshotPath: snapBackup.filePath,
      );
      await setRollbackFailedFlag(userA, true);

      final originalStore = SharedPreferencesStorePlatform.instance;
      SharedPreferencesStorePlatform.instance =
          _FailingRemoveSharedPreferencesStore(
        originalStore,
        RestoreEngine.rollbackFailedFlagKey(userA),
      );
      // Force SharedPreferences singleton to rebind to our failing store.
      // ignore: invalid_use_of_visible_for_testing_member
      SharedPreferences.resetStatic();

      try {
        final result = await createRestoreEngine().restoreFromBackup(
          backupFilePath: backupPath,
          customDocumentsDir: tempDocsDir,
        );
        expect(result.success, isFalse);
        expect(result.error?.type, RestoreErrorType.cleanupFailed);
        expect(markerFile.existsSync(), isTrue);
        expect(await getRollbackFailedFlag(userA), isTrue);
      } finally {
        SharedPreferencesStorePlatform.instance = originalStore;
        // ignore: invalid_use_of_visible_for_testing_member
        SharedPreferences.resetStatic();
      }
    });
  });

  group('Group E — Restore and Attachment Integrity', () {
    test(
        'E.1 Existing unresolved marker (prefs-only, malformed, or missing safety snapshot) blocks new restoreFromBackup() with rollbackFailed and preserves all evidence',
        () async {
      final now = DateTime.now().toUtc();
      final backupTask = buildTask(
        id: 'rb-e1-task',
        notificationId: 6001,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      final backupPath = await createBackupForTasks(userA, [backupTask]);

      // 1) Prefs-only
      await setRollbackFailedFlag(userA, true);
      final r1 = await createRestoreEngine().restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(r1.success, isFalse);
      expect(r1.error?.type, RestoreErrorType.rollbackFailed);
      expect(await getRollbackFailedFlag(userA), isTrue);
      await setRollbackFailedFlag(userA, false);

      // 2) Malformed marker
      final malformedMarker = writeRollbackMarker(
        fileUserId: userA,
        rawContents: 'not-json',
      );
      final r2 = await createRestoreEngine().restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(r2.success, isFalse);
      expect(r2.error?.type, RestoreErrorType.rollbackFailed);
      expect(malformedMarker.existsSync(), isTrue);
      expect(malformedMarker.readAsStringSync(), 'not-json');
      malformedMarker.deleteSync();

      // 3) Marker pointing to missing safety snapshot
      final missingSnapPath = p.join(tempTestDir.path, 'missing_snap.qnb');
      final missingSnapMarker = writeRollbackMarker(
        fileUserId: userA,
        safetySnapshotPath: missingSnapPath,
      );
      final r3 = await createRestoreEngine().restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(r3.success, isFalse);
      expect(r3.error?.type, RestoreErrorType.rollbackFailed);
      expect(missingSnapMarker.existsSync(), isTrue);
    });

    test(
        'E.2 Valid prior failure with resolved clean restore clears marker only after Stage 4 integrity verification passes',
        () async {
      final now = DateTime.now().toUtc();
      final backupTask = buildTask(
        id: 'rb-e2-task',
        notificationId: 6002,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      final backupPath = await createBackupForTasks(userA, [backupTask]);

      final snap = await createBackupEngine().createBackup(
        customBackupDir: tempBackupDir,
        customDocumentsDir: tempDocsDir,
        mode: BackupMode.automatic,
      );
      expect(snap.success, isTrue);

      final markerFile = writeRollbackMarker(
        fileUserId: userA,
        safetySnapshotPath: snap.filePath,
      );
      await setRollbackFailedFlag(userA, true);

      // 1) Forced Stage 4 verification failure must roll back AND preserve marker + prefs flag.
      final failedRestore = await createRestoreEngine(
        forcePostCommitVerificationFailure: () => true,
      ).restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(failedRestore.success, isFalse);
      expect(failedRestore.rolledBack, isTrue);
      expect(failedRestore.error?.type, RestoreErrorType.verificationFailed);
      expect(markerFile.existsSync(), isTrue);
      expect(await getRollbackFailedFlag(userA), isTrue);

      // 2) Clean restore clears marker and prefs flag after Stage 4 passes.
      final cleanRestore = await createRestoreEngine().restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(cleanRestore.success, isTrue,
          reason: cleanRestore.error?.toString());
      expect(markerFile.existsSync(), isFalse);
      expect(await getRollbackFailedFlag(userA), isNull);
    });

    test(
        'E.3 Attachment missing or corrupted on disk during Stage 4 fails verification and rolls back without clearing recovery state',
        () async {
      final now = DateTime.now().toUtc();
      final imagesDir = Directory(p.join(tempDocsDir.path, 'images'))
        ..createSync(recursive: true);
      final attBytes = Uint8List.fromList(List<int>.generate(64, (i) => i + 1));
      final origImgFile = File(p.join(imagesDir.path, 'gate4_att.png'))
        ..writeAsBytesSync(attBytes);

      final noteWithAtt = Note(
        id: 'note-att-e3',
        userId: userA,
        title: 'Note with attachment',
        content: '![img](attachment://gate4_att.png)',
        colorValue: 0xFFFFFFFF,
        tags: const [],
        attachments: const [],
        createdAt: now.subtract(const Duration(hours: 2)),
        updatedAt: now.subtract(const Duration(hours: 1)),
      );
      final backupTask = buildTask(
        id: 'rb-e3-task',
        notificationId: 6003,
        reminderTime: now.add(const Duration(hours: 2)),
      );

      final backupPath = await createBackupForTasks(
        userA,
        [backupTask],
        notes: [noteWithAtt],
      );
      // Remove local attachment and replace with pre-restore state.
      origImgFile.deleteSync();
      final preRestoreTask = buildTask(
        id: 'pre-restore-e3',
        notificationId: 6099,
        reminderTime: now.add(const Duration(hours: 5)),
      );
      await seedTasksInSqlite([preRestoreTask]);

      final snap = await createBackupEngine().createBackup(
        customBackupDir: tempBackupDir,
        customDocumentsDir: tempDocsDir,
        mode: BackupMode.automatic,
      );
      expect(snap.success, isTrue);
      final markerFile = writeRollbackMarker(
        fileUserId: userA,
        safetySnapshotPath: snap.filePath,
      );
      await setRollbackFailedFlag(userA, true);

      // Case 1: Delete restored attachment during Stage 3 so Stage 4 detects missing file.
      final missingResult = await createRestoreEngine(
        notificationIdAllocator: (usedIds) {
          final staged = File(p.join(tempDocsDir.path, 'images', 'gate4_att.png'));
          if (staged.existsSync()) {
            staged.deleteSync();
          }
          return 7001;
        },
      ).restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(missingResult.success, isFalse);
      expect(missingResult.rolledBack, isTrue);
      expect(missingResult.error?.type, RestoreErrorType.verificationFailed);
      expect(markerFile.existsSync(), isTrue);
      expect(await getRollbackFailedFlag(userA), isTrue);
      expect(await readTaskById(preRestoreTask.id), isNotNull);

      // Case 2: Corrupt restored attachment during Stage 3 so Stage 4 detects checksum mismatch.
      final corruptResult = await createRestoreEngine(
        notificationIdAllocator: (usedIds) {
          final staged = File(p.join(tempDocsDir.path, 'images', 'gate4_att.png'));
          if (staged.existsSync()) {
            staged.writeAsBytesSync(<int>[9, 9, 9, 9]);
          }
          return 7002;
        },
      ).restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(corruptResult.success, isFalse);
      expect(corruptResult.rolledBack, isTrue);
      expect(corruptResult.error?.type, RestoreErrorType.verificationFailed);
      expect(markerFile.existsSync(), isTrue);
      expect(await getRollbackFailedFlag(userA), isTrue);
      expect(await readTaskById(preRestoreTask.id), isNotNull);
    });

    test(
        'E.4 Prior orphaned attachments_backup_* workspace is not deleted by an unrelated restore',
        () async {
      final now = DateTime.now().toUtc();
      final backupTask = buildTask(
        id: 'rb-e4-task',
        notificationId: 6004,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      final backupPath = await createBackupForTasks(userA, [backupTask]);

      final orphanedDir = Directory(
        p.join(tempDocsDir.path, 'attachments_backup_orphaned_evidence'),
      )..createSync(recursive: true);
      final sentinel = File(p.join(orphanedDir.path, 'keep_me.txt'))
        ..writeAsStringSync('evidence');

      final result = await createRestoreEngine().restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(result.success, isTrue, reason: result.error?.toString());
      expect(orphanedDir.existsSync(), isTrue);
      expect(sentinel.existsSync(), isTrue);
      expect(sentinel.readAsStringSync(), 'evidence');
    });

    test('E.5 sync_outbox remains intact across rollback', () async {
      final now = DateTime.now().toUtc();
      final backupTask = buildTask(
        id: 'rb-e5-task',
        notificationId: 6005,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      final backupPath = await createBackupForTasks(userA, [backupTask]);

      final outboxRows = [
        {
          'id': 'outbox-1',
          'operationId': 'op-1',
          'userId': userA,
          'entityType': 'task',
          'entityId': 't-1',
          'operation': 'upsert',
          'payload': '{"id":"t-1"}',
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
          'entityId': 'n-1',
          'operation': 'delete',
          'payload': '{"id":"n-1"}',
          'localVersion': 1,
          'createdAt': now.toIso8601String(),
          'attemptCount': 1,
          'status': 'pending',
        },
      ];
      await seedSyncOutboxRows(outboxRows);

      final result = await createRestoreEngine(
        forcePostCommitVerificationFailure: () => true,
      ).restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(result.success, isFalse);
      expect(result.rolledBack, isTrue);
      expect(result.error?.type, RestoreErrorType.verificationFailed);

      final actualOutbox = await readSyncOutboxRows();
      expect(actualOutbox.length, 2);
      expect(actualOutbox.map((r) => r['id']).toList(), ['outbox-1', 'outbox-2']);
      expect(actualOutbox[0]['payload'], '{"id":"t-1"}');
      expect(actualOutbox[1]['attemptCount'], 1);
    });
  });
}
