import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:quick_notes/controllers/backup_restore_controller.dart';
import 'package:quick_notes/controllers/first_run_recovery_controller.dart';
import 'package:quick_notes/models/notification_action.dart';
import 'package:quick_notes/models/notification_payload.dart';
import 'package:quick_notes/models/recurrence_rule.dart';
import 'package:quick_notes/models/reminder_mode.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/models/task_item.dart';
import 'package:quick_notes/models/task_status.dart';
import 'package:quick_notes/repositories/folders_repository.dart';
import 'package:quick_notes/repositories/notes_repository.dart';
import 'package:quick_notes/repositories/tasks_repository.dart';
import 'package:quick_notes/services/android_reminder_scheduler.dart';
import 'package:quick_notes/services/backup/backup_engine.dart';
import 'package:quick_notes/services/backup/backup_manifest.dart';
import 'package:quick_notes/services/backup/backup_operation_lock.dart';
import 'package:quick_notes/services/backup/backup_storage_adapter.dart';
import 'package:quick_notes/services/backup/remote_backup_metadata.dart';
import 'package:quick_notes/services/backup/restore_engine.dart';
import 'package:quick_notes/services/backup/restore_result.dart';
import 'package:quick_notes/services/clock_service.dart';
import 'package:quick_notes/services/database_service.dart';
import 'package:quick_notes/services/notification_action_handler.dart';
import 'package:quick_notes/services/notification_id_manager.dart';
import 'package:quick_notes/services/recovery/first_run_recovery_state.dart';
import 'package:quick_notes/services/recovery/local_data_detector.dart';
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

  /// Optional hook invoked right before `zonedSchedule` executes.
  void Function(int id)? onBeforeZonedSchedule;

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
        onBeforeZonedSchedule?.call(id);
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

class _FakeBackupStorageAdapter implements BackupStorageAdapter {
  final File? localBackupFile;
  final bool shouldThrowOnDownload;

  _FakeBackupStorageAdapter({
    this.localBackupFile,
    this.shouldThrowOnDownload = false,
  });

  @override
  Future<void> deleteBackup(String remoteFileId) async {}

  @override
  Future<File> downloadBackup({
    required String remoteFileId,
    required File destinationLocalFile,
  }) async {
    if (shouldThrowOnDownload) {
      throw StateError('Simulated download failure');
    }
    final source = localBackupFile!;
    destinationLocalFile.parent.createSync(recursive: true);
    return source.copySync(destinationLocalFile.path);
  }

  @override
  Future<List<RemoteBackupMetadata>> listBackups() async => const [];

  @override
  Future<RemoteBackupMetadata> uploadBackup({
    required File localBackupFile,
    required BackupManifest manifest,
  }) async {
    throw UnimplementedError();
  }
}

class _ThrowingRestoreEngine extends RestoreEngine {
  bool sawLockHeldDuringRestore = false;
  String? observedOperation;

  @override
  Future<RestoreResult> restoreFromBackup({
    required String backupFilePath,
    Directory? customDocumentsDir,
    bool forceOfflineOverride = false,
  }) async {
    sawLockHeldDuringRestore = BackupOperationLock().isLocked;
    observedOperation = BackupOperationLock().currentOperation;
    throw StateError('Simulated unexpected RestoreEngine crash');
  }
}

class _SpyRestoreEngine extends RestoreEngine {
  bool sawLockHeldDuringRestore = false;
  String? observedOperation;

  _SpyRestoreEngine({
    required super.dbService,
    required super.sessionManager,
    required super.backupEngine,
  });

