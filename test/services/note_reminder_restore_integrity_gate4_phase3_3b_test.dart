import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:quick_notes/models/folder.dart';
import 'package:quick_notes/models/note.dart';
import 'package:quick_notes/models/notification_payload.dart';
import 'package:quick_notes/models/notification_type.dart';
import 'package:quick_notes/models/reminder_mode.dart';
import 'package:quick_notes/models/session_type.dart';
import 'package:quick_notes/models/task_item.dart';
import 'package:quick_notes/models/task_status.dart';
import 'package:quick_notes/providers/notes_provider.dart';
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
import 'package:quick_notes/services/note_notification_id_store.dart';
import 'package:quick_notes/services/note_reminder_reconciler.dart';
import 'package:quick_notes/services/notification_action_handler.dart';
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
  bool throwOnPendingRequests = false;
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
        osChannels.putIfAbsent(
          channelId,
          () => {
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
          },
        );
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
        if (throwOnPendingRequests) {
          throw PlatformException(
            code: 'pending_failed',
            message: 'Simulated pendingNotificationRequests failure',
          );
        }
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

  List<Map<String, dynamic>> noteEntriesForUser(String userId) {
    return scheduledNotificationsCache.values.where((entry) {
      final decoded = NotificationPayload.tryDecode(entry['payload'] as String?);
      return decoded != null &&
          decoded.type == NotificationType.note &&
          decoded.userId == userId;
    }).toList();
  }

  List<Map<String, dynamic>> taskEntriesForUser(String userId) {
    return scheduledNotificationsCache.values.where((entry) {
      final decoded = NotificationPayload.tryDecode(entry['payload'] as String?);
      return decoded != null &&
          decoded.type == NotificationType.task &&
          decoded.userId == userId;
    }).toList();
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
  const permissionChannel =
      MethodChannel('flutter.baseflow.com/permissions/methods');
  const homeWidgetChannel = MethodChannel('home_widget');

  const userA = 'usr_gate4_p3_3b_a';
  const userB = 'usr_gate4_p3_3b_b';

  late Directory tempTestDir;
  late Directory tempBackupDir;
  late Directory tempDocsDir;
  late _MockAndroidPlatformHarness harness;

  Future<void> resetAllToColdState() async {
    await DatabaseService.instance.resetForTesting();
    SessionManager().resetForTesting();
    AndroidReminderScheduler().resetForTesting();
    NotificationActionHandler.resetForTesting();
    NotificationActionHandler.clockOverride = null;
  }

  Future<void> initSession(String userId) async {
    final session = SessionManager();
    await session.init();
    await session.saveSession(
      userId: userId,
      sessionType: SessionType.offline,
    );
  }

  Note buildNote({
    required String id,
    String userId = userA,
    String title = 'Note Title',
    String content = 'Note Body',
    DateTime? reminderTime,
    bool isDeleted = false,
    bool isLocked = false,
    String? folderId,
  }) {
    final now = DateTime.now().toUtc();
    return Note(
      id: id,
      userId: userId,
      title: title,
      content: content,
      tags: const [],
      attachments: const [],
      isLocked: isLocked,
      reminderTime: reminderTime,
      createdAt: now.subtract(const Duration(hours: 2)),
      updatedAt: now.subtract(const Duration(hours: 1)),
      colorValue: 0xFFFFFFFF,
      isDeleted: isDeleted,
      deletedAt: isDeleted ? now.subtract(const Duration(minutes: 30)) : null,
      folderId: folderId,
    );
  }

  TaskItem buildTask({
    required String id,
    required int notificationId,
    String userId = userA,
    String title = 'Task Title',
    DateTime? reminderTime,
    TaskStatus status = TaskStatus.scheduled,
  }) {
    final nowUtc = DateTime.now().toUtc();
    final target = reminderTime ?? nowUtc.add(const Duration(hours: 3));
    return TaskItem(
      id: id,
      userId: userId,
      title: title,
      description: 'Task Description',
      dueDate: target,
      priority: 'High',
      status: status,
      completed: false,
      createdAt: nowUtc.subtract(const Duration(hours: 3)),
      updatedAt: nowUtc.subtract(const Duration(hours: 1)),
      reminderEnabled: true,
      reminderMode: ReminderMode.alarm,
      reminderTime: target,
      notificationId: notificationId,
    );
  }

  Folder buildFolder({
    required String id,
    String userId = userA,
    String name = 'Folder',
  }) {
    final now = DateTime.now().toUtc();
    return Folder(
      id: id,
      userId: userId,
      name: name,
      createdAt: now.subtract(const Duration(hours: 4)),
      updatedAt: now.subtract(const Duration(hours: 2)),
    );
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

  Future<void> seedFoldersInSqlite(List<Folder> folders) async {
    final db = await DatabaseService.instance.database;
    for (final folder in folders) {
      await db.insert(
        'folders',
        folder.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
  }

  Future<List<Note>> readAllNotesForUser(String userId) async {
    final db = await DatabaseService.instance.database;
    final rows = await db.query(
      'notes',
      where: 'userId = ?',
      whereArgs: [userId],
    );
    return rows.map(Note.fromMap).toList();
  }

  NoteNotificationIdStore createNoteIdStore() =>
      NoteNotificationIdStore(customDocumentsDir: tempDocsDir);

  NoteReminderReconciler createNoteReconciler() => NoteReminderReconciler(
        notesRepository: SqliteNotesRepository(),
        scheduler: AndroidReminderScheduler(),
        noteIdStore: createNoteIdStore(),
        sessionManager: SessionManager(),
      );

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
    bool Function()? forcePostCommitVerificationFailure,
    NoteReminderReconciler? noteReminderReconciler,
  }) {
    return RestoreEngine(
      dbService: DatabaseService.instance,
      sessionManager: SessionManager(),
      backupEngine: createBackupEngine(),
      forcePostCommitVerificationFailure: forcePostCommitVerificationFailure,
      noteReminderReconciler: noteReminderReconciler ?? createNoteReconciler(),
      noteIdStore: createNoteIdStore(),
    );
  }

  TaskEngine createTaskEngine({
    ClockService? clock,
    NoteReminderReconciler? noteReminderReconciler,
  }) {
    return TaskEngine(
      repository: SqliteTasksRepository(),
      clock: clock ?? TestClock(DateTime.now().toUtc()),
      scheduler: AndroidReminderScheduler(),
      customDocumentsDir: tempDocsDir,
      noteReminderReconciler: noteReminderReconciler ?? createNoteReconciler(),
    );
  }

  Future<String> createBackupForUser(
    String userId, {
    List<Note> notes = const [],
    List<TaskItem> tasks = const [],
    bool clearAfterBackup = true,
  }) async {
    await initSession(userId);
    if (notes.isNotEmpty) await seedNotesInSqlite(notes);
    if (tasks.isNotEmpty) await seedTasksInSqlite(tasks);

    final backupResult = await createBackupEngine().createBackup(
      customBackupDir: tempBackupDir,
      customDocumentsDir: tempDocsDir,
    );
    expect(backupResult.success, isTrue, reason: backupResult.error?.toString());

    if (clearAfterBackup) {
      final db = await DatabaseService.instance.database;
      await db.delete('notes', where: 'userId = ?', whereArgs: [userId]);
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
    tempTestDir = Directory.systemTemp.createTempSync('qnb_gate4_p3_3b_test_');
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
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(permissionChannel, (call) async {
      if (call.method == 'checkPermissionStatus') {
        return 1; // PermissionStatus.granted
      }
      if (call.method == 'requestPermissions') {
        final args = call.arguments as List?;
        final result = <int, int>{};
        if (args != null) {
          for (final item in args) {
            if (item is int) result[item] = 1;
          }
        }
        return result;
      }
      return 1;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(homeWidgetChannel, (call) async => null);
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
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(permissionChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(homeWidgetChannel, null);
    debugDefaultTargetPlatformOverride = null;

    if (tempTestDir.existsSync()) {
      try {
        tempTestDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  group('1. Restore', () {
    test(
        '1.1 Successful restore schedules valid future note reminders with persistent IDs, cancels obsolete pre-restore alarms, skips trashed/past notes, and keeps note/task IDs disjoint',
        () async {
      final now = DateTime.now().toUtc();

      // Backup contains:
      // - 1 valid future note
      // - 1 trashed future note (must NOT be scheduled)
      // - 1 past-due note (must NOT be scheduled)
      // - 1 valid future task (ID <= 2100000000)
      final backupNoteFuture = buildNote(
        id: 'note-backup-future',
        title: 'Backup Future Note',
        reminderTime: now.add(const Duration(hours: 4)),
      );
      final backupNoteTrashed = buildNote(
        id: 'note-backup-trashed',
        title: 'Backup Trashed Note',
        reminderTime: now.add(const Duration(hours: 5)),
        isDeleted: true,
      );
      final backupNotePast = buildNote(
        id: 'note-backup-past',
        title: 'Backup Past Note',
        reminderTime: now.subtract(const Duration(hours: 2)),
      );
      final backupTask = buildTask(
        id: 'task-backup-1',
        notificationId: 5001,
        reminderTime: now.add(const Duration(hours: 6)),
      );

      final backupPath = await createBackupForUser(
        userA,
        notes: [backupNoteFuture, backupNoteTrashed, backupNotePast],
        tasks: [backupTask],
      );

      // Seed obsolete pre-restore note + task in current DB and schedule them.
      final obsoleteNote = buildNote(
        id: 'note-obsolete-pre-restore',
        title: 'Obsolete Note',
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedNotesInSqlite([obsoleteNote]);
      final noteIdStore = createNoteIdStore();
      final obsoleteNoteNid = await noteIdStore.getOrAllocateId(
        userId: userA,
        noteId: obsoleteNote.id,
      );
      await createNoteReconciler().reconcileForActiveUser(nowOverride: now);
      expect(
        harness.scheduledNotificationsCache.containsKey(obsoleteNoteNid),
        isTrue,
      );

      // Perform restore + TaskEngine.initialize()
      final restoreResult = await createRestoreEngine().restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );
      expect(restoreResult.success, isTrue, reason: restoreResult.error?.message);

      final taskEngine = createTaskEngine(clock: TestClock(now));
      await taskEngine.initialize();

      // Obsolete pre-restore note reminder is cancelled.
      expect(
        harness.scheduledNotificationsCache.containsKey(obsoleteNoteNid),
        isFalse,
      );

      // Only the valid future note reminder is scheduled, with persistent ID in note range.
      final noteEntries = harness.noteEntriesForUser(userA);
      expect(noteEntries.length, equals(1));
      final restoredNoteNid = noteEntries.single['id'] as int;
      final persistedNid = await noteIdStore.getExistingId(
        userId: userA,
        noteId: backupNoteFuture.id,
      );
      expect(persistedNid, equals(restoredNoteNid));
      expect(
        restoredNoteNid,
        inInclusiveRange(
          NoteNotificationIdStore.minNoteId,
          NoteNotificationIdStore.maxNoteId,
        ),
      );

      // Task reminder is scheduled with ID strictly disjoint from note range.
      final taskEntries = harness.taskEntriesForUser(userA);
      expect(taskEntries.length, equals(1));
      final restoredTaskNid = taskEntries.single['id'] as int;
      expect(restoredTaskNid, lessThan(NoteNotificationIdStore.minNoteId));
      expect(restoredTaskNid, greaterThanOrEqualTo(1));
    });
  });

  group('2. Rollback', () {
    test(
        '2.1 Failed restore rolls back DB and returns note reminders to original pre-restore state',
        () async {
      final now = DateTime.now().toUtc();

      // Backup has a different note.
      final backupNote = buildNote(
        id: 'note-backup-only',
        title: 'Backup Note',
        reminderTime: now.add(const Duration(hours: 8)),
      );
      final backupPath = await createBackupForUser(
        userA,
        notes: [backupNote],
      );

      // Original pre-restore state has originalNote scheduled.
      final originalNote = buildNote(
        id: 'note-original-1',
        title: 'Original Note',
        reminderTime: now.add(const Duration(hours: 3)),
      );
      await seedNotesInSqlite([originalNote]);
      final originalNid = await createNoteIdStore().getOrAllocateId(
        userId: userA,
        noteId: originalNote.id,
      );
      await createNoteReconciler().reconcileForActiveUser(nowOverride: now);
      expect(harness.scheduledNotificationsCache.containsKey(originalNid), isTrue);

      // Force post-commit verification failure -> triggers rollback.
      final restoreResult = await createRestoreEngine(
        forcePostCommitVerificationFailure: () => true,
      ).restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );

      expect(restoreResult.success, isFalse);
      expect(restoreResult.rolledBack, isTrue);
      expect(
        restoreResult.error?.type,
        equals(RestoreErrorType.verificationFailed),
      );

      // DB rolled back to original note.
      final dbNotes = await readAllNotesForUser(userA);
      expect(dbNotes.map((n) => n.id), equals([originalNote.id]));

      // Original note reminder is still scheduled; backup note is not.
      final noteEntries = harness.noteEntriesForUser(userA);
      expect(noteEntries.length, equals(1));
      expect(noteEntries.single['id'], equals(originalNid));
      expect(noteEntries.single['title'], equals('Reminder: Original Note'));
    });

    test(
        '2.2 Rollback note reconciliation failure surfaces RestoreErrorType.rollbackFailed and preserves recovery evidence',
        () async {
      final now = DateTime.now().toUtc();

      final backupNote = buildNote(
        id: 'note-backup-rb-fail',
        reminderTime: now.add(const Duration(hours: 6)),
      );
      final backupPath = await createBackupForUser(
        userA,
        notes: [backupNote],
      );

      final originalNote = buildNote(
        id: 'note-orig-rb-fail',
        reminderTime: now.add(const Duration(hours: 2)),
      );
      await seedNotesInSqlite([originalNote]);
      await createNoteIdStore().getOrAllocateId(
        userId: userA,
        noteId: originalNote.id,
      );

      // Simulate OS failure during rollback note reconciliation.
      harness.onBeforeZonedSchedule = (id) {
        if (id >= NoteNotificationIdStore.minNoteId) {
          throw PlatformException(
            code: 'zoned_schedule_failed',
            message: 'Simulated rollback zonedSchedule failure',
          );
        }
      };

      final restoreResult = await createRestoreEngine(
        forcePostCommitVerificationFailure: () => true,
      ).restoreFromBackup(
        backupFilePath: backupPath,
        customDocumentsDir: tempDocsDir,
      );

      expect(restoreResult.success, isFalse);
      expect(
        restoreResult.error?.type,
        equals(RestoreErrorType.rollbackFailed),
      );

      // Both recovery journal and rollback-failure marker remain preserved.
      final journalFile = File(
        RestoreEngine.recoveryJournalPathForUser(tempDocsDir.path, userA),
      );
      final rollbackMarkerFile = File(
        RestoreEngine.rollbackFailedMarkerPathForUser(tempDocsDir.path, userA),
      );
      expect(journalFile.existsSync(), isTrue);
      expect(rollbackMarkerFile.existsSync(), isTrue);
    });
  });

  group('3. Crash Recovery', () {
    test(
        '3.1 Process interruption after commit recovers tasks and notes, preserves journal on note reconciler failure, is idempotent, and deletes journal only when both succeed',
        () async {
      final now = DateTime.now().toUtc();
      await initSession(userA);

      final restoredNote = buildNote(
        id: 'note-crash-recover-1',
        title: 'Recovered Note',
        reminderTime: now.add(const Duration(hours: 4)),
      );
      final restoredTask = buildTask(
        id: 'task-crash-recover-1',
        notificationId: 6101,
        title: 'Recovered Task',
        reminderTime: now.add(const Duration(hours: 5)),
      );
      await seedNotesInSqlite([restoredNote]);
      await seedTasksInSqlite([restoredTask]);

      // Simulate stale pre-restore note alarm still pending in OS.
      const staleOldNoteId = 2100000444;
      await AndroidReminderScheduler().initialize();
      await AndroidReminderScheduler().scheduleNoteReminder(
        notificationId: staleOldNoteId,
        noteId: 'stale-note-id',
        userId: userA,
        title: 'Stale Note',
        body: 'Should be cancelled',
        scheduledDate: now.add(const Duration(hours: 1)),
      );
      expect(
        harness.scheduledNotificationsCache.containsKey(staleOldNoteId),
        isTrue,
      );

      // Persist committed recovery journal simulating crash right after DB commit.
      final journalFile = File(
        RestoreEngine.recoveryJournalPathForUser(tempDocsDir.path, userA),
      );
      journalFile.writeAsStringSync(jsonEncode({
        'version': 1,
        'userId': userA,
        'stage': 'committed',
        'oldBaseNotificationIds': <int>[],
        'oldAllAssociatedIds': <int>[],
        'oldNoteNotificationIds': <int>[staleOldNoteId],
        'createdAt': now.toIso8601String(),
      }));

      // Step A: Note reconciliation fails during TaskEngine.initialize() ->
      // recovery journal MUST NOT be deleted even though task reconciliation succeeded.
      harness.onBeforeZonedSchedule = (id) {
        if (id >= NoteNotificationIdStore.minNoteId) {
          throw PlatformException(
            code: 'note_schedule_failed',
            message: 'Simulated note schedule error',
          );
        }
      };

      final engine1 = createTaskEngine(clock: TestClock(now));
      await engine1.initialize();

      expect(journalFile.existsSync(), isTrue);
      expect(harness.taskEntriesForUser(userA).length, equals(1));
      expect(harness.noteEntriesForUser(userA), isEmpty);
      expect(
        harness.scheduledNotificationsCache.containsKey(staleOldNoteId),
        isFalse,
      );

      // Step B: Clear fault and re-run TaskEngine.initialize() ->
      // both task and note reconciliation succeed and journal is deleted.
      harness.onBeforeZonedSchedule = null;
      final engine2 = createTaskEngine(clock: TestClock(now));
      await engine2.initialize();

      expect(journalFile.existsSync(), isFalse);
      expect(harness.taskEntriesForUser(userA).length, equals(1));
      expect(harness.noteEntriesForUser(userA).length, equals(1));
      final recoveredNoteId =
          harness.noteEntriesForUser(userA).single['id'] as int;

      // Step C: Repeated recovery (reloadFromRepository + reconcileForActiveUser)
      // is idempotent: no duplicate alarms or corrupted mappings.
      await engine2.reloadFromRepository();
      final reconcileOk =
          await createNoteReconciler().reconcileForActiveUser(nowOverride: now);
      expect(reconcileOk, isTrue);
      expect(harness.taskEntriesForUser(userA).length, equals(1));
      expect(harness.noteEntriesForUser(userA).length, equals(1));
      expect(
        harness.noteEntriesForUser(userA).single['id'],
        equals(recoveredNoteId),
      );
      expect(
        await createNoteIdStore().getExistingId(
          userId: userA,
          noteId: restoredNote.id,
        ),
        equals(recoveredNoteId),
      );
    });
  });

  group('4. Account Isolation', () {
    test(
        '4.1 Account switch and sign-out cancel only departing user note reminders (including trashed/unloaded), preserve tasks & other accounts, reconcile new account, and reject cross-account taps',
        () async {
      final now = DateTime.now().toUtc();
      final noteIdStore = createNoteIdStore();
      final reconciler = createNoteReconciler();

      // Seed User A notes (1 active, 1 trashed with prior mapping) + 1 task.
      await initSession(userA);
      final userANoteActive = buildNote(
        id: 'note-user-a-active',
        userId: userA,
        title: 'User A Active',
        reminderTime: now.add(const Duration(hours: 3)),
      );
      final userANoteTrashed = buildNote(
        id: 'note-user-a-trashed',
        userId: userA,
        title: 'User A Trashed',
        reminderTime: now.add(const Duration(hours: 4)),
        isDeleted: true,
      );
      await seedNotesInSqlite([userANoteActive, userANoteTrashed]);

      final nidAActive = await noteIdStore.getOrAllocateId(
        userId: userA,
        noteId: userANoteActive.id,
      );
      final nidATrashed = await noteIdStore.getOrAllocateId(
        userId: userA,
        noteId: userANoteTrashed.id,
      );

      // Schedule both User A note alarms + a User A task alarm + a User B note alarm.
      await AndroidReminderScheduler().initialize();
      await AndroidReminderScheduler().scheduleNoteReminder(
        notificationId: nidAActive,
        noteId: userANoteActive.id,
        userId: userA,
        title: userANoteActive.title,
        body: userANoteActive.content,
        scheduledDate: userANoteActive.reminderTime!,
      );
      await AndroidReminderScheduler().scheduleNoteReminder(
        notificationId: nidATrashed,
        noteId: userANoteTrashed.id,
        userId: userA,
        title: userANoteTrashed.title,
        body: userANoteTrashed.content,
        scheduledDate: userANoteTrashed.reminderTime!,
      );

      final userATask = buildTask(
        id: 'task-user-a-1',
        notificationId: 7001,
        userId: userA,
        reminderTime: now.add(const Duration(hours: 5)),
      );
      await AndroidReminderScheduler().scheduleReminder(userATask);

      const nidB = 2100000888;
      await AndroidReminderScheduler().scheduleNoteReminder(
        notificationId: nidB,
        noteId: 'note-user-b-pre',
        userId: userB,
        title: 'User B Pre-existing',
        body: 'User B Body',
        scheduledDate: now.add(const Duration(hours: 6)),
      );

      final notesProvider = NotesProvider(
        notesRepository: SqliteNotesRepository(),
        foldersRepository: SqliteFoldersRepository(),
        scheduler: AndroidReminderScheduler(),
        noteIdStore: noteIdStore,
        noteReconciler: reconciler,
      );
      addTearDown(notesProvider.dispose);
      await pumpEventQueue();

      // Cancel departing User A note reminders (simulates account switch / sign-out).
      await notesProvider.cancelAllScheduledReminders();

      // Both active and trashed User A note alarms are cancelled (0 note alarms for A).
      expect(harness.noteEntriesForUser(userA), isEmpty);
      expect(harness.scheduledNotificationsCache.containsKey(nidAActive), isFalse);
      expect(harness.scheduledNotificationsCache.containsKey(nidATrashed), isFalse);

      // User A task alarm and User B note alarm are untouched.
      expect(
        harness.scheduledNotificationsCache.containsKey(userATask.notificationId),
        isTrue,
      );
      expect(harness.scheduledNotificationsCache.containsKey(nidB), isTrue);

      // Switch to User B with a DB note and reconcile.
      await notesProvider.clearLocalState();
      await initSession(userB);
      final userBNote = buildNote(
        id: 'note-user-b-db',
        userId: userB,
        title: 'User B DB Note',
        reminderTime: now.add(const Duration(hours: 7)),
      );
      await seedNotesInSqlite([userBNote]);
      await notesProvider.loadNotes();
      final reconciledB = await notesProvider.reconcileReminders();
      expect(reconciledB, isTrue);

      final userBEntries = harness.noteEntriesForUser(userB);
      expect(userBEntries.length, equals(1));
      expect(userBEntries.single['title'], equals('Reminder: User B DB Note'));

      // Cross-account notification tap (User A payload while User B is active) is rejected.
      final emitted = <NotificationPayload>[];
      final sub = NotificationActionHandler.foregroundStream.listen(emitted.add);
      addTearDown(sub.cancel);

      NotificationActionHandler.handleForegroundResponse(
        NotificationResponse(
          notificationResponseType: NotificationResponseType.selectedNotification,
          id: nidAActive,
          payload: NotificationPayload.note(
            noteId: userANoteActive.id,
            userId: userA,
            notificationId: nidAActive,
          ).jsonEncodePayload(),
        ),
      );
      await pumpEventQueue();
      expect(emitted, isEmpty);
      expect(NotificationActionHandler.peekLastLaunchedPayload(), isNull);
    });
  });

  group('5. Lifecycle Cleanup', () {
    test(
        '5.1 importNote, deleteNote, emptyTrash, deleteFolder, and trashNote/restoreFromTrash manage alarms and NoteNotificationIdStore mappings accurately',
        () async {
      final now = DateTime.now().toUtc();
      await initSession(userA);

      final noteIdStore = createNoteIdStore();
      final notesProvider = NotesProvider(
        notesRepository: SqliteNotesRepository(),
        foldersRepository: SqliteFoldersRepository(),
        scheduler: AndroidReminderScheduler(),
        noteIdStore: noteIdStore,
        noteReconciler: createNoteReconciler(),
      );
      addTearDown(notesProvider.dispose);
      await pumpEventQueue();

      // 1. importNote schedules future non-deleted note reminder.
      final importedNote = buildNote(
        id: 'note-import-1',
        title: 'Imported Note',
        reminderTime: now.add(const Duration(hours: 3)),
      );
      await notesProvider.importNote(importedNote);
      final importedNid = await noteIdStore.getExistingId(
        userId: userA,
        noteId: importedNote.id,
      );
      expect(importedNid, isNotNull);
      expect(
        harness.scheduledNotificationsCache.containsKey(importedNid),
        isTrue,
      );

      // 2. trashNote cancels alarm but preserves NoteNotificationIdStore mapping;
      //    restoreFromTrash recovers the exact same notification ID.
      await notesProvider.trashNote(importedNote.id);
      expect(
        harness.scheduledNotificationsCache.containsKey(importedNid),
        isFalse,
      );
      expect(
        await noteIdStore.getExistingId(userId: userA, noteId: importedNote.id),
        equals(importedNid),
      );

      await notesProvider.restoreFromTrash(importedNote.id);
      expect(
        harness.scheduledNotificationsCache.containsKey(importedNid),
        isTrue,
      );
      expect(
        await noteIdStore.getExistingId(userId: userA, noteId: importedNote.id),
        equals(importedNid),
      );

      // 3. deleteNote cancels alarm and removes mapping.
      await notesProvider.deleteNote(importedNote.id);
      expect(
        harness.scheduledNotificationsCache.containsKey(importedNid),
        isFalse,
      );
      expect(
        await noteIdStore.getExistingId(userId: userA, noteId: importedNote.id),
        isNull,
      );

      // 4. emptyTrash cancels alarms and cleans mappings for purged trashed notes.
      final trashPurgeNote = buildNote(
        id: 'note-trash-purge-1',
        title: 'Trash Purge Note',
        reminderTime: now.add(const Duration(hours: 4)),
      );
      await notesProvider.importNote(trashPurgeNote);
      final purgeNid = await noteIdStore.getExistingId(
        userId: userA,
        noteId: trashPurgeNote.id,
      );
      expect(purgeNid, isNotNull);
      await notesProvider.trashNote(trashPurgeNote.id);
      expect(
        await noteIdStore.getExistingId(
          userId: userA,
          noteId: trashPurgeNote.id,
        ),
        equals(purgeNid),
      );
      await notesProvider.emptyTrash();
      expect(
        harness.scheduledNotificationsCache.containsKey(purgeNid),
        isFalse,
      );
      expect(
        await noteIdStore.getExistingId(
          userId: userA,
          noteId: trashPurgeNote.id,
        ),
        isNull,
      );

      // 5. deleteFolder cancels alarms and cleans mappings for active + trashed child notes.
      final folder = buildFolder(id: 'folder-cleanup-1', name: 'Cleanup Folder');
      await seedFoldersInSqlite([folder]);

      final folderActiveNote = buildNote(
        id: 'note-folder-active-1',
        title: 'Folder Active Note',
        folderId: folder.id,
        reminderTime: now.add(const Duration(hours: 5)),
      );
      final folderTrashedNote = buildNote(
        id: 'note-folder-trashed-1',
        title: 'Folder Trashed Note',
        folderId: folder.id,
        reminderTime: now.add(const Duration(hours: 6)),
      );
      await notesProvider.importNote(folderActiveNote);
      await notesProvider.importNote(folderTrashedNote);
      await notesProvider.trashNote(folderTrashedNote.id);

      final folderActiveNid = await noteIdStore.getExistingId(
        userId: userA,
        noteId: folderActiveNote.id,
      );
      final folderTrashedNid = await noteIdStore.getExistingId(
        userId: userA,
        noteId: folderTrashedNote.id,
      );
      expect(folderActiveNid, isNotNull);
      expect(folderTrashedNid, isNotNull);
      expect(
        harness.scheduledNotificationsCache.containsKey(folderActiveNid),
        isTrue,
      );

      final deleted = await notesProvider.deleteFolder(folder.id);
      expect(deleted, isTrue);
      expect(
        harness.scheduledNotificationsCache.containsKey(folderActiveNid),
        isFalse,
      );
      expect(
        harness.scheduledNotificationsCache.containsKey(folderTrashedNid),
        isFalse,
      );
      expect(
        await noteIdStore.getExistingId(
          userId: userA,
          noteId: folderActiveNote.id,
        ),
        isNull,
      );
      expect(
        await noteIdStore.getExistingId(
          userId: userA,
          noteId: folderTrashedNote.id,
        ),
        isNull,
      );
    });
  });
}
