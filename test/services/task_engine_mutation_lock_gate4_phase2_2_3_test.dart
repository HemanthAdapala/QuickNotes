import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:quick_notes/controllers/backup_restore_controller.dart';
import 'package:quick_notes/models/notification_action.dart';
import 'package:quick_notes/models/notification_payload.dart';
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
import 'package:quick_notes/services/backup/backup_manifest.dart';
import 'package:quick_notes/services/backup/backup_operation_lock.dart';
import 'package:quick_notes/services/backup/backup_storage_adapter.dart';
import 'package:quick_notes/services/backup/remote_backup_metadata.dart';
import 'package:quick_notes/services/backup/restore_engine.dart';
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

class _FakeBackupStorageAdapter implements BackupStorageAdapter {
  @override
  Future<void> deleteBackup(String remoteFileId) async {}

  @override
  Future<File> downloadBackup({
    required String remoteFileId,
    required File destinationLocalFile,
  }) async {
    throw UnimplementedError();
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

/// Controlled SqliteTasksRepository double with barrier & fault injection + lock observation.
class _ControlledTasksRepository extends SqliteTasksRepository {
  Completer<void>? insertStarted;
  Completer<void>? insertGate;
  Completer<void>? secondInsertStarted;
  Completer<void>? secondInsertGate;
  bool throwOnInsert = false;
  bool throwOnUpdate = false;
  bool throwOnDelete = false;

  int insertCount = 0;
  int activeConcurrentWrites = 0;
  int maxConcurrentWrites = 0;
  final List<String> writeEvents = [];

  bool? lockHeldDuringInsert;
  String? operationDuringInsert;
  bool? lockHeldDuringUpdate;
  String? operationDuringUpdate;
  bool? lockHeldDuringDelete;
  String? operationDuringDelete;
  bool? lockHeldBetweenConcurrentInserts;

  _ControlledTasksRepository();

  @override
  Future<int> insertTask(TaskItem task) async {
    insertCount++;
    final currentCall = insertCount;
    activeConcurrentWrites++;
    if (activeConcurrentWrites > maxConcurrentWrites) {
      maxConcurrentWrites = activeConcurrentWrites;
    }
    writeEvents.add('insert_start:$currentCall:${task.title}');

    try {
      lockHeldDuringInsert = BackupOperationLock().isLocked;
      operationDuringInsert = BackupOperationLock().currentOperation;

      if (throwOnInsert) {
        throw StateError('Simulated SQLite insertTask failure');
      }

      if (currentCall == 1) {
        if (insertStarted != null && !insertStarted!.isCompleted) {
          insertStarted!.complete();
        }
        if (insertGate != null) {
          await insertGate!.future;
        }
      } else if (currentCall == 2) {
        lockHeldBetweenConcurrentInserts = BackupOperationLock().isLocked;
        if (secondInsertStarted != null && !secondInsertStarted!.isCompleted) {
          secondInsertStarted!.complete();
        }
        if (secondInsertGate != null) {
          await secondInsertGate!.future;
        }
      }

      return await super.insertTask(task);
    } finally {
      activeConcurrentWrites--;
      writeEvents.add('insert_end:$currentCall:${task.title}');
    }
  }

  @override
  Future<int> updateTask(TaskItem task) async {
    lockHeldDuringUpdate = BackupOperationLock().isLocked;
    operationDuringUpdate = BackupOperationLock().currentOperation;
    if (throwOnUpdate) {
      throw StateError('Simulated SQLite updateTask failure');
    }
    return super.updateTask(task);
  }

  @override
  Future<int> deleteTask(String id) async {
    lockHeldDuringDelete = BackupOperationLock().isLocked;
    operationDuringDelete = BackupOperationLock().currentOperation;
    if (throwOnDelete) {
      throw StateError('Simulated SQLite deleteTask failure');
    }
    return super.deleteTask(id);
  }
}

/// Controlled DetailedReminderScheduler double with barrier & fault injection + lock observation.
class _ControlledScheduler implements DetailedReminderScheduler {
  final AndroidReminderScheduler _delegate;

  Completer<void>? scheduleStarted;
  Completer<void>? scheduleGate;
  Completer<void>? cancelStarted;
  Completer<void>? cancelGate;
  bool throwOnSchedule = false;
  bool throwOnCancel = false;

  bool? lockHeldDuringSchedule;
  String? operationDuringSchedule;
  bool? lockHeldDuringCancel;
  String? operationDuringCancel;

  _ControlledScheduler(this._delegate);

  @override
  Future<void> initialize() => _delegate.initialize();

  @override
  Future<bool> scheduleReminder(TaskItem task) async {
    lockHeldDuringSchedule = BackupOperationLock().isLocked;
    operationDuringSchedule = BackupOperationLock().currentOperation;
    if (scheduleStarted != null && !scheduleStarted!.isCompleted) {
      scheduleStarted!.complete();
    }
    if (scheduleGate != null) {
      await scheduleGate!.future;
    }
    if (throwOnSchedule) {
      throw StateError('Simulated scheduleReminder failure');
    }
    return _delegate.scheduleReminder(task);
  }

  @override
  Future<ReminderScheduleResult> scheduleReminderDetailed(
    TaskItem task, {
    bool preserveExistingOnFailure = false,
  }) async {
    lockHeldDuringSchedule = BackupOperationLock().isLocked;
    operationDuringSchedule = BackupOperationLock().currentOperation;
    if (scheduleStarted != null && !scheduleStarted!.isCompleted) {
      scheduleStarted!.complete();
    }
    if (scheduleGate != null) {
      await scheduleGate!.future;
    }
    if (throwOnSchedule) {
      throw StateError('Simulated scheduleReminderDetailed failure');
    }
    return _delegate.scheduleReminderDetailed(
      task,
      preserveExistingOnFailure: preserveExistingOnFailure,
    );
  }

  @override
  Future<void> cancelReminder(int notificationId) async {
    lockHeldDuringCancel = BackupOperationLock().isLocked;
    operationDuringCancel = BackupOperationLock().currentOperation;
    if (cancelStarted != null && !cancelStarted!.isCompleted) {
      cancelStarted!.complete();
    }
    if (cancelGate != null) {
      await cancelGate!.future;
    }
    if (throwOnCancel) {
      throw StateError('Simulated cancelReminder failure');
    }
    return _delegate.cancelReminder(notificationId);
  }

  @override
  Future<List<int>> getPendingNotificationIds() =>
      _delegate.getPendingNotificationIds();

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

/// Top-level isolate entrypoint for cross-isolate lock contention probes.
Future<void> _isolateContentionEntrypoint(List<dynamic> args) async {
  final SendPort replyPort = args[0] as SendPort;
  final String lockFilePath = args[1] as String;
  final String userId = args[2] as String;

  final commandPort = ReceivePort();
  final lock = BackupOperationLock();
  final targetFile = File(lockFilePath);

  replyPort.send(<String, dynamic>{
    'event': 'ready',
    'commandPort': commandPort.sendPort,
  });

  await for (final msg in commandPort) {
    if (msg == 'probe') {
      final lockedGlobally = await lock.isLockedGlobally(lockFile: targetFile);
      final acquired = await lock.acquire(
        operation: 'manual_restore',
        userId: userId,
        lockFile: targetFile,
      );
      replyPort.send(<String, dynamic>{
        'event': 'probe_result',
        'lockedGlobally': lockedGlobally,
        'acquired': acquired,
      });
    } else if (msg == 'release') {
      await lock.release();
      replyPort.send(<String, dynamic>{'event': 'released'});
    } else if (msg == 'exit') {
      await lock.release();
      commandPort.close();
      replyPort.send(<String, dynamic>{'event': 'exited'});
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

  const userA = 'usr_gate4_p223_a';

  late Directory tempTestDir;
  late Directory tempBackupDir;
  late Directory tempDocsDir;
  late File customLockFile;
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
    String title = 'Gate 4 Phase 2.2.3 Task',
    String description = 'Gate 4 Phase 2.2.3 Description',
    DateTime? dueDate,
    DateTime? reminderTime,
    TaskStatus status = TaskStatus.scheduled,
    bool reminderEnabled = true,
    ReminderMode reminderMode = ReminderMode.alarm,
    bool completed = false,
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
      reminderEnabled: reminderEnabled,
      reminderMode: reminderMode,
      reminderTime: reminderEnabled ? targetReminder : null,
      notificationId: notificationId,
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

  RestoreEngine createRestoreEngine() {
    return RestoreEngine(
      dbService: DatabaseService.instance,
      sessionManager: SessionManager(),
      backupEngine: createBackupEngine(),
    );
  }

  Future<String> createBackupForTasks(
    String userId,
    List<TaskItem> tasks, {
    bool clearUserDataAfterBackup = true,
  }) async {
    await initSession(userId);
    await seedTasksInSqlite(tasks);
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

  Future<TaskEngine> createInitializedEngine({
    TasksRepository? repository,
    ReminderScheduler? scheduler,
    ClockService? clock,
  }) async {
    final engine = TaskEngine(
      repository: repository ?? SqliteTasksRepository(),
      scheduler: scheduler ?? AndroidReminderScheduler(),
      clock: clock,
      customDocumentsDir: tempDocsDir,
    );
    await engine.initialize();
    return engine;
  }

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    tempTestDir =
        Directory.systemTemp.createTempSync('qnb_gate4_p223_test_');
    tempBackupDir = Directory(p.join(tempTestDir.path, 'backups'))
      ..createSync(recursive: true);
    tempDocsDir = Directory(p.join(tempTestDir.path, 'docs'))
      ..createSync(recursive: true);
    customLockFile = File(p.join(tempTestDir.path, 'backup_op.lock'));

    pathProviderException = null;
    BackupOperationLock().resetLocalState();
    BackupOperationLock().setCustomLockFile(customLockFile);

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
    BackupOperationLock().resetLocalState();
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

  group('Group A — Task Mutation vs Restore', () {
    test(
        'A.1 Task mutation begins first (paused on Completer) -> BackupOperationLock.acquire(manual_restore) returns false and BackupRestoreController.restoreBackup is blocked until mutation finishes, then restore acquires cleanly',
        () async {
      final now = DateTime.now().toUtc();
      final backupTask = buildTask(
        id: 'a1-backup-task',
        notificationId: 5101,
        reminderTime: now.add(const Duration(hours: 3)),
      );
      final backupPath = await createBackupForTasks(userA, [backupTask]);

      final insertStarted = Completer<void>();
      final insertGate = Completer<void>();
      final controlledRepo = _ControlledTasksRepository()
        ..insertStarted = insertStarted
        ..insertGate = insertGate;
      final engine = await createInitializedEngine(repository: controlledRepo);

      final controller = BackupRestoreController(
        backupEngine: createBackupEngine(),
        restoreEngine: createRestoreEngine(),
        storageAdapter: _FakeBackupStorageAdapter(),
        sessionManager: SessionManager(),
      );

      final createFuture = engine.createTask(
        title: 'A.1 In-flight Foreground Mutation',
        reminderTime: now.add(const Duration(hours: 2)),
        reminderEnabled: true,
      );
      await insertStarted.future;

      expect(BackupOperationLock().isLocked, isTrue);
      expect(
        BackupOperationLock().currentOperation,
        BackupOperationLock.taskMutationOperation,
      );

      // Direct lock acquire for manual_restore must fail while mutation holds lock.
      final directAcquire = await BackupOperationLock().acquire(
        operation: 'manual_restore',
        userId: userA,
      );
      expect(directAcquire, isFalse);

      // BackupRestoreController.restoreBackup must also be blocked cleanly.
      final blockedRestoreResult = await controller.restoreBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(blockedRestoreResult, isNull);
      expect(controller.errorMessage, isNotNull);

      // Release mutation barrier and await completion.
      insertGate.complete();
      final createdTask = await createFuture;
      expect(createdTask.title, 'A.1 In-flight Foreground Mutation');
      expect(BackupOperationLock().isLocked, isFalse);

      // Now restore acquires cleanly and succeeds.
      final restoreResult = await controller.restoreBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(restoreResult, isNotNull);
      expect(restoreResult!.success, isTrue);
      expect(BackupOperationLock().isLocked, isFalse);
      engine.dispose();
    });

    test(
        'A.2 Restore begins first (manual_restore) -> createTask, updateTask, toggleCompletion, deleteTask, snoozeTask all throw RestoreInProgressException',
        () async {
      await initSession(userA);
      final now = DateTime.now().toUtc();
      final existingTask = buildTask(
        id: 'a2-existing-task',
        notificationId: 5201,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([existingTask]);

      final engine = await createInitializedEngine();
      final acquired = await BackupOperationLock().acquire(
        operation: 'manual_restore',
        userId: userA,
      );
      expect(acquired, isTrue);

      await expectLater(
        () => engine.createTask(
          title: 'Blocked Create',
          reminderTime: now.add(const Duration(hours: 1)),
        ),
        throwsA(isA<RestoreInProgressException>()),
      );
      await expectLater(
        () => engine.updateTask(existingTask.copyWith(title: 'Blocked Update')),
        throwsA(isA<RestoreInProgressException>()),
      );
      await expectLater(
        () => engine.toggleCompletion(existingTask.id),
        throwsA(isA<RestoreInProgressException>()),
      );
      await expectLater(
        () => engine.deleteTask(existingTask.id),
        throwsA(isA<RestoreInProgressException>()),
      );
      await expectLater(
        () => engine.snoozeTask(existingTask.id, const Duration(minutes: 15)),
        throwsA(isA<RestoreInProgressException>()),
      );

      await BackupOperationLock().release();
      engine.dispose();
    });

    test(
        'A.3 Task mutation holds BackupOperationLock (isLocked == true, currentOperation == task_mutation) throughout BOTH SQLite write AND alarm scheduling/cancellation',
        () async {
      await initSession(userA);
      final now = DateTime.now().toUtc();
      final controlledRepo = _ControlledTasksRepository();
      final controlledScheduler =
          _ControlledScheduler(AndroidReminderScheduler());
      final engine = await createInitializedEngine(
        repository: controlledRepo,
        scheduler: controlledScheduler,
      );

      final created = await engine.createTask(
        title: 'A.3 Spy Task',
        reminderTime: now.add(const Duration(hours: 2)),
        reminderEnabled: true,
      );

      expect(controlledRepo.lockHeldDuringInsert, isTrue);
      expect(
        controlledRepo.operationDuringInsert,
        BackupOperationLock.taskMutationOperation,
      );
      expect(controlledScheduler.lockHeldDuringSchedule, isTrue);
      expect(
        controlledScheduler.operationDuringSchedule,
        BackupOperationLock.taskMutationOperation,
      );
      expect(BackupOperationLock().isLocked, isFalse);

      await engine.deleteTask(created.id);

      expect(controlledRepo.lockHeldDuringDelete, isTrue);
      expect(
        controlledRepo.operationDuringDelete,
        BackupOperationLock.taskMutationOperation,
      );
      expect(controlledScheduler.lockHeldDuringCancel, isTrue);
      expect(
        controlledScheduler.operationDuringCancel,
        BackupOperationLock.taskMutationOperation,
      );
      expect(BackupOperationLock().isLocked, isFalse);
      engine.dispose();
    });

    test('A.4 Alarm scheduling exception releases the lock cleanly', () async {
      await initSession(userA);
      final now = DateTime.now().toUtc();
      final controlledScheduler =
          _ControlledScheduler(AndroidReminderScheduler())
            ..throwOnSchedule = true;
      final engine =
          await createInitializedEngine(scheduler: controlledScheduler);

      await expectLater(
        () => engine.createTask(
          title: 'A.4 Failing Schedule',
          reminderTime: now.add(const Duration(hours: 2)),
          reminderEnabled: true,
        ),
        throwsA(isA<StateError>()),
      );

      expect(BackupOperationLock().isLocked, isFalse);
      expect(BackupOperationLock().currentOperation, isNull);
      engine.dispose();
    });

    test('A.5 SQLite repository exception releases the lock cleanly', () async {
      await initSession(userA);
      final now = DateTime.now().toUtc();
      final controlledRepo = _ControlledTasksRepository()..throwOnInsert = true;
      final engine = await createInitializedEngine(repository: controlledRepo);

      await expectLater(
        () => engine.createTask(
          title: 'A.5 Failing Insert',
          reminderTime: now.add(const Duration(hours: 2)),
          reminderEnabled: true,
        ),
        throwsA(isA<StateError>()),
      );

      expect(BackupOperationLock().isLocked, isFalse);
      expect(BackupOperationLock().currentOperation, isNull);
      engine.dispose();
    });

    test(
        'A.6 Concurrent foreground mutations remain serialized via _enqueueSerial while sharing ref-counted task_mutation lock, and release only after last mutation finishes',
        () async {
      await initSession(userA);
      final now = DateTime.now().toUtc();
      final insert1Started = Completer<void>();
      final insert1Gate = Completer<void>();
      final insert2Started = Completer<void>();
      final insert2Gate = Completer<void>();

      final controlledRepo = _ControlledTasksRepository()
        ..insertStarted = insert1Started
        ..insertGate = insert1Gate
        ..secondInsertStarted = insert2Started
        ..secondInsertGate = insert2Gate;
      final engine = await createInitializedEngine(repository: controlledRepo);

      final future1 = engine.createTask(
        title: 'A.6 First',
        reminderTime: now.add(const Duration(hours: 2)),
        reminderEnabled: true,
      );
      await insert1Started.future;

      final future2 = engine.createTask(
        title: 'A.6 Second',
        reminderTime: now.add(const Duration(hours: 3)),
        reminderEnabled: true,
      );

      // Give microtasks a chance to enqueue future2; it must NOT enter insertTask yet.
      await Future<void>.delayed(const Duration(milliseconds: 25));
      expect(insert2Started.isCompleted, isFalse);
      expect(controlledRepo.maxConcurrentWrites, 1);

      // Complete first mutation; lock must stay held for second mutation.
      insert1Gate.complete();
      await insert2Started.future;
      expect(controlledRepo.lockHeldBetweenConcurrentInserts, isTrue);
      expect(BackupOperationLock().isLocked, isTrue);
      expect(
        BackupOperationLock().currentOperation,
        BackupOperationLock.taskMutationOperation,
      );

      insert2Gate.complete();
      final results = await Future.wait([future1, future2]);
      expect(results.length, 2);
      expect(controlledRepo.maxConcurrentWrites, 1);
      expect(
        controlledRepo.writeEvents,
        [
          'insert_start:1:A.6 First',
          'insert_end:1:A.6 First',
          'insert_start:2:A.6 Second',
          'insert_end:2:A.6 Second',
        ],
      );
      expect(BackupOperationLock().isLocked, isFalse);
      expect(BackupOperationLock().currentOperation, isNull);
      engine.dispose();
    });
  });

  group('Group B — Background Actions', () {
    test('B.1 Background Mark Done during restore returns restoreInProgress',
        () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      await initSession(userA);

      final task = buildTask(
        id: 'b1-done-task',
        notificationId: 6101,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([task]);
      harness.seedPendingAlarm(6101);

      expect(
        await BackupOperationLock().acquire(
          operation: 'manual_restore',
          userId: userA,
        ),
        isTrue,
      );

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 6101,
          taskId: task.id,
          action: NotificationAction.done,
          payloadNotificationId: 6101,
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.restoreInProgress);
      final after = await readTaskById(task.id);
      expect(after?.completed, isFalse);
      expect(harness.alarmManagerTriggers.containsKey(6101), isTrue);
    });

    test('B.2 Background Snooze during restore returns restoreInProgress',
        () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      await initSession(userA);

      final originalReminder = now.add(const Duration(hours: 2));
      final task = buildTask(
        id: 'b2-snooze-task',
        notificationId: 6201,
        reminderTime: originalReminder,
      );
      await seedTasksInSqlite([task]);
      harness.seedPendingAlarm(6201);

      expect(
        await BackupOperationLock().acquire(
          operation: 'manual_restore',
          userId: userA,
        ),
        isTrue,
      );

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 6201,
          taskId: task.id,
          action: NotificationAction.snooze,
          payloadNotificationId: 6201,
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.restoreInProgress);
      final after = await readTaskById(task.id);
      expect(after?.reminderTime, originalReminder);
      expect(harness.alarmManagerTriggers.containsKey(6201), isTrue);
    });

    test(
        'B.3 Background action while foreground TaskEngine mutation owns task_mutation (paused on Completer) returns restoreInProgress without mutating SQLite',
        () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      await initSession(userA);

      final bgTask = buildTask(
        id: 'b3-bg-target',
        notificationId: 6301,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([bgTask]);

      final insertStarted = Completer<void>();
      final insertGate = Completer<void>();
      final controlledRepo = _ControlledTasksRepository()
        ..insertStarted = insertStarted
        ..insertGate = insertGate;
      final engine = await createInitializedEngine(repository: controlledRepo);

      final fgFuture = engine.createTask(
        title: 'B.3 Foreground Owner',
        reminderTime: now.add(const Duration(hours: 3)),
      );
      await insertStarted.future;

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 6301,
          taskId: bgTask.id,
          action: NotificationAction.done,
          payloadNotificationId: 6301,
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.restoreInProgress);
      final after = await readTaskById(bgTask.id);
      expect(after?.completed, isFalse);

      insertGate.complete();
      await fgFuture;
      engine.dispose();
    });

    test('B.4 Background action after restore completion executes normally',
        () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);

      final restoredTask = buildTask(
        id: 'b4-restored-task',
        notificationId: 6401,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      final backupPath = await createBackupForTasks(userA, [restoredTask]);

      final controller = BackupRestoreController(
        backupEngine: createBackupEngine(),
        restoreEngine: createRestoreEngine(),
        storageAdapter: _FakeBackupStorageAdapter(),
        sessionManager: SessionManager(),
      );
      final restoreResult = await controller.restoreBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(restoreResult?.success, isTrue);
      expect(BackupOperationLock().isLocked, isFalse);

      final restoredAfter = await readTaskById(restoredTask.id);
      expect(restoredAfter, isNotNull);
      final restoredNotificationId = restoredAfter!.notificationId;

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: restoredNotificationId,
          taskId: restoredTask.id,
          action: NotificationAction.done,
          payloadNotificationId: restoredNotificationId,
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.executed);
      final after = await readTaskById(restoredTask.id);
      expect(after?.completed, isTrue);
    });

    test('B.5 Lock acquisition failure never executes an action', () async {
      final now = DateTime.now().toUtc();
      NotificationActionHandler.clockOverride = TestClock(now);
      NotificationActionHandler.customDocumentsDirOverride = null;
      BackupOperationLock().setCustomLockFile(null);
      await initSession(userA);

      final task = buildTask(
        id: 'b5-lock-failure-task',
        notificationId: 6501,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([task]);
      harness.seedPendingAlarm(6501);

      pathProviderException =
          MissingPluginException('Simulated path_provider failure');

      final outcome =
          await NotificationActionHandler.handleBackgroundResponseWithOutcome(
        buildResponse(
          id: 6501,
          taskId: task.id,
          action: NotificationAction.done,
          payloadNotificationId: 6501,
        ),
      );

      expect(outcome.status, BackgroundActionOutcomeStatus.databaseFailure);
      final after = await readTaskById(task.id);
      expect(after?.completed, isFalse);
      expect(harness.alarmManagerTriggers.containsKey(6501), isTrue);
      expect(BackupOperationLock().isLocked, isFalse);
    });
  });

  group('Group C — Restore Completion', () {
    test(
        'C.1 BackupOperationLock.runWithRestoreCompletionCallback allows TaskEngine.reloadFromRepository() and TasksProvider.refresh() without deadlock while keeping BackupOperationLock held',
        () async {
      await initSession(userA);
      final now = DateTime.now().toUtc();
      final task = buildTask(
        id: 'c1-task',
        notificationId: 7101,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedTasksInSqlite([task]);

      final engine = await createInitializedEngine();
      final provider = TasksProvider(engine: engine);
      await provider.refresh();

      expect(
        await BackupOperationLock().acquire(
          operation: 'manual_restore',
          userId: userA,
        ),
        isTrue,
      );

      bool? lockHeldDuringReload;
      bool? inCallbackDuringReload;
      await BackupOperationLock().runWithRestoreCompletionCallback(() async {
        lockHeldDuringReload = BackupOperationLock().isLocked;
        inCallbackDuringReload =
            BackupOperationLock().isInRestoreCompletionCallback;
        await engine.reloadFromRepository();
        await provider.refresh();
      });

      expect(lockHeldDuringReload, isTrue);
      expect(inCallbackDuringReload, isTrue);
      expect(engine.tasks.map((t) => t.id), contains('c1-task'));
      expect(provider.tasks.map((t) => t.id), contains('c1-task'));
      expect(BackupOperationLock().isLocked, isTrue);
      expect(BackupOperationLock().isInRestoreCompletionCallback, isFalse);

      await BackupOperationLock().release();
      provider.dispose();
    });

    test(
        'C.2 Unrelated operations outside the callback Zone (concurrent engine.createTask and spawned Isolate.spawn acquire()) remain blocked during the callback',
        () async {
      await initSession(userA);
      final now = DateTime.now().toUtc();
      final engine = await createInitializedEngine();

      expect(
        await BackupOperationLock().acquire(
          operation: 'manual_restore',
          userId: userA,
        ),
        isTrue,
      );

      final replyPort = ReceivePort();
      final isolate = await Isolate.spawn(
        _isolateContentionEntrypoint,
        [replyPort.sendPort, customLockFile.path, userA],
      );
      final events = StreamIterator<dynamic>(replyPort);
      expect(await events.moveNext(), isTrue);
      final readyMsg = events.current as Map<String, dynamic>;
      final SendPort commandPort = readyMsg['commandPort'] as SendPort;

      Object? outsideZoneCreateError;
      Map<String, dynamic>? isolateProbeDuringCallback;

      await BackupOperationLock().runWithRestoreCompletionCallback(() async {
        // Unrelated createTask in Zone.root (outside the callback Zone) must be blocked.
        await Zone.root.run(() async {
          try {
            await engine.createTask(
              title: 'C.2 Outside Zone Mutation',
              reminderTime: now.add(const Duration(hours: 2)),
            );
          } catch (e) {
            outsideZoneCreateError = e;
          }
        });

        // Spawned isolate trying to acquire lock must also be blocked.
        commandPort.send('probe');
        expect(await events.moveNext(), isTrue);
        isolateProbeDuringCallback = events.current as Map<String, dynamic>;
      });

      expect(outsideZoneCreateError, isA<RestoreInProgressException>());
      expect(isolateProbeDuringCallback?['lockedGlobally'], isTrue);
      expect(isolateProbeDuringCallback?['acquired'], isFalse);

      commandPort.send('exit');
      await events.moveNext();
      await events.cancel();
      replyPort.close();
      isolate.kill(priority: Isolate.immediate);

      await BackupOperationLock().release();
      engine.dispose();
    });

    test(
        'C.3 Lock releases after callback success, and also releases when the callback throws an exception',
        () async {
      final now = DateTime.now().toUtc();
      final backupTask = buildTask(
        id: 'c3-task',
        notificationId: 7301,
        reminderTime: now.add(const Duration(hours: 2)),
      );
      final backupPath = await createBackupForTasks(userA, [backupTask]);

      // Success callback path
      var callbackRan = false;
      final successController = BackupRestoreController(
        backupEngine: createBackupEngine(),
        restoreEngine: createRestoreEngine(),
        storageAdapter: _FakeBackupStorageAdapter(),
        sessionManager: SessionManager(),
        onRestoreCompleted: () async {
          expect(BackupOperationLock().isLocked, isTrue);
          expect(BackupOperationLock().isInRestoreCompletionCallback, isTrue);
          callbackRan = true;
        },
      );

      final successResult = await successController.restoreBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(successResult?.success, isTrue);
      expect(callbackRan, isTrue);
      expect(BackupOperationLock().isLocked, isFalse);
      expect(BackupOperationLock().isInRestoreCompletionCallback, isFalse);

      // Throwing callback path: restoreBackup rethrows or completes, and lock MUST be released.
      final throwingController = BackupRestoreController(
        backupEngine: createBackupEngine(),
        restoreEngine: createRestoreEngine(),
        storageAdapter: _FakeBackupStorageAdapter(),
        sessionManager: SessionManager(),
        onRestoreCompleted: () async {
          expect(BackupOperationLock().isLocked, isTrue);
          expect(BackupOperationLock().isInRestoreCompletionCallback, isTrue);
          throw StateError('Simulated onRestoreCompleted failure');
        },
      );

      await expectLater(
        () => throwingController.restoreBackup(
          backupFilePath: backupPath,
          customDocumentsDir: tempDocsDir,
        ),
        throwsA(isA<StateError>()),
      );
      expect(BackupOperationLock().isLocked, isFalse);
      expect(BackupOperationLock().isInRestoreCompletionCallback, isFalse);
    });
  });

  group('Group D — Reentrancy, Deadlocks & Real Isolate Contention', () {
    test(
        'D.1 Nested same-owner task_mutation lock acquisitions increment/decrement ref-count cleanly without deadlock or premature unlock',
        () async {
      final lock = BackupOperationLock();

      expect(
        await lock.acquire(
          operation: BackupOperationLock.taskMutationOperation,
          userId: userA,
        ),
        isTrue,
      );
      expect(lock.isLocked, isTrue);

      expect(
        await lock.acquire(
          operation: BackupOperationLock.taskMutationOperation,
          userId: userA,
        ),
        isTrue,
      );
      expect(
        await lock.acquire(
          operation: BackupOperationLock.taskMutationOperation,
          userId: userA,
        ),
        isTrue,
      );

      // Cross-operation acquire must still be rejected while ref-counted task_mutation is held.
      expect(
        await lock.acquire(operation: 'manual_restore', userId: userA),
        isFalse,
      );

      await lock.release();
      expect(lock.isLocked, isTrue);
      expect(
        lock.currentOperation,
        BackupOperationLock.taskMutationOperation,
      );

      await lock.release();
      expect(lock.isLocked, isTrue);
      expect(
        lock.currentOperation,
        BackupOperationLock.taskMutationOperation,
      );

      await lock.release();
      expect(lock.isLocked, isFalse);
      expect(lock.currentOperation, isNull);
    });

    test(
        'D.2 Real Isolate.spawn contending for same lock file while TaskEngine holds task_mutation on Completer barrier is blocked until mutation completes, then succeeds',
        () async {
      await initSession(userA);
      final now = DateTime.now().toUtc();

      final insertStarted = Completer<void>();
      final insertGate = Completer<void>();
      final controlledRepo = _ControlledTasksRepository()
        ..insertStarted = insertStarted
        ..insertGate = insertGate;
      final engine = await createInitializedEngine(repository: controlledRepo);

      final replyPort = ReceivePort();
      final isolate = await Isolate.spawn(
        _isolateContentionEntrypoint,
        [replyPort.sendPort, customLockFile.path, userA],
      );
      final events = StreamIterator<dynamic>(replyPort);
      expect(await events.moveNext(), isTrue);
      final readyMsg = events.current as Map<String, dynamic>;
      final SendPort commandPort = readyMsg['commandPort'] as SendPort;

      // Start TaskEngine mutation and pause on Completer barrier.
      final createFuture = engine.createTask(
        title: 'D.2 Isolate Contention Owner',
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await insertStarted.future;

      // Spawned isolate probes lock while TaskEngine holds task_mutation.
      commandPort.send('probe');
      expect(await events.moveNext(), isTrue);
      final blockedProbe = events.current as Map<String, dynamic>;
      expect(blockedProbe['lockedGlobally'], isTrue);
      expect(blockedProbe['acquired'], isFalse);

      // Release TaskEngine barrier and wait for mutation to complete.
      insertGate.complete();
      await createFuture;
      expect(BackupOperationLock().isLocked, isFalse);

      // Spawned isolate probes again and now acquires cleanly.
      commandPort.send('probe');
      expect(await events.moveNext(), isTrue);
      final acquiredProbe = events.current as Map<String, dynamic>;
      expect(acquiredProbe['lockedGlobally'], isFalse);
      expect(acquiredProbe['acquired'], isTrue);

      commandPort.send('exit');
      await events.moveNext();
      await events.cancel();
      replyPort.close();
      isolate.kill(priority: Isolate.immediate);
      engine.dispose();
    });
  });
}