  @override
  Future<RestoreResult> restoreFromBackup({
    required String backupFilePath,
    Directory? customDocumentsDir,
    bool forceOfflineOverride = false,
  }) async {
    sawLockHeldDuringRestore = BackupOperationLock().isLocked;
    observedOperation = BackupOperationLock().currentOperation;
    return super.restoreFromBackup(
      backupFilePath: backupFilePath,
      customDocumentsDir: customDocumentsDir,
      forceOfflineOverride: forceOfflineOverride,
    );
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

  const userA = 'usr_gate4_phase2_a';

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
    String title = 'Gate 4 Phase 2 Task',
    String description = 'Gate 4 Phase 2 Description',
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

  TaskEngine createTaskEngine({
    ClockService? clock,
    TasksRepository? repository,
  }) {
    return TaskEngine(
      repository: repository ?? SqliteTasksRepository(),
      clock: clock ?? TestClock(DateTime.now().toUtc()),
      scheduler: AndroidReminderScheduler(),
      customDocumentsDir: tempDocsDir,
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

  RemoteBackupMetadata buildRemoteMetadata(String backupId) {
    return RemoteBackupMetadata(
      remoteFileId: 'remote-$backupId',
      fileName: 'backup_$backupId.qnb',
      fileSizeBytes: 1024,
      createdAt: DateTime.now().toUtc(),
      backupId: backupId,
      formatVersion: 1,
      databaseSchemaVersion: 18,
      appVersion: '1.1.0+2',
      noteCount: 0,
      folderCount: 0,
      taskCount: 1,
      attachmentCount: 0,
      providerUserIdHash: 'hash',
      sha256Checksum: 'checksum',
    );
  }

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    tempTestDir = Directory.systemTemp.createTempSync('qnb_gate4_p2_test_');
    tempBackupDir = Directory(p.join(tempTestDir.path, 'backups'))
      ..createSync(recursive: true);
    tempDocsDir = Directory(p.join(tempTestDir.path, 'docs'))
      ..createSync(recursive: true);

    BackupOperationLock()
        .setCustomLockFile(File(p.join(tempTestDir.path, 'backup_op.lock')));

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

  group('Test Group 1 — Restore Coordination', () {
    test(
        '1.1 BackupRestoreController.restoreBackup acquires and releases BackupOperationLock on success and when RestoreEngine throws',
        () async {
      final now = DateTime.now().toUtc();
      final backupTask = buildTask(
        id: 'coord-1-1',
        notificationId: 4001,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      final backupPath = await createBackupForTasks(userA, [backupTask]);

      final spyRestoreEngine = _SpyRestoreEngine(
        dbService: DatabaseService.instance,
        sessionManager: SessionManager(),
        backupEngine: createBackupEngine(),
      );
      final controller = BackupRestoreController(
        backupEngine: createBackupEngine(),
        restoreEngine: spyRestoreEngine,
        storageAdapter: _FakeBackupStorageAdapter(),
        sessionManager: SessionManager(),
      );

      final result = await controller.restoreBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(result?.success, isTrue);
      expect(spyRestoreEngine.sawLockHeldDuringRestore, isTrue);
      expect(spyRestoreEngine.observedOperation, 'manual_restore');
      expect(BackupOperationLock().isLocked, isFalse);

      // Now test exception path
      final throwingEngine = _ThrowingRestoreEngine();
      final throwingController = BackupRestoreController(
        backupEngine: createBackupEngine(),
        restoreEngine: throwingEngine,
        storageAdapter: _FakeBackupStorageAdapter(),
        sessionManager: SessionManager(),
      );
      final failedResult = await throwingController.restoreBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(failedResult?.success, isFalse);
      expect(throwingEngine.sawLockHeldDuringRestore, isTrue);
      expect(BackupOperationLock().isLocked, isFalse);
    });

    test(
        '1.2 FirstRunRecoveryController.restoreRecommendedBackup acquires BackupOperationLock("first_run_restore"), releases on success & failure, and blocks when already locked',
        () async {
      final now = DateTime.now().toUtc();
      final backupTask = buildTask(
        id: 'coord-1-2',
        notificationId: 4002,
        reminderTime: now.add(const Duration(hours: 3)),
      );
      final backupPath = await createBackupForTasks(userA, [backupTask]);
      final meta = buildRemoteMetadata('first-run-1');
      final recoveryResult = FirstRunRecoveryResult.eligibleEmptyLocal(
        localSummary: const LocalDataSummary.empty(),
        recommendedBackup: meta,
        eligibleBackups: [meta],
      );

      // 1.2a: Blocked when concurrent lock is held
      expect(
        await BackupOperationLock().acquire(
          operation: 'other_op',
          userId: userA,
        ),
        isTrue,
      );
      final blockedController = FirstRunRecoveryController(
        recoveryResult: recoveryResult,
        restoreEngine: createRestoreEngine(),
        storageAdapter:
            _FakeBackupStorageAdapter(localBackupFile: File(backupPath)),
        sessionManager: SessionManager(),
        customTempDir: tempTestDir,
        customDocumentsDir: tempDocsDir,
      );
      expect(await blockedController.restoreRecommendedBackup(), isFalse);
      expect(blockedController.hasFailed, isTrue);
      await BackupOperationLock().release();

      // 1.2b: Acquires 'first_run_restore' and releases on success
      final spyRestoreEngine = _SpyRestoreEngine(
        dbService: DatabaseService.instance,
        sessionManager: SessionManager(),
        backupEngine: createBackupEngine(),
      );
      final okController = FirstRunRecoveryController(
        recoveryResult: recoveryResult,
        restoreEngine: spyRestoreEngine,
        storageAdapter:
            _FakeBackupStorageAdapter(localBackupFile: File(backupPath)),
        sessionManager: SessionManager(),
        customTempDir: tempTestDir,
        customDocumentsDir: tempDocsDir,
      );
      expect(await okController.restoreRecommendedBackup(), isTrue);
      expect(spyRestoreEngine.sawLockHeldDuringRestore, isTrue);
      expect(spyRestoreEngine.observedOperation, 'first_run_restore');
      expect(BackupOperationLock().isLocked, isFalse);

      // 1.2c: Releases on failure (download throws)
      final failController = FirstRunRecoveryController(
        recoveryResult: recoveryResult,
        restoreEngine: createRestoreEngine(),
        storageAdapter: _FakeBackupStorageAdapter(shouldThrowOnDownload: true),
        sessionManager: SessionManager(),
        customTempDir: tempTestDir,
        customDocumentsDir: tempDocsDir,
      );
      expect(await failController.restoreRecommendedBackup(), isFalse);
      expect(failController.hasFailed, isTrue);
      expect(BackupOperationLock().isLocked, isFalse);
    });

    test(
        '1.3 Background Mark Done and Snooze return BackgroundActionOutcomeStatus.restoreInProgress without modifying SQLite or alarms while locked',
        () async {
      await initSession(userA);
      final now = DateTime.now().toUtc();
      final task = buildTask(
        id: 'coord-1-3',
        notificationId: 4003,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([task]);

      final engine = createTaskEngine(clock: TestClock(now));
      await engine.initialize();
      final scheduledIdsBefore =
          Set<int>.from(harness.scheduledNotificationsCache.keys);
      expect(scheduledIdsBefore, contains(4003));

      expect(
        await BackupOperationLock().acquire(
          operation: 'manual_restore',
          userId: userA,
        ),
        isTrue,
      );

      final donePayload = NotificationPayload(
        taskId: task.id,
        action: NotificationAction.done,
        userId: userA,
      ).jsonEncodePayload();
      final doneOutcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        NotificationResponse(
          notificationResponseType:
              NotificationResponseType.selectedNotificationAction,
          id: task.notificationId,
          actionId: NotificationAction.done.toActionString(),
          payload: donePayload,
        ),
      );
      expect(
        doneOutcome.status,
        BackgroundActionOutcomeStatus.restoreInProgress,
      );

      final snoozePayload = NotificationPayload(
        taskId: task.id,
        action: NotificationAction.snooze,
        userId: userA,
      ).jsonEncodePayload();
      final snoozeOutcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        NotificationResponse(
          notificationResponseType:
              NotificationResponseType.selectedNotificationAction,
          id: task.notificationId,
          actionId: NotificationAction.snooze.toActionString(),
          payload: snoozePayload,
        ),
      );
      expect(
        snoozeOutcome.status,
        BackgroundActionOutcomeStatus.restoreInProgress,
      );

      // SQLite and alarms untouched
      final persisted = await readTaskById(task.id);
      expect(persisted, isNotNull);
      expect(persisted!.completed, isFalse);
      expect(persisted.status, TaskStatus.scheduled);
      expect(persisted.reminderTime, task.reminderTime);
      expect(harness.scheduledNotificationsCache.keys.toSet(),
          scheduledIdsBefore);
    });

    test(
        '1.4 TaskEngine mutating methods throw RestoreInProgressException while locked, and reloadFromRepository / reconcileAlarmsWithScheduler safely no-op',
        () async {
      await initSession(userA);
      final now = DateTime.now().toUtc();
      final task = buildTask(
        id: 'coord-1-4',
        notificationId: 4004,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([task]);

      final engine = createTaskEngine(clock: TestClock(now));
      await engine.initialize();
      final callsBeforeLock = harness.methodCalls.length;

      expect(
        await BackupOperationLock().acquire(
          operation: 'manual_restore',
          userId: userA,
        ),
        isTrue,
      );

      await expectLater(
        () => engine.createTask(title: 'Blocked Create'),
        throwsA(isA<RestoreInProgressException>()),
      );
      await expectLater(
        () => engine.updateTask(task.copyWith(title: 'Blocked Update')),
        throwsA(isA<RestoreInProgressException>()),
      );
      await expectLater(
        () => engine.deleteTask(task.id),
        throwsA(isA<RestoreInProgressException>()),
      );
      await expectLater(
        () => engine.toggleCompletion(task.id),
        throwsA(isA<RestoreInProgressException>()),
      );
      await expectLater(
        () => engine.snoozeTask(task.id, const Duration(minutes: 10)),
        throwsA(isA<RestoreInProgressException>()),
      );

      // Safe no-ops while locked
      await engine.reloadFromRepository();
      await engine.reconcileAlarmsWithScheduler();
      expect(harness.methodCalls.length, callsBeforeLock);
    });
  });

  group('Test Group 2 — Successful Restore & UI-Independent Reconciliation',
      () {
    test(
        '2.1 Pre-restore tasks (including custom-interval recurring with base + horizon1 + horizon2) cancel old alarms, allocate non-colliding IDs, and schedule restored alarms once',
        () async {
      final now = DateTime.now().toUtc();
      final restoredTask = buildTask(
        id: 'restored-2-1',
        notificationId: 5001,
        reminderTime: now.add(const Duration(hours: 5)),
      );
      final backupPath = await createBackupForTasks(userA, [restoredTask]);

      // Seed pre-restore custom-interval recurring task (every 3 days -> base + horizon1 + horizon2)
      const preBaseId = 5001;
      final preHorizon1 = NotificationIdManager.getHorizonId(preBaseId, 1);
      final preHorizon2 = NotificationIdManager.getHorizonId(preBaseId, 2);
      final preTask = buildTask(
        id: 'pre-2-1',
        notificationId: preBaseId,
        reminderTime: now.add(const Duration(hours: 1)),
        isRecurring: true,
        recurrence: const RecurrenceRule(
          type: RecurrenceType.daily,
          interval: 3,
        ),
        recurringSeriesId: 'series-pre-2-1',
      );
      await seedTasksInSqlite([preTask]);

      final engine = createTaskEngine(clock: TestClock(now));
      await engine.initialize();
      expect(
        harness.scheduledNotificationsCache.keys,
        containsAll(<int>[preBaseId, preHorizon1, preHorizon2]),
      );

      final controller = BackupRestoreController(
        backupEngine: createBackupEngine(),
        restoreEngine: createRestoreEngine(),
        storageAdapter: _FakeBackupStorageAdapter(),
        sessionManager: SessionManager(),
        onRestoreCompleted: () => engine.reloadFromRepository(),
      );

      final result = await controller.restoreBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(result?.success, isTrue, reason: result?.error?.message);

      // Old base + horizons must be cancelled
      expect(harness.scheduledNotificationsCache.containsKey(preBaseId), isFalse);
      expect(
          harness.scheduledNotificationsCache.containsKey(preHorizon1), isFalse);
      expect(
          harness.scheduledNotificationsCache.containsKey(preHorizon2), isFalse);

      // Restored task must have a fresh non-colliding notificationId != preBaseId
      final restoredInDb = await readTaskById(restoredTask.id);
      expect(restoredInDb, isNotNull);
      expect(restoredInDb!.notificationId, isNot(equals(preBaseId)));
      expect(restoredInDb.notificationId, greaterThanOrEqualTo(1));
      expect(
        harness.scheduledNotificationsCache.keys,
        equals(<int>{restoredInDb.notificationId}),
      );
    });

    test(
        '2.2 BackupRestoreController triggers onRestoreCompleted without UI mounted; repeated reconcileAlarmsWithScheduler creates zero duplicate alarms',
        () async {
      final now = DateTime.now().toUtc();
      final backupTask = buildTask(
        id: 'restored-2-2',
        notificationId: 5101,
        reminderTime: now.add(const Duration(hours: 4)),
      );
      final backupPath = await createBackupForTasks(userA, [backupTask]);

      final engine = createTaskEngine(clock: TestClock(now));
      await engine.initialize();

      int callbackCount = 0;
      final controller = BackupRestoreController(
        backupEngine: createBackupEngine(),
        restoreEngine: createRestoreEngine(),
        storageAdapter: _FakeBackupStorageAdapter(),
        sessionManager: SessionManager(),
        onRestoreCompleted: () async {
          callbackCount++;
          await engine.reloadFromRepository();
        },
      );

      final result = await controller.restoreBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(result?.success, isTrue);
      expect(callbackCount, 1);

      final restored = await readTaskById(backupTask.id);
      expect(restored, isNotNull);
      final zonedScheduleCountAfterRestore = harness.methodCalls
          .where((c) => c.method == 'zonedSchedule')
          .length;
      expect(zonedScheduleCountAfterRestore, 1);

      // Repeated reconciliations must create zero duplicate alarms
      await engine.reconcileAlarmsWithScheduler();
      await engine.reconcileAlarmsWithScheduler();
      expect(harness.alarmManagerTriggers.length, 1);
      expect(
        harness.scheduledNotificationsCache.keys,
        equals(<int>{restored!.notificationId}),
      );
    });

    test(
        '2.3 FirstRunRecoveryController.restoreRecommendedBackup triggers onRestoreCompleted and reconciles restored task alarms',
        () async {
      final now = DateTime.now().toUtc();
      final backupTask = buildTask(
        id: 'restored-2-3',
        notificationId: 5201,
        reminderTime: now.add(const Duration(hours: 6)),
      );
      final backupPath = await createBackupForTasks(userA, [backupTask]);

      final engine = createTaskEngine(clock: TestClock(now));
      await engine.initialize();

      int callbackCount = 0;
      final meta = buildRemoteMetadata('first-run-reconcile');
      final controller = FirstRunRecoveryController(
        recoveryResult: FirstRunRecoveryResult.eligibleEmptyLocal(
          localSummary: const LocalDataSummary.empty(),
          recommendedBackup: meta,
          eligibleBackups: [meta],
        ),
        restoreEngine: createRestoreEngine(),
        storageAdapter:
            _FakeBackupStorageAdapter(localBackupFile: File(backupPath)),
        sessionManager: SessionManager(),
        customTempDir: tempTestDir,
        customDocumentsDir: tempDocsDir,
        onRestoreCompleted: () async {
          callbackCount++;
          await engine.reloadFromRepository();
        },
      );

      expect(await controller.restoreRecommendedBackup(), isTrue);
      expect(callbackCount, 1);
      final restored = await readTaskById(backupTask.id);
      expect(restored, isNotNull);
      expect(
        harness.scheduledNotificationsCache.keys,
        equals(<int>{restored!.notificationId}),
      );
    });
  });

  group('Test Group 3 — Failed Restore & Rollback', () {
    test(
        '3.1 Failure before DB commit (invalid .qnb backup) leaves original tasks, sync_outbox rows, and OS alarms untouched',
        () async {
      await initSession(userA);
      final now = DateTime.now().toUtc();
      final origTask = buildTask(
        id: 'orig-3-1',
        notificationId: 6001,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([origTask]);
      await seedSyncOutboxRows([
        {
          'id': 'outbox-3-1',
          'operationId': 'op-3-1',
          'userId': userA,
          'entityType': 'task',
          'entityId': origTask.id,
          'operation': 'update',
          'payload': '{"id":"orig-3-1"}',
          'localVersion': 1,
          'createdAt': now.toIso8601String(),
          'attemptCount': 0,
          'status': 'pending',
        }
      ]);

      final engine = createTaskEngine(clock: TestClock(now));
      await engine.initialize();
      expect(harness.scheduledNotificationsCache.keys, contains(6001));

      final invalidBackup = File(p.join(tempBackupDir.path, 'corrupt.qnb'))
        ..writeAsBytesSync(utf8.encode('not-a-valid-qnb-zip'));

      final result = await createRestoreEngine().restoreFromBackup(
        backupFilePath: invalidBackup.path,
        customDocumentsDir: tempDocsDir,
      );
      expect(result.success, isFalse);

      final tasks = await readTasksForUser(userA);
      expect(tasks.length, 1);
      expect(tasks.first.id, origTask.id);
      expect(tasks.first.notificationId, 6001);

      final outbox = await readSyncOutboxRows();
      expect(outbox.length, 1);
      expect(outbox.first['id'], 'outbox-3-1');

      expect(harness.scheduledNotificationsCache.keys, equals(<int>{6001}));
    });

    test(
        '3.2 Failure during DB replacement (throwing notificationIdAllocator) rolls back SQLite, removes recovery journal, and preserves original tasks, sync_outbox, and OS alarms',
        () async {
      final now = DateTime.now().toUtc();
      final backupTask = buildTask(
        id: 'backup-3-2',
        notificationId: 6002,
        reminderTime: now.add(const Duration(hours: 4)),
      );
      final backupPath = await createBackupForTasks(userA, [backupTask]);

      final origTask = buildTask(
        id: 'orig-3-2',
        notificationId: 6012,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([origTask]);
      await seedSyncOutboxRows([
        {
          'id': 'outbox-3-2',
          'operationId': 'op-3-2',
          'userId': userA,
          'entityType': 'task',
          'entityId': origTask.id,
          'operation': 'insert',
          'payload': '{"id":"orig-3-2"}',
          'localVersion': 1,
          'createdAt': now.toIso8601String(),
          'attemptCount': 0,
          'status': 'pending',
        }
      ]);

      final engine = createTaskEngine(clock: TestClock(now));
      await engine.initialize();
      expect(harness.scheduledNotificationsCache.keys, contains(6012));

      final result = await createRestoreEngine(
        notificationIdAllocator: (_) => throw StateError('Allocator boom'),
      ).restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(result.success, isFalse);

      final journalFile = File(
        RestoreEngine.recoveryJournalPathForUser(tempDocsDir.path, userA),
      );
      expect(journalFile.existsSync(), isFalse);

      final tasks = await readTasksForUser(userA);
      expect(tasks.length, 1);
      expect(tasks.first.id, origTask.id);
      expect(tasks.first.notificationId, 6012);

      final outbox = await readSyncOutboxRows();
      expect(outbox.length, 1);
      expect(outbox.first['id'], 'outbox-3-2');

      expect(harness.scheduledNotificationsCache.keys, equals(<int>{6012}));
    });

    test(
        '3.3 Post-commit Stage 4 verification failure rolls back original tasks (preserving notificationIds) + sync_outbox, sets rolledBack == true, and invokes onRollbackCompleted',
        () async {
      final now = DateTime.now().toUtc();
      final backupTask = buildTask(
        id: 'backup-3-3',
        notificationId: 6003,
        reminderTime: now.add(const Duration(hours: 5)),
      );
      final backupPath = await createBackupForTasks(userA, [backupTask]);

      final origTask = buildTask(
        id: 'orig-3-3',
        notificationId: 6013,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([origTask]);
      await seedSyncOutboxRows([
        {
          'id': 'outbox-3-3',
          'operationId': 'op-3-3',
          'userId': userA,
          'entityType': 'task',
          'entityId': origTask.id,
          'operation': 'update',
          'payload': '{"id":"orig-3-3"}',
          'localVersion': 1,
          'createdAt': now.toIso8601String(),
          'attemptCount': 0,
          'status': 'pending',
        }
      ]);

      final engine = createTaskEngine(clock: TestClock(now));
      await engine.initialize();

      int rollbackCallbackCount = 0;
      int restoreCallbackCount = 0;
      final controller = BackupRestoreController(
        backupEngine: createBackupEngine(),
        restoreEngine: createRestoreEngine(
          forcePostCommitVerificationFailure: () => true,
        ),
        storageAdapter: _FakeBackupStorageAdapter(),
        sessionManager: SessionManager(),
        onRestoreCompleted: () async {
          restoreCallbackCount++;
        },
        onRollbackCompleted: () async {
          rollbackCallbackCount++;
          await engine.reloadFromRepository();
        },
      );

      final result = await controller.restoreBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(result, isNotNull);
      expect(result!.success, isFalse);
      expect(result.rolledBack, isTrue);
      expect(result.error?.type, RestoreErrorType.verificationFailed);
      expect(restoreCallbackCount, 0);
      expect(rollbackCallbackCount, 1);

      final tasks = await readTasksForUser(userA);
      expect(tasks.length, 1);
      expect(tasks.first.id, origTask.id);
      expect(tasks.first.notificationId, 6013);

      final outbox = await readSyncOutboxRows();
      expect(outbox.length, 1);
      expect(outbox.first['id'], 'outbox-3-3');

      expect(harness.scheduledNotificationsCache.keys, equals(<int>{6013}));
    });

    test(
        '3.4 Rollback failure when safety snapshot is missing returns RestoreErrorType.rollbackFailed distinctly',
        () async {
      final now = DateTime.now().toUtc();
      final backupTask = buildTask(
        id: 'backup-3-4',
        notificationId: 6004,
        reminderTime: now.add(const Duration(hours: 5)),
      );
      final backupPath = await createBackupForTasks(userA, [backupTask]);

      final origTask = buildTask(
        id: 'orig-3-4',
        notificationId: 6014,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([origTask]);

      final result = await createRestoreEngine(
        forcePostCommitVerificationFailure: () {
          final docsBackupsDir = Directory(p.join(tempDocsDir.path, 'backups'));
          if (docsBackupsDir.existsSync()) {
            docsBackupsDir.deleteSync(recursive: true);
          }
          return true;
        },
      ).restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );

      expect(result.success, isFalse);
      expect(result.rolledBack, isFalse);
      expect(result.error?.type, RestoreErrorType.rollbackFailed);
    });
  });

  group('Test Group 4 — Crash Recovery', () {
    test(
        '4.1 Fresh TaskEngine.initialize() detects committed recovery journal, cancels all oldAllAssociatedIds (base + horizons), schedules restored alarms, and deletes journal after reconciliation',
        () async {
      final now = DateTime.now().toUtc();
      final restoredTask = buildTask(
        id: 'restored-4-1',
        notificationId: 7001,
        reminderTime: now.add(const Duration(hours: 4)),
      );
      final backupPath = await createBackupForTasks(userA, [restoredTask]);

      // Seed pre-restore custom-interval recurring task so journal captures base + horizon1 + horizon2
      const preBaseId = 7001;
      final preHorizon1 = NotificationIdManager.getHorizonId(preBaseId, 1);
      final preHorizon2 = NotificationIdManager.getHorizonId(preBaseId, 2);
      final preTask = buildTask(
        id: 'pre-4-1',
        notificationId: preBaseId,
        reminderTime: now.add(const Duration(hours: 1)),
        isRecurring: true,
        recurrence: const RecurrenceRule(
          type: RecurrenceType.daily,
          interval: 3,
        ),
        recurringSeriesId: 'series-4-1',
      );
      await seedTasksInSqlite([preTask]);

      final preEngine = createTaskEngine(clock: TestClock(now));
      await preEngine.initialize();
      expect(
        harness.scheduledNotificationsCache.keys,
        containsAll(<int>[preBaseId, preHorizon1, preHorizon2]),
      );

      // Run RestoreEngine.restoreFromBackup directly without TaskEngine reconciliation
      // to simulate a crash right after Stage 3/4 commit.
      final restoreResult = await createRestoreEngine().restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(restoreResult.success, isTrue);

      final journalFile = File(
        RestoreEngine.recoveryJournalPathForUser(tempDocsDir.path, userA),
      );
      expect(journalFile.existsSync(), isTrue);
      final journalMap =
          jsonDecode(journalFile.readAsStringSync()) as Map<String, dynamic>;
      expect(journalMap['stage'], 'committed');
      expect(
        (journalMap['oldAllAssociatedIds'] as List).cast<int>(),
        containsAll(<int>[preBaseId, preHorizon1, preHorizon2]),
      );

      // Old OS alarms are still present before crash recovery runs
      expect(
        harness.scheduledNotificationsCache.keys,
        containsAll(<int>[preBaseId, preHorizon1, preHorizon2]),
      );

      bool journalExistedDuringFirstSchedule = false;
      harness.onBeforeZonedSchedule = (_) {
        journalExistedDuringFirstSchedule = journalFile.existsSync();
      };

      // Fresh TaskEngine initializes and performs crash recovery
      final freshEngine = createTaskEngine(clock: TestClock(now));
      await freshEngine.initialize();

      // Journal must remain until after reconciliation completes, then be deleted
      expect(journalExistedDuringFirstSchedule, isTrue);
      expect(journalFile.existsSync(), isFalse);

      // Old base + horizons cancelled
      expect(harness.scheduledNotificationsCache.containsKey(preBaseId), isFalse);
      expect(
          harness.scheduledNotificationsCache.containsKey(preHorizon1), isFalse);
      expect(
          harness.scheduledNotificationsCache.containsKey(preHorizon2), isFalse);

      // Restored task alarm scheduled
      final restoredInDb = await readTaskById(restoredTask.id);
      expect(restoredInDb, isNotNull);
      expect(
        harness.scheduledNotificationsCache.keys,
        equals(<int>{restoredInDb!.notificationId}),
      );
    });
  });

  group('Test Group 5 — Permission Handling', () {
    test(
        '5.1 Exact-alarm permission granted during restore schedules exact alarms and persists TaskStatus.scheduled',
        () async {
      harness.exactAlarmsAllowed = true;
      final now = DateTime.now().toUtc();
      final backupTask = buildTask(
        id: 'perm-5-1',
        notificationId: 8001,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      final backupPath = await createBackupForTasks(userA, [backupTask]);

      final engine = createTaskEngine(clock: TestClock(now));
      await engine.initialize();

      final controller = BackupRestoreController(
        backupEngine: createBackupEngine(),
        restoreEngine: createRestoreEngine(),
        storageAdapter: _FakeBackupStorageAdapter(),
        sessionManager: SessionManager(),
        onRestoreCompleted: () => engine.reloadFromRepository(),
      );
      final result = await controller.restoreBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(result?.success, isTrue);

      final restored = await readTaskById(backupTask.id);
      expect(restored, isNotNull);
      expect(restored!.status, TaskStatus.scheduled);
      expect(
        harness.scheduledNotificationsCache.keys,
        equals(<int>{restored.notificationId}),
      );
      expect(
        harness.scheduledNotificationsCache[restored.notificationId]
            ?['scheduleMode'],
        'exactAllowWhileIdle',
      );
    });

    test(
        '5.2 Exact-alarm permission denied during restore still succeeds DB restore, uses zero inexact fallback, and persists TaskStatus.waiting',
        () async {
      harness.exactAlarmsAllowed = false;
      final now = DateTime.now().toUtc();
      final backupTask = buildTask(
        id: 'perm-5-2',
        notificationId: 8002,
        reminderTime: now.add(const Duration(hours: 2)),
        status: TaskStatus.scheduled,
      );
      final backupPath = await createBackupForTasks(userA, [backupTask]);

      final engine = createTaskEngine(clock: TestClock(now));
      await engine.initialize();

      final controller = BackupRestoreController(
        backupEngine: createBackupEngine(),
        restoreEngine: createRestoreEngine(),
        storageAdapter: _FakeBackupStorageAdapter(),
        sessionManager: SessionManager(),
        onRestoreCompleted: () => engine.reloadFromRepository(),
      );
      final result = await controller.restoreBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(result?.success, isTrue);

      final restored = await readTaskById(backupTask.id);
      expect(restored, isNotNull);
      expect(restored!.status, TaskStatus.waiting);
      expect(harness.scheduledNotificationsCache, isEmpty);

      // Verify zero inexact fallback calls
      final zonedCalls =
          harness.methodCalls.where((c) => c.method == 'zonedSchedule');
      for (final call in zonedCalls) {
        final args = Map<String, dynamic>.from(call.arguments as Map);
        final specs =
            Map<String, dynamic>.from(args['platformSpecifics'] as Map);
        expect(specs['scheduleMode'], isNot('inexactAllowWhileIdle'));
        expect(specs['scheduleMode'], isNot('inexact'));
      }
    });

    test(
        '5.3 Exact-alarm permission revoked mid-reconciliation cancels stale alarms, downgrades scheduled -> waiting, with no inexact fallback',
        () async {
      harness.exactAlarmsAllowed = true;
      await initSession(userA);
      final now = DateTime.now().toUtc();
      final task = buildTask(
        id: 'perm-5-3',
        notificationId: 8003,
        reminderTime: now.add(const Duration(hours: 2)),
        status: TaskStatus.scheduled,
      );
      await seedTasksInSqlite([task]);

      final engine = createTaskEngine(clock: TestClock(now));
      await engine.initialize();
      expect(harness.scheduledNotificationsCache.keys, contains(8003));
      expect((await readTaskById(task.id))!.status, TaskStatus.scheduled);

      // Revoke exact-alarm permission before reconciliation
      harness.exactAlarmsAllowed = false;
      final callsBeforeRevoke = harness.methodCalls.length;

      await engine.reconcileAlarmsWithScheduler();

      expect(harness.scheduledNotificationsCache.containsKey(8003), isFalse);
      final downgraded = await readTaskById(task.id);
      expect(downgraded, isNotNull);
      expect(downgraded!.status, TaskStatus.waiting);

      final postRevokeZonedCalls = harness.methodCalls
          .skip(callsBeforeRevoke)
          .where((c) => c.method == 'zonedSchedule');
      expect(postRevokeZonedCalls, isEmpty);
    });
  });
}
